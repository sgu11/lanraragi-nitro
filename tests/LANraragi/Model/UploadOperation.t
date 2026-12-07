use v5.36;
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use Digest::SHA qw(sha256_hex);
use Mojo::JSON qw(encode_json);
use POSIX ();
use LANraragi::Model::Upload;
use LANraragi::Utils::Minion;

require './tests/redis_test_server.pl';
my ($redis, $guard) = start_test_redis();
my $dir = tempdir(CLEANUP => 1);
my $content = "$dir/content";
mkdir $content or die $!;
my $uuid = 'bbbbbbbb-1111-4000-8888-000000000000';
my $id = 'c' x 40;
my $file = "$dir/test.zip";
my $published = "$content/test.zip";
my $bytes = 'synthetic container';
my $digest = sha256_hex($bytes);
my $op = LANraragi::Model::UploadOperation::request($uuid, $digest, 'test.zip', 'fixture');
my $validation = {version => 1, status => 'passed', manifest_sha256 => 'a' x 64};

{ package OperationLogger; sub debug {} sub info {} sub warn {} }
{ package OperationQueue;
    sub enqueue { return 12 }
    sub add_task ($self, $name, $code) { $self->{$name} = $code }
    sub on {}
}
{ package OperationJob;
    sub id { 12 }
    sub finish ($self, $value) { $self->{result} = $value }
}
my $queue = bless {}, 'OperationQueue';
no warnings 'redefine';
local *LANraragi::Model::Upload::get_logger = sub { bless {}, 'OperationLogger' };
local *LANraragi::Model::Config::get_userdir = sub { $content };
local *LANraragi::Model::Config::get_redis = sub { $redis };
local *LANraragi::Model::Config::get_redis_config = sub { $redis };
local *LANraragi::Model::Config::get_redis_search = sub { $redis };
local *LANraragi::Model::Config::get_minion = sub { $queue };
local *LANraragi::Model::Upload::_close_upload_redis_handles = sub {};
local *LANraragi::Model::Upload::compute_id = sub { $id };
local *LANraragi::Model::Upload::resolve_archive_id = sub { $id };
local *LANraragi::Model::Upload::exec_with_lock_pure = sub { (1, $_[1]->()) };
local *LANraragi::Utils::UploadValidation::verify_staged = sub ($path, $request) {
    return {pagecount => 1, validation => $validation, _full_sha256 => $digest,
        _stamp => LANraragi::Model::Dedup::ContentVerification::file_stamp($path)};
};
local *LANraragi::Model::Dedup::CoverIndex::invalidate_cover_dedup_signals = sub {};
local *LANraragi::Model::Upload::add_timestamp_tag = sub {};
local *LANraragi::Model::Upload::add_pagecount = sub { $redis->hset($id, 'pagecount', 1) };
local *LANraragi::Model::Upload::add_arcsize = sub {};
local *LANraragi::Model::Upload::add_archive_to_redis = sub { $redis->hset($id, 'file', $_[1]); 'test' };
local *LANraragi::Model::Category::add_to_category = sub { $redis->sadd('category', $id); (1, '') };
local *LANraragi::Model::Upload::invalidate_cache = sub { $redis->incr('search_invalidations') };
sub upload {
    open my $fh, '>:raw', $file or die $!;
    print {$fh} $bytes;
    close $fh;
    return LANraragi::Model::Upload::handle_incoming_file($file, 'category', '', '', '', {}, $op);
}

ok(LANraragi::Model::UploadOperation::begin_attempt($redis, $op), 'bound new attempt');
my $pid = fork();
die $! unless defined $pid;
unless ($pid) {
    $redis = Redis->new(sock => "$guard->{dir}/redis.sock", reconnect => 0);
    # Simulate abrupt death after the actual staged -> final rename.
    local *LANraragi::Model::Upload::add_archive_to_redis = sub { POSIX::_exit(17) };
    upload();
    POSIX::_exit(1);
}
waitpid($pid, 0);
is($? >> 8, 17, 'writer died after rename');
ok(-f $published, 'installed inode survived');
my $inode = (stat $published)[1];
ok(!$redis->exists($id), 'archive registration did not complete');
my $before = $redis->dump($op->{key});
my $pending = LANraragi::Model::UploadOperation::status($redis, $uuid, $digest);
is_deeply($pending, {state => 'pending', archive_sha256 => $digest}, 'GET exposes only pending state');
is($redis->dump($op->{key}), $before, 'GET did not reconcile or rewrite the journal');
ok(!$redis->exists($id), 'GET did not create an archive');

# The same pathname with a different inode is not the interrupted publication.
rename $published, "$published.saved" or die $!;
open my $other, '>', $published or die $!;
print {$other} $bytes;
close $other;
my ($conflict, undef, undef, undef, $failure) = upload();
is($conflict, 409, 'same bytes on another inode are not adopted');
is($failure->{code}, 'archive_conflict', 'conflicting destination preserved');
rename "$published.saved", $published or die $!;
my ($status, $resolved) = upload();
is($status, 200, 'identical retry finished interrupted publication');
is($resolved, $id, 'same archive ID');
is((stat $published)[1], $inode, 'recovered in place');
ok($redis->sismember('category', $id), 'category visible before success');
is($redis->get('search_invalidations'), 1, 'search invalidated before success');
is($redis->hget($id, 'upload_postprocess_job'), 12, 'committed job ownership');
my $record = LANraragi::Model::UploadOperation::status($redis, $uuid);
ok($record->{current} && !$record->{duplicate}, 'successful recovery is the original commit');
is_deeply($record->{validation}, $validation, 'recovered the original receipt');

# Lose the Redis reply after the final write in a fresh publication. The
# rollback decision must consult the durable outcome before moving the file.
unlink $published or die $!;
$redis->del($id, $op->{key});
LANraragi::Model::UploadOperation::begin_attempt($redis, $op);
{
    my $finish = \&LANraragi::Model::UploadOperation::finish;
    local *LANraragi::Model::UploadOperation::finish = sub { $finish->(@_); die "connection interrupted\n" };
    is((upload())[0], 200, 'final Redis write without ACK preserves committed upload');
}
ok(-f $published && LANraragi::Model::UploadOperation::status($redis, $uuid)->{current}, 'bytes and history survived');

# A delayed Minion job with a stale stamp does no optional work.
LANraragi::Utils::Minion::add_tasks($queue);
my $job = bless {}, 'OperationJob';
local *LANraragi::Utils::Minion::exec_with_lock_pure = sub { (1, $_[1]->()) };
local *LANraragi::Utils::Minion::extract_thumbnail = sub { fail('unexpected thumbnail write') };
local *LANraragi::Model::Plugins::exec_enabled_plugins_on_file = sub { fail('unexpected plugin write') };
$queue->{validated_upload_postprocess}->($job, $id, 'old stamp');
is_deeply($job->{result}, {skipped => 'archive_changed'}, 'stale job skipped');
unlink $published or die $!;
$queue->{validated_upload_postprocess}->($job, $id, $redis->hget($id, 'upload_validation_stamp'));
is_deeply($job->{result}, {skipped => 'archive_changed'}, 'missing file skipped');
done_testing();

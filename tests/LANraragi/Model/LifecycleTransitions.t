use v5.36;
use strict;
use warnings;
use Test::More;
use Test::Mojo;
use Mojolicious;
use Minion;
use POSIX ();
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(getcwd);
use Mojo::JSON qw(decode_json encode_json);
use URI::Escape qw(uri_escape);
use LANraragi::Model::Archive;
use LANraragi::Model::Backup;
use LANraragi::Model::Stamp;
use LANraragi::Utils::Minion;
require './tests/redis_test_server.pl';

my ($db, $guard) = start_test_redis();
my $sock = "$guard->{dir}/redis.sock";
my $minion_url = 'redis://' . uri_escape($sock) . '/1';
sub connection ($index) {
    my $redis = Redis->new(sock => $sock);
    $redis->select($index);
    return $redis;
}
my $other = connection(0);
my $config = connection(2);
my $search = connection(3);
my $scratch = tempdir(CLEANUP => 1);
my $archive_file = getcwd() . '/package.json';
my ($a, $b) = map { $_ x 40 } qw(a b);
my $category = 'SET_1000000000';

{ package LifecycleLogger; our $AUTOLOAD; sub AUTOLOAD {} }
no warnings qw(redefine once);
local *Redis::quit = sub {};
local *LANraragi::Model::Config::get_redis = sub { $db };
local *LANraragi::Model::Config::get_redis_search = sub { $search };
local *LANraragi::Model::Config::get_redis_config = sub { $config };
local *LANraragi::Model::Config::get_thumbdir = sub { $scratch };
local *LANraragi::Model::Config::get_hqthumbpages = sub { 0 };
local *LANraragi::Model::Config::get_jxlthumbpages = sub { 0 };
local *LANraragi::Model::Config::enable_avif_thumbnails = sub { 0 };
local *LANraragi::Utils::Minion::get_minion_mce_worker_count = sub { 1 };
local $ENV{LRR_TEMP_DIRECTORY} = $scratch;
for my $module (qw(Model::Archive Model::Category Model::Tankoubon Model::Stamp Model::Backup Utils::Database Utils::Minion)) {
    no strict 'refs';
    *{"LANraragi::${module}::get_logger"} = sub { bless {}, 'LifecycleLogger' };
}
sub seed {
    $_->flushdb for $db, $search, $config;
    for my $id ($a, $b) {
        $db->hset($id, file => $archive_file, title => 'Original', name => 'Fixture', tags => '',
            summary => '', pagecount => 1, stamps => '[]');
        $db->sadd('LRR_ALL_ARCHIVES', $id);
    }
    $config->hset('LRR_FILEMAP', $archive_file, $a, "$archive_file.alias", $b);
}
subtest 'stamp IDs and owners survive identical timestamps and backup replay' => sub {
    seed();
    local *LANraragi::Model::Stamp::time = sub { 1700000000 };
    my ($first) = LANraragi::Model::Stamp::add_stamp($a, 1, 'A', '0,0');
    my $second;
    {
        local *LANraragi::Model::Config::get_redis = sub { $other };
        ($second) = LANraragi::Model::Stamp::add_stamp($b, 1, 'B', '0,0');
    }
    isnt($first, $second, 'same page and timestamp reserve distinct keys');
    is($other->hget($second, 'archive_id'), $b);
    my ($third) = LANraragi::Model::Stamp::add_stamp($a, 1, 'A2', '0,0');
    is_deeply(decode_json($db->hget($a, 'stamps')), [$first, $third]);
    $db->hset($first, page => 2);
    my $backup = LANraragi::Model::Backup::build_backup_JSON();
    $db->del($first);
    local *LANraragi::Utils::Database::clean_database = sub {};
    LANraragi::Model::Backup::restore_from_JSON($backup);
    my ($page) = LANraragi::Model::Stamp::get_stamps_by_page($a, 2);
    is($page->[0]{id}, $first, 'remapped page survives backup on a fresh stamp key');
    $db->hset($a, stamps => encode_json([$first, $second]));
    ($page) = LANraragi::Model::Stamp::get_stamps_by_page($a, 1);
    is_deeply($page, [], 'a mismatched historical owner is hidden');
    my ($removed) = LANraragi::Model::Stamp::remove_stamp($first);
    ok($removed && !$db->exists($first), 'removal commits together with list rewrite');
};
subtest 'retirement closes collection admission and cleans hidden references' => sub {
    seed();
    my $tank = LANraragi::Model::Tankoubon::create_tankoubon('Tank', '');
    LANraragi::Model::Category::create_category('Category', '', 0, $category);
    LANraragi::Model::Category::add_to_category($category, $a);
    LANraragi::Model::Category::add_to_category($category, $tank);
    LANraragi::Model::Category::create_category('Category', 'dynamic', 0, $category);

    my $remove = \&LANraragi::Model::Category::remove_deleted_member;
    local *LANraragi::Model::Category::remove_deleted_member = sub ($redis, $id) {
        if ($id eq $a) {
            my $late_cat = 'SET_1000000001';
            local *LANraragi::Model::Config::get_redis = sub { $other };
            LANraragi::Model::Category::create_category('Late', '', 0, $late_cat);
            my ($added) = LANraragi::Model::Category::add_to_category($late_cat, $a);
            ok(!$added && $other->exists($a), 'late category writer sees retirement while archive exists');
            ($added) = LANraragi::Model::Tankoubon::add_to_tankoubon($tank, $a);
            ok(!$added, 'late append is rejected');
            ($added) = LANraragi::Model::Tankoubon::update_archive_list($tank, {archives => [$b, $a]});
            ok(!$added, 'bulk tank membership checks the same fence');
        }
        $remove->($redis, $id);
    };
    local *LANraragi::Model::Archive::invalidate_archive_path_cache = sub {};
    local *LANraragi::Model::Archive::clear_by_id = sub {};
    LANraragi::Model::Archive::delete_archive($a, {preserve_file => 1});
    ok(!$db->exists($a));
    is_deeply(decode_json($db->hget($category, 'archives')), [$tank], 'hidden archive reference removed');
    LANraragi::Model::Tankoubon::delete_tankoubon($tank);
    is_deeply(decode_json($db->hget($category, 'archives')), [], 'Tankoubon deletion removes category reference');
    ok(-f $archive_file, 'preserve-file retirement leaves bytes intact');
};
subtest 'Tankoubon allocation reserves all initial fields on the first write' => sub {
    seed();
    my $eval = \&LANraragi::Model::Tankoubon::evalsha_cached;
    local *LANraragi::Model::Tankoubon::evalsha_cached = sub {
        $_[4] = 1000000000 if $_[1] eq 'create_tankoubon';
        $eval->(@_);
    };
    my @ids = map { LANraragi::Model::Tankoubon::create_tankoubon("Tank $_", '') } 1..3;
    is_deeply(\@ids, [qw(TANK_1000000000 TANK_1000000001 TANK_1000000002)]);
    is_deeply([$db->zrangebyscore($ids[1], 0, 0)], ['name_Tank 2']);
};
subtest 'actual Minion cannot republish a thumbnail job that already finished' => sub {
    seed();
    my $minion = Minion->new(Redis => $minion_url);
    LANraragi::Utils::Minion::add_tasks($minion);
    my $worker = $minion->worker->register;
    my $app = Mojolicious->new;
    $app->helper(minion => sub { $minion });
    $app->hook(before_render => sub ($c, $args) { $args->{json} = delete $args->{openapi} if exists $args->{openapi} });
    $app->routes->post('/thumbs')->to(cb => sub ($c) { LANraragi::Model::Archive::generate_page_thumbnails($c, $a) });
    my $enqueue = \&Minion::enqueue;
    my $id;
    local *Minion::enqueue = sub {
        $id = $enqueue->(@_);
        my $job = $worker->dequeue(0);
        is($job->id, $id);
        my $directory = "$scratch/aa/$a";
        make_path($directory);
        open my $image, '>', "$directory/1.jpg" or die $!;
        print {$image} 'Synthetic cached thumbnail';
        close $image;
        ok(!defined $job->execute);
        is($job->info->{state}, 'finished');
        return $id;
    };
    my $client = Test::Mojo->new($app);
    $client->post_ok('/thumbs')->status_is(202)->json_is('/job', $id);
    ok(!$db->hexists($a, 'thumbjob'), 'fast worker leaves no terminal job claim after API publication');
    $client->post_ok('/thumbs')->status_is(200);
    $worker->unregister;
};
subtest 'Minion retries an interrupted restore from the committed checkpoint' => sub {
    seed();
    my $minion = Minion->new(Redis => $minion_url);
    LANraragi::Utils::Minion::add_tasks($minion);
    my $payload = encode_json({
        categories => [{catid => $category, name => 'Checkpoint', search => '', archives => [$a]}],
        archives => [{arcid => $a, title => 'Restored', tags => '', summary => ''}],
    });
    my $id = $minion->enqueue(restore_backup => [$payload] => {attempts => 3});
    my $child = fork();
    die $! unless defined $child;
    if (!$child) {
        $db = connection(0);
        $config = connection(2);
        $search = connection(3);
        chdir $scratch or die $!;
        my $fresh = Minion->new(Redis => $minion_url);
        LANraragi::Utils::Minion::add_tasks($fresh);
        my $worker = $fresh->worker->register;
        my $job = $worker->dequeue(0);
        my $note = \&Minion::Job::note;
        local *Minion::Job::note = sub {
            my ($running, %notes) = @_;
            $note->(@_);
            POSIX::_exit(41) if $notes{status} eq 'Restoring categories...';
        };
        $job->execute;
        POSIX::_exit(2);
    }
    waitpid($child, 0);
    is($? >> 8, 41, 'child terminated after publishing its category checkpoint');
    is($config->hget('LRR_RESTORE_CHECKPOINT', 'categories'), 1);
    my $snapshot = $config->hget('LRR_RESTORE_CHECKPOINT', 'snapshot');
    ok(-s "$scratch/.restore/before-$snapshot.json", 'original recovery file was written before mutation');
    is($db->hget($a, 'title'), 'Original', 'archive phase had yet to run');
    my $broker = connection(1);
    my $worker_id = $minion->job($id)->info->{worker};
    $broker->zadd('minion.worker_notified', time - $minion->missing_after - 10, $worker_id);
    $minion->repair;
    is($minion->job($id)->info->{state}, 'inactive', 'broker repair schedules retry');

    $db->hset($category, name => 'Changed after checkpoint');
    my $worker = $minion->worker->register;
    $minion->job($id)->retry({delay => 0});
    my $job = $worker->dequeue(1);
    is($job->id, $id);
    ok(!defined $job->execute);
    is($job->info->{state}, 'finished');
    is($db->hget($category, 'name'), 'Changed after checkpoint', 'resume skips the committed category');
    is($db->hget($a, 'title'), 'Restored');
    is($config->hget('LRR_RESTORE_CHECKPOINT', 'complete'), 1);
    $worker->unregister;
};
done_testing();

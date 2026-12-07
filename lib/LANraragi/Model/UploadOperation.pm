package LANraragi::Model::UploadOperation;

use v5.36;
use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use Mojo::Util qw(secure_compare);
use Mojo::JSON qw(decode_json encode_json true false);
use LANraragi::Model::Dedup::ContentVerification ();

sub valid_id ($id) {
    return defined $id && $id =~ /\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/iaa;
}

sub request ($id, $sha, @inputs) {
    return {key => 'LRR_UPLOAD_OPERATION:' . lc($id), archive_sha256 => $sha,
        fingerprint => sha256_hex(encode_json([$sha, @inputs]))};
}

# Bind permanently, including rejected requests. A known failure has no
# public result. A later attempt with the same binding can become pending.
sub begin_attempt ($redis, $op) {
    my $script = <<'LUA';
local fp = redis.call('HGET', KEYS[1], 'fingerprint')
if fp and fp ~= ARGV[1] then return 0 end
if not redis.call('HGET', KEYS[1], 'result') then
    redis.call('HSET', KEYS[1], 'fingerprint', ARGV[1], 'archive_sha256', ARGV[2], 'state', 'pending')
end
return 1
LUA
    return $redis->eval($script, 1, $op->{key}, $op->{fingerprint}, $op->{archive_sha256});
}

sub failed_attempt ($redis, $op) {
    $redis->eval(<<'LUA', 1, $op->{key});
if redis.call('HEXISTS', KEYS[1], 'result') == 0 and redis.call('HEXISTS', KEYS[1], 'publishing') == 0 then
    redis.call('HSET', KEYS[1], 'state', 'failed')
end
LUA
}

sub result ($redis, $op) {
    my $value = $redis->hget($op->{key}, 'result');
    return defined $value ? decode_json($value) : undef;
}

# A rename preserves device/inode. Bind the intended final pathname and ID
# before rename so an interrupted writer can finalize that same file only.
sub publication_identity ($id, $path, $file) {
    my @st = stat($file);
    die "Missing upload publication source\n" unless @st;
    return encode_json([$id, "$path", "$st[0]", "$st[1]"]);
}

sub finish ($redis, $op, $id, $receipt, $stamp, $duplicate, $job_id = undef) {
    my $record = {%$receipt, id => $id, stamp => $stamp, ($duplicate ? (duplicate => true) : ())};
    # The operation history and normal archive receipt share the archive DB.
    # This is the last write of publication. An interrupted response cannot
    # lose just one receipt. Exact duplicates never modify the archive hash.
    my $script = <<'LUA';
if redis.call('HGET', KEYS[1], 'fingerprint') ~= ARGV[1] then
    return redis.error_reply('Upload operation binding changed')
end
local prior = redis.call('HGET', KEYS[1], 'result')
if prior then
    if prior ~= ARGV[2] then return redis.error_reply('Upload operation already finalized') end
    return 1
end
if ARGV[3] == '0' then
    redis.call('HSET', KEYS[2], 'upload_validation', ARGV[4], 'upload_validation_stamp', ARGV[5], 'upload_postprocess_job', ARGV[6])
end
redis.call('HSET', KEYS[1], 'result', ARGV[2], 'state', 'committed')
redis.call('HDEL', KEYS[1], 'publishing')
return 1
LUA
    $redis->eval($script, 2, $op->{key}, $id, $op->{fingerprint}, encode_json($record),
        $duplicate, encode_json($receipt->{validation}), $stamp, $job_id // '');
}

sub matches_stamp ($redis, $id, $stamp) {
    my $path = $redis->hget($id, 'file');
    return defined($path) && (eval { LANraragi::Model::Dedup::ContentVerification::file_stamp($path) } // '') eq $stamp;
}

sub status ($redis, $uuid, $digest = undef) {
    return if defined($digest) && $digest !~ /\A[0-9a-f]{64}\z/;
    my ($state, $sha, $result) = @{$redis->hmget('LRR_UPLOAD_OPERATION:' . lc($uuid), qw(state archive_sha256 result))};
    return unless defined($state) && $state ne 'failed';
    return if defined($digest) && !secure_compare($digest, $sha);
    my $status = {state => $state, archive_sha256 => $sha};
    return $status unless defined $result;
    my $record = decode_json($result);
    my $stamp = delete $record->{stamp};
    my $id = $record->{id};
    my $current = matches_stamp($redis, $id, $stamp);
    unless ($record->{duplicate}) {
        my ($stored, $stored_stamp) = @{$redis->hmget($id, qw(upload_validation upload_validation_stamp))};
        $current &&= ($stored_stamp // '') eq $stamp && ($stored // '') eq encode_json($record->{validation});
    }
    return {%$status, %$record, current => $current ? true : false};
}

1;

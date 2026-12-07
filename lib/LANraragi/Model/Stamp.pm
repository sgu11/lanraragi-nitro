package LANraragi::Model::Stamp;

use v5.36;
use experimental 'try';

use strict;
use warnings;
use utf8;

use Redis;
use Time::HiRes qw(time);
use Mojo::JSON  qw(decode_json encode_json);

use LANraragi::Utils::Logging qw(get_logger);
use LANraragi::Utils::Redis   qw(redis_encode redis_decode);
use LANraragi::Utils::Generic qw(filter_hash_by_keys);
use LANraragi::Utils::RedisScript qw(evalsha_cached);

# get_stamp(stamp_id)
#   Gets the requested stamp.
#   Returns the stamp object.
sub get_stamp {
    my ($stamp_id) = @_;

    my $redis  = LANraragi::Model::Config->get_redis;
    my $logger = get_logger( "Stamps", "lanraragi" );
    my $err    = "";

    if ( $stamp_id eq "" ) {
        $logger->debug("No stamp ID provided.");
        return ();
    }

    unless ( $redis->exists($stamp_id) ) {
        $logger->warn("$stamp_id doesn't exist in the database!");
        return ();
    }

    my %stamp = convert_stamp_to_object( $redis, $stamp_id );

    $redis->quit();

    return ( \%stamp, $err );
}

# get_stamps_by_page(id, page)
#   Gets the list of stamps that are associated with this Archive ID and page.
#   Returns an array of stamps objects.
# TODO Pagination
sub get_stamps_by_page {
    my ( $archive_id, $index ) = @_;

    my $redis  = LANraragi::Model::Config->get_redis;
    my $logger = get_logger( "Stamps", "lanraragi" );
    my $err    = "";
    my @stamps;

    unless ( $redis->exists($archive_id) ) {
        $err = "$archive_id does not exist in the database.";
        $logger->error($err);
        $redis->quit();
        return ( 0, $err );
    }

    if ( $redis->hexists( $archive_id => "stamps" ) ) {
        my @stamp_ids       = decode_json( $redis->hget( $archive_id, "stamps" ) );
        my @filtered_stamps = filter_stamps_by_page( @stamp_ids, $index, $redis, $archive_id );
        @stamps = convert_stamps_to_object( $redis, @filtered_stamps );
    }

    $redis->quit();

    return ( \@stamps, $err );
}

# get_stamped_pages(id)
#   Gets the list of pages that have at least one stamp.
#   Returns an array of page numbers.
sub get_stamped_pages {
    my ($archive_id) = @_;

    my $redis  = LANraragi::Model::Config->get_redis;
    my $logger = get_logger( "Stamps", "lanraragi" );
    my $err    = "";
    my @keys;

    unless ( $redis->exists($archive_id) ) {
        $err = "$archive_id does not exist in the database.";
        $logger->error($err);
        $redis->quit();
        return ( 0, $err );
    }

    if ( $redis->hexists( $archive_id => "stamps" ) ) {
        my %indexes;
        my $stamps = $redis->hget( $archive_id, "stamps" );
        $stamps = deserialize_stamp_list($stamps);

        unless ( defined $stamps ) {
            $redis->quit();
            $err = "There was a problem deserializing the stamps";
            return ( 0, $err );
        }

        my @stamps = @$stamps;

        foreach my $stamp (@stamps) {

            # Extract the page number
            my ( undef, $index, undef ) = split( /_/, $stamp, 3 );
            my ($owner, $page) = $redis->hmget($stamp, qw(archive_id page));
            next unless defined $owner && $owner eq $archive_id;
            $index = $page // $index;
            $indexes{$index} = 1;
        }

        @keys = keys %indexes;
    }

    $redis->quit();

    return ( \@keys, $err );
}

# add_stamp(archive_id, page, content, position)
#   Add the stamp to the page.
#   Returns the stamp key.
sub add_stamp {
    my ( $archive_id, $index, $content, $position ) = @_;

    my $redis  = LANraragi::Model::Config->get_redis;
    my $logger = get_logger( "Stamps", "lanraragi" );
    my $err    = "";

    my $script = <<'LUA';
local archive, page, timestamp, content, position = unpack(ARGV)
if redis.call('EXISTS', archive) == 0 or redis.call('SISMEMBER', 'LRR_DELETING', archive) == 1 then
    return {false, archive .. ' does not exist in the database.'}
end
local count = tonumber(redis.call('HGET', archive, 'pagecount')) or 0
local index = tonumber(page)
if not index or index < 1 or index > count or index % 1 ~= 0 then
    return {false, 'Page ' .. page .. ' out of range.'}
end
local raw = redis.call('HGET', archive, 'stamps') or '[]'
local ok, stamps = pcall(cjson.decode, raw)
if not ok or not string.match(raw, '^%s*%[') then
    return {false, 'Could not deserialize stamps for ' .. archive}
end
local key
repeat
    key = 'STAMPS_' .. page .. '_' .. string.format('%.0f', timestamp)
    timestamp = tonumber(timestamp) + 1
until redis.call('EXISTS', key) == 0
table.insert(stamps, key)
local list = cjson.encode(stamps)
redis.call('HSET', key, 'content', content, 'position', position, 'archive_id', archive)
redis.call('HSET', archive, 'stamps', list)
return {key, ''}
LUA
    my $result = evalsha_cached( $redis, 'stamp_add', $script,
        $archive_id, $index, int(time() * 1000), redis_encode($content), redis_encode($position) );
    $redis->quit();
    my ($key, $message) = @$result;
    $logger->error($message) unless $key;
    return ( $key // 0, $message );
}

# Edits race with archive retirement as well as explicit stamp removal.
sub update_stamp {
    my ( $stamp_id, $content, $position ) = @_;
    my $redis = LANraragi::Model::Config->get_redis;
    my @fields;
    push @fields, content => redis_encode($content) if defined $content;
    push @fields, position => redis_encode($position) if defined $position;

    my $updated = evalsha_cached( $redis, 'stamp_update', <<'LUA', $stamp_id, @fields );
local archive = redis.call('HGET', ARGV[1], 'archive_id')
if not archive or redis.call('SISMEMBER', 'LRR_DELETING', archive) == 1
    or redis.call('EXISTS', archive) == 0 then return 0 end
if #ARGV > 1 then redis.call('HSET', ARGV[1], unpack(ARGV, 2)) end
return 1
LUA
    $redis->quit();
    return $updated ? ( 1, "" ) : ( 0, "$stamp_id doesn't exist in the database!" );
}

# remove_stamp(key)
#   Removes the stamp from the page.
#   Returns 1 on success, 0 on failure alongside an error message.
sub remove_stamp {
    my ($key) = @_;

    my $logger = get_logger( "Stamps", "lanraragi" );
    my $redis  = LANraragi::Model::Config->get_redis;
    my $result = evalsha_cached( $redis, 'stamp_remove', <<'LUA', $key );
local key = ARGV[1]
local archive = redis.call('HGET', key, 'archive_id')
if not archive then return {0, key .. " doesn't exist in the database!"} end
local raw = redis.call('HGET', archive, 'stamps')
if raw then
    local ok, stamps = pcall(cjson.decode, raw)
    if not ok or not string.match(raw, '^%s*%[') then
        return {0, 'Could not deserialize stamps for ' .. archive}
    end
    local remaining = {}
    for _, stamp in ipairs(stamps) do
        if stamp ~= key then table.insert(remaining, stamp) end
    end
    redis.call('HSET', archive, 'stamps', #remaining > 0 and cjson.encode(remaining) or '[]')
end
redis.call('DEL', key)
return {1, ''}
LUA
    $redis->quit();
    $logger->warn($result->[1]) unless $result->[0];
    return @$result;
}

# remove_stamp(key)
#   Removes the stamp from the page.
#   Returns 1 on success, 0 on failure alongside an error message.
sub get_stamp_archive_id {
    my ($key) = @_;

    my $logger = get_logger( "Stamps", "lanraragi" );
    my $redis  = LANraragi::Model::Config->get_redis;
    my $err    = "";

    if ( $redis->exists($key) ) {

        # Remove key from archive.
        # This should not throw an error, since the stamp should have been linked to the archive at creation.
        my $archive_id = $redis->hget( $key, "archive_id" );
        return ( 1, $archive_id );
    }

    $err = "$key doesn't exist in the database!";
    $logger->warn($err);
    $redis->quit();
    return ( 0, $err );
}

# Converts a stamp register to object.
sub convert_stamp_to_object {
    my ( $redis, $stamp_id ) = @_;

    my @allowed_keys = ( 'content', 'position', 'page' );
    my %stamp        = $redis->hgetall($stamp_id);
    ( $_ = redis_decode($_) ) for ( $stamp{content}, $stamp{position} );
    %stamp = filter_hash_by_keys( \@allowed_keys, %stamp );
    $stamp{id} = $stamp_id;

    return %stamp;
}

# Converts an array of stamp registers to an array of objects.
sub convert_stamps_to_object {
    my ( $redis, @stamp_ids ) = @_;

    my @stamps;

    # Convert stamp registers to objects
    foreach my $i (@stamp_ids) {
        my %stamp = convert_stamp_to_object( $redis, $i );
        push @stamps, \%stamp;
    }

    return @stamps;
}

# Returns stamps whose page in STAMPS_<page>_<ts> matches.
sub filter_stamps_by_page {
    my ( $stamps, $page, $redis, $archive_id ) = @_;

    my @filtered = grep {
        my ( undef, $index, undef ) = split( /_/, $_, 3 );
        my ($owner, $mapped) = $redis ? $redis->hmget($_, qw(archive_id page)) : ();
        $index = $mapped // $index;
        (!defined($archive_id) || (defined($owner) && $owner eq $archive_id)) && defined($index) && $index == $page;
    } @$stamps;

    return @filtered;
}

# Convert JSON string to array.
sub deserialize_stamp_list {
    my ($stamps) = @_;

    my $decoded;
    eval {
        $decoded = decode_json($stamps);
        die "There was a problem serializing stamps" unless ref($decoded) eq 'ARRAY';
    };

    if ($@) {
        return;
    }

    return $decoded;
}

1;

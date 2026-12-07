package LANraragi::Model::Category;

use strict;
use warnings;
use utf8;

use Redis;
use Mojo::JSON qw(decode_json encode_json);
use List::Util qw(first);

use LANraragi::Utils::Database qw(invalidate_cache);
use LANraragi::Utils::Logging  qw(get_logger);
use LANraragi::Utils::Redis    qw(redis_encode redis_decode);
use LANraragi::Utils::RedisScript qw(evalsha_cached);

# get_category_list()
#   Returns a list of all the category objects.
sub get_category_list {

    my $redis = LANraragi::Model::Config->get_redis;

    # Categories via the LRR_CATEGORIES maintained set (B.3). Lazy backfill inside.
    my @cats = LANraragi::Utils::Database::all_category_ids($redis);

    # Jam categories into an array of hashes
    my @result;
    foreach my $key (@cats) {
        my %data = get_category($key);
        push( @result, \%data );
    }

    return @result;
}

# get_static_category_list()
#   Returns a list of all the static category objects.
sub get_static_category_list() {

    my @categories = get_category_list;

    # Filter out dynamic categories
    @categories = grep { %$_{"search"} eq "" } @categories;
    return @categories;
}

# get_categories_containing_archive(id)
#   Returns a list of all the categories that contain the given archive.
sub get_categories_containing_archive {
    my ( $archive_id, $static_categories ) = @_;

    my $logger = get_logger( "Categories", "lanraragi" );
    $logger->debug("Finding categories containing $archive_id");

    $static_categories //= [get_static_category_list()];

    my @filteredcats = ();

    # Check if the id is in any categories
    for my $category (@$static_categories) {
        my @archives = @{ $category->{"archives"} };

        if ( grep( $_ eq $archive_id, @archives ) ) {
            $logger->debug( "$archive_id is in '" . $category->{name} . "'" );
            push @filteredcats, $category;
        }
    }

    return @filteredcats;
}

# get_category(id)
#   Returns the category matching the given id.
#   Returns undef if the id doesn't exist.
sub get_category {

    my $cat_id = $_[0];
    my $logger = get_logger( "Categories", "lanraragi" );
    my $redis  = LANraragi::Model::Config->get_redis;

    if ( $cat_id eq "" ) {
        $logger->debug("No category ID provided.");
        return ();
    }

    unless ( length($cat_id) == 14 && $redis->exists($cat_id) ) {
        $logger->warn("$cat_id doesn't exist in the database!");
        return ();
    }

    my %category = $redis->hgetall($cat_id);

    # redis-decode the name, and the search terms if they exist
    ( $_ = redis_decode($_) ) for ( $category{name}, $category{search} );

    # Deserialize the archives list w. mojo::json
    if ( $category{search} eq "" ) {

        eval { $category{archives} = decode_json( $category{archives} ) };

        if ($@) {
            $logger->error("Couldn't deserialize contents of category $cat_id! $@");
        }
    } else {

        # This is a dynamic category, so $data{archives} must be an empty array.
        # (We could leave it as-is, but it'd give inconsistent API results depending on your category type...)
        $category{archives} = decode_json("[]");
    }

    # Add the key as well
    $category{id} = $cat_id;

    return %category;
}

# create_category(name, favtag, pinned, existing_id)
#   Create a Category.
#   If the "favtag" argument is supplied, the category will be Dynamic.
#   Otherwise, it'll be Static.
#   If an existing category ID is supplied, said category will be updated with the given parameters.
#   Returns the ID of the created/updated Category.
my $create_category_script = <<'LUA';
local timestamp, name, search, pinned = unpack(ARGV)
local id = 'SET_' .. timestamp
while redis.call('EXISTS', id) == 1 do
    timestamp = timestamp + 1
    id = 'SET_' .. timestamp
end
redis.call('HSET', id, 'archives', '[]', 'name', name, 'search', search, 'pinned', pinned)
redis.call('SADD', 'LRR_CATEGORIES', id)
return id
LUA

sub create_category {

    my ( $name, $favtag, $pinned, $cat_id ) = @_;
    my $redis = LANraragi::Model::Config->get_redis;
    my $encoded_name = redis_encode($name);
    my $encoded_search = redis_encode($favtag);
    if ( defined $cat_id && length($cat_id) ) {
        $redis->hsetnx( $cat_id, "archives", "[]" );
        $redis->hmset( $cat_id, name => $encoded_name, search => $encoded_search, pinned => $pinned );
        # Restore IDs must remain visible when the set already contains other categories.
        $redis->sadd( "LRR_CATEGORIES", $cat_id );
    } else {
        $cat_id = evalsha_cached( $redis, 'create_category', $create_category_script,
            time(), $encoded_name, $encoded_search, $pinned );
    }

    $redis->quit;
    invalidate_cache();

    return $cat_id;
}

# delete_category(id)
#   Deletes the category with the given ID.
#   If bookmark is linked to the category, remove the link.
#   Returns 0 if the given ID isn't a category ID, 1 otherwise
sub delete_category {

    my $cat_id = $_[0];
    my $logger = get_logger( "Categories", "lanraragi" );
    my $redis  = LANraragi::Model::Config->get_redis;

    if ( length($cat_id) != 14 ) {

        # Probably not a category ID
        $logger->error("$cat_id is not a category ID, doing nothing.");
        $redis->quit;
        return 0;
    }

    if ( $redis->exists($cat_id) ) {
        if ( ( $redis->hget( 'LRR_CONFIG', 'bookmark_link' ) // "" ) eq $cat_id ) {
            $redis->hdel( 'LRR_CONFIG', 'bookmark_link' );
            LANraragi::Model::Config::invalidate_config_cache();
            $logger->info("Removed link from bookmark to category $cat_id.");
        }
        $redis->srem( "LRR_CATEGORIES", $cat_id );
        $redis->del($cat_id);
        $redis->quit;
        invalidate_cache();
        return 1;
    } else {
        $redis->srem( "LRR_CATEGORIES", $cat_id );
        $logger->warn("$cat_id doesn't exist in the database!");
        $redis->quit;
        return 1;
    }
}

# Upload, batch tagging, restore and API calls all share this commit point.
# Compare the ordered JSON list and recheck the mutation preconditions in Redis.
my $update_membership_script = <<'LUA';
local category, member, adding, before, after = unpack(ARGV)
if redis.call('HGET', category, 'search') ~= '' then return 0 end
if adding == '1' and (redis.call('EXISTS', member) == 0
    or redis.call('SISMEMBER', 'LRR_DELETING', member) == 1) then return 0 end
if redis.call('HGET', category, 'archives') ~= before then return 0 end
redis.call('HSET', category, 'archives', after)
return 1
LUA

sub _update_membership {
    my ( $cat_id, $arc_id, $adding ) = @_;
    my $logger = get_logger( "Categories", "lanraragi" );
    my $redis  = LANraragi::Model::Config->get_redis;
    my $err;

    for (1 .. 8) {
        my ( $search, $previous ) = $redis->hmget( $cat_id, "search", "archives" );
        unless ( defined $search || $redis->exists($cat_id) ) {
            $err = "$cat_id doesn't exist in the database!";
            last;
        }
        if ( !defined($search) || length($search) ) {
            $err = $adding
                ? "$cat_id is a favorite search/dynamic category, can't add archives to it."
                : "$cat_id is a favorite search, it doesn't contain archives.";
            last;
        }
        if ( $adding && (!$redis->exists($arc_id) || $redis->sismember('LRR_DELETING', $arc_id)) ) {
            $err = "$arc_id does not exist in the database.";
            last;
        }

        my $archives = eval { decode_json($previous) };
        if ( ref($archives) ne 'ARRAY' ) {
            $err = "Couldn't deserialize archives in DB for $cat_id! Redis returned the following junk data: " . ( $previous // "" );
            last;
        }

        my $index = first { defined $archives->[$_] && $archives->[$_] eq $arc_id } 0 .. $#$archives;
        if ( $adding && defined $index ) {
            my $message = "$arc_id already present in category $cat_id, doing nothing.";
            $logger->warn($message);
            $redis->quit;
            return ( 1, $message );
        }
        if ( !$adding && !defined $index ) {
            $redis->quit;
            return ( 1, "" );
        }

        if ($adding) {
            push @$archives, $arc_id;
        } else {
            splice @$archives, $index, 1;
        }

        if ( evalsha_cached( $redis, 'update_category_membership', $update_membership_script,
                $cat_id, $arc_id, $adding, $previous, encode_json($archives) ) ) {
            $redis->quit;
            invalidate_cache();
            return ( 1, "" );
        }
    }

    $err //= "$cat_id changed while updating its archives. Retry the request.";
    $logger->warn($err);
    $redis->quit;
    return ( 0, $err );
}

sub add_to_category { return _update_membership( @_, 1 ); }

sub remove_from_category { return _update_membership( @_, 0 ); }

# Deletion also removes members hidden by a dynamic category's current predicate.
# Each list is updated atomically with concurrent category edits.
sub remove_deleted_member {
    my ($redis, $id) = @_;
    my $script = <<'LUA';
local raw = redis.call('HGET', ARGV[1], 'archives')
if not raw or not string.match(raw, '^%s*%[') then return 0 end
local ok, members = pcall(cjson.decode, raw)
if not ok then return 0 end
local retained = {}
for _, member in ipairs(members) do
    if member ~= ARGV[2] then table.insert(retained, member) end
end
if #members == #retained then return 0 end
redis.call('HSET', ARGV[1], 'archives', #retained > 0 and cjson.encode(retained) or '[]')
return 1
LUA
    for my $category (LANraragi::Utils::Database::all_category_ids($redis)) {
        evalsha_cached($redis, 'remove_deleted_category_member', $script, $category, $id);
    }
}

# Publish one restored membership list instead of exposing intermediate lists.
sub restore_category {
    my ($redis, $id, $name, $search, $pinned, $members) = @_;
    my $script = <<'LUA';
local id, name, search, pinned, raw = unpack(ARGV)
local members, seen, skipped = {}, {}, 0
if search == '' then
    for _, member in ipairs(cjson.decode(raw)) do
        if redis.call('EXISTS', member) == 0 or redis.call('SISMEMBER', 'LRR_DELETING', member) == 1 then
            skipped = skipped + 1
        elseif not seen[member] then
            table.insert(members, member)
            seen[member] = true
        end
    end
end
if pinned == '' then pinned = redis.call('HGET', id, 'pinned') or '0' end
redis.call('HSET', id, 'name', name, 'search', search, 'pinned', pinned,
    'archives', #members > 0 and cjson.encode(members) or '[]')
redis.call('SADD', 'LRR_CATEGORIES', id)
return skipped
LUA
    my $skipped = evalsha_cached($redis, 'restore_category', $script,
        $id, redis_encode($name), redis_encode($search), $pinned // '', encode_json($members));
    invalidate_cache();
    return $skipped;
}

# get_bookmark_link()
#   Gets the ID of the category that is linked to the bookmark button.
#   If no such ID exists, returns an empty string.
sub get_bookmark_link {

    my $redis = LANraragi::Model::Config->get_redis;
    my $catid = $redis->hget( 'LRR_CONFIG', 'bookmark_link' ) || "";
    $redis->quit();
    return $catid;

}

# update_bookmark_link(cat_id)
#   Links the bookmark button to a static category.
#   Returns an HTTP status code, category ID, and response message.
sub update_bookmark_link {

    my $cat_id = shift;
    unless ( defined $cat_id && $cat_id =~ /^SET_\d{10}$/ ) {
        return ( 400, $cat_id, "Input category ID is invalid." );
    }
    my $redis = LANraragi::Model::Config->get_redis;
    unless ( $redis->exists($cat_id) ) {
        $redis->quit();
        return ( 404, $cat_id, "Category does not exist!" );
    }
    unless ( $redis->hget( $cat_id, "search" ) eq "" ) {
        $redis->quit();
        return ( 400, $cat_id, "Cannot link bookmark to a dynamic category." );
    }
    $redis->hset( 'LRR_CONFIG', 'bookmark_link', $cat_id );
    $redis->quit();
    LANraragi::Model::Config::invalidate_config_cache();
    return ( 200, $cat_id, "success" );

}

# remove_bookmark_link()
#   Unlinks the bookmark from its current category and returns the category ID.
sub remove_bookmark_link() {
    my $redis  = LANraragi::Model::Config->get_redis;
    my $cat_id = $redis->hget( 'LRR_CONFIG', 'bookmark_link' ) || "";
    $redis->hdel( 'LRR_CONFIG', 'bookmark_link' );
    $redis->quit();
    LANraragi::Model::Config::invalidate_config_cache();
    return $cat_id;
}

1;

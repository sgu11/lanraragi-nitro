package LANraragi::Utils::Database;

use strict;
use warnings;
use utf8;

use feature qw(signatures);
no warnings 'experimental::signatures';

use Digest::SHA qw(sha1_hex sha256_hex);
use Mojo::JSON  qw(decode_json);
use Encode;
use File::Basename;
use Redis;
use Cwd;
use Unicode::Normalize;
use List::Util      qw(max);
use List::MoreUtils qw(uniq);

use LANraragi::Utils::Generic qw(flat);
use LANraragi::Utils::String  qw(trim trim_CRLF trim_url);
use LANraragi::Utils::Tags    qw(unflat_tagrules tags_rules_to_array restore_CRLF join_tags_to_string split_tags_to_array );
use LANraragi::Utils::Archive qw(get_filelist);
use LANraragi::Utils::Logging qw(get_logger);
use LANraragi::Utils::Path    qw(create_path open_path_or_die date_modified get_archive_path);
use LANraragi::Utils::PageCache qw(clear_by_id);
use LANraragi::Utils::RedisScript qw(evalsha_cached);

use LANraragi::Model::Config;

# Functions for interacting with the DB Model.
use Exporter 'import';
our @EXPORT_OK = qw(
  invalidate_cache compute_id resolve_archive_id change_archive_id set_tags set_title set_summary set_isnew get_computed_tagrules save_computed_tagrules get_tankoubons_by_file update_indexes
  get_archive get_archive_json get_archive_json_multi get_tags get_arcsize add_arcsize add_pagecount add_timestamp_tag add_archive_to_redis
  redis_decode redis_encode
  all_archive_ids all_category_ids all_tank_ids
);

# 40-character archive ID glob used by the backfill path for LRR_ALL_ARCHIVES.
my $ARCHIVE_ID_GLOB = '?' x 40;

sub _load_archive_model {
    require LANraragi::Model::Archive;
    return;
}

# Empty maintained sets are valid. Remember completed backfills independently
# of membership; Redis removes the set itself when its last member is removed.
sub _maintained_ids ( $redis, $key, $pattern ) {
    my @ids = $redis->smembers($key);
    return @ids if @ids;
    return () if $redis->get("$key:initialized");
    @ids = $redis->keys($pattern);
    $redis->sadd( $key, @ids ) if @ids;
    $redis->set( "$key:initialized", 1 );
    return @ids;
}

# Enumerating a populated set is O(N), without a database-wide key scan.
sub all_archive_ids ($redis) {
    return _maintained_ids( $redis, "LRR_ALL_ARCHIVES", $ARCHIVE_ID_GLOB );
}

# Category IDs. Backed by LRR_CATEGORIES. Same lazy-backfill pattern.
sub all_category_ids ($redis) {
    return _maintained_ids( $redis, "LRR_CATEGORIES", 'SET_??????????' );
}

# Tankoubon IDs. Backed by LRR_TANKS. Same lazy-backfill pattern.
sub all_tank_ids ($redis) {
    return _maintained_ids( $redis, "LRR_TANKS", 'TANK_??????????' );
}

# Creates a DB entry for a file path with the given ID.
# This function doesn't actually require the file to exist at its given location.
sub add_archive_to_redis ( $id, $file, $redis, $redis_search, $ignoredfiles_override = undef ) {

    my $logger = get_logger( "Archive", "lanraragi" );
    my ( $name, $path, $suffix ) = fileparse( $file, qr/\.[^.]*/ );

    # Initialize Redis hash for the added file
    $logger->debug("Pushing to redis on ID $id:");
    $logger->debug("File Name: $name");
    $logger->debug("Filesystem Path: $file");

    $redis->hset( $id, "name",    LANraragi::Utils::Redis::redis_encode($name) );
    $redis->hset( $id, "tags",    "" );
    $redis->hset( $id, "summary", "" );

    # Page-indexed progress, TOC entries and stamps must keep their meaning
    # when the global rule changes or the archive's page list is rescanned.
    my $ignoredfiles = defined($ignoredfiles_override)
        ? $ignoredfiles_override : LANraragi::Model::Config->get_ignoredfiles;
    $redis->hset( $id, "pagefiles_ignore_pattern", LANraragi::Utils::Redis::redis_encode($ignoredfiles) );

    if ( defined($file) && -e $file ) {
        $redis->hset( $id, "arcsize", -s $file );
    }

    # Don't encode filenames.
    $redis->hset( $id, "file", $file );

    # Set title so that index is updated
    # Throw a decode in there just in case the filename is already UTF8
    set_title( $id, LANraragi::Utils::Redis::redis_decode($name) );

    # Track ID in the maintained set so every enumerator can use SMEMBERS
    # instead of a KEYS glob.
    $redis->sadd( "LRR_ALL_ARCHIVES", $id );

    # New archives can't be in a tank, so add them to the search set by default
    $redis_search->sadd( "LRR_TANKGROUPED", $id );

    # New file in collection, so this flag is set.
    set_isnew( $id, "true" );

    # Initialize double-page spread start mode for this archive
    $redis->hset( $id, "spreadstart", "auto" );

    return $name;
}

# Updates the DB entry for the given ID to reflect the new ID.
# This is used in case the file changes substantially and its hash becomes different.
sub change_archive_id ( $old_id, $new_id ) {

    my $logger = get_logger( "Archive", "lanraragi" );
    my $redis  = LANraragi::Model::Config->get_redis;

    $logger->debug("Changing ID $old_id to $new_id");

    my $renamed = evalsha_cached($redis, 'rename_archive_and_stamps', <<'LUA', $old_id, $new_id);
local previous, current = unpack(ARGV)
if redis.call('EXISTS', previous) == 0 or redis.call('SISMEMBER', 'LRR_DELETING', previous) == 1
    or redis.call('SISMEMBER', 'LRR_DELETING', current) == 1 then return 0 end
redis.call('RENAME', previous, current)
local raw = redis.call('HGET', current, 'stamps') or '[]'
local ok, stamps = pcall(cjson.decode, raw)
if ok and string.match(raw, '^%s*%[') then
    for _, key in ipairs(stamps) do
        if type(key) == 'string' and string.match(key, '^STAMPS_%d+_%d+$')
            and redis.call('HGET', key, 'archive_id') == previous then
            redis.call('HSET', key, 'archive_id', current)
        end
    end
end
return 1
LUA
    die "Archive identity changed during rename. Retry the operation.\n" unless $renamed;

    # Move membership in the maintained-IDs set along with the rename.
    $redis->srem( "LRR_ALL_ARCHIVES", $old_id );
    $redis->sadd( "LRR_ALL_ARCHIVES", $new_id );

    # The renamed hash still carries previous content-derived caches; drop them so
    # the next reader/detector call rebuilds from the new on-disk content.
    $redis->hdel( $new_id, "pagefiles" );
    # Deferred require avoids the PageSide -> Database compile-time cycle.
    require LANraragi::Utils::PageSide;
    LANraragi::Utils::PageSide::clear_first_spread_start_detection($redis, $new_id);

    # The on-disk path for old_id is gone and new_id may resolve to a different
    # path; clear the per-worker id->path memo for both. Deferred call avoids a
    # compile-time circular use with Model::Archive (which uses this module).
    _load_archive_model();
    LANraragi::Model::Archive::invalidate_archive_path_cache($old_id);
    LANraragi::Model::Archive::invalidate_archive_path_cache($new_id);
    clear_by_id($old_id);
    clear_by_id($new_id);

    # Update archive size
    my $file = get_archive_path( $redis, $new_id );
    $redis->hset( $new_id, "arcsize", -s $file );
    $redis->quit;

    # Update categories that contain the ID.
    $logger->debug("Updating categories that contained $old_id to $new_id.");
    my @categories = LANraragi::Model::Category::get_categories_containing_archive($old_id);

    foreach my $cat (@categories) {
        my $catid = %{$cat}{"id"};
        $logger->warn("Updating category $catid");
        LANraragi::Model::Category::remove_from_category( $catid, $old_id );
        LANraragi::Model::Category::add_to_category( $catid, $new_id );
    }

    # Update tanks that contain the ID
    $logger->debug("Updating tankoubons that contained $old_id to $new_id.");
    my @tanks = LANraragi::Model::Tankoubon::get_tankoubons_containing_archive($old_id);

    foreach my $tank (@tanks) {
        $logger->warn("Updating tankoubon $tank");
        LANraragi::Model::Tankoubon::remove_from_tankoubon( $tank, $old_id );
        LANraragi::Model::Tankoubon::add_to_tankoubon( $tank, $new_id );
    }
}

# Adds a timestamp tag to the given ID.
sub add_timestamp_tag ( $redis, $id ) {

    my $logger = get_logger( "Archive", "lanraragi" );

    # Initialize tags to the current date if the matching pref is enabled
    if ( LANraragi::Model::Config->enable_dateadded eq "1" ) {

        $logger->debug("Adding timestamp tag...");
        my $date;

        if ( LANraragi::Model::Config->use_lastmodified eq "1" ) {
            $logger->debug("Using file date");
            $date = date_modified( get_archive_path( $redis, $id ) );
        } else {
            $logger->debug("Using current date");
            $date = time();
        }

        set_tags( $id, "date_added:$date", 1 );
    }
}

# Calculates and adds pagecount to the given ID.
sub add_pagecount ( $redis, $id ) {

    my $logger = get_logger( "Archive", "lanraragi" );

    my $file   = get_archive_path( $redis, $id );
    my @images = get_filelist( $file, $id );
    $redis->hset( $id, "pagecount", scalar @images );
}

# Retrieves the archive's info as hash (empty if not found)
sub get_archive ($id) {
    my $redis = LANraragi::Model::Config->get_redis;
    my %hash  = $redis->hgetall($id);
    $redis->quit();
    return %hash;
}

# Fields build_json needs from the archive hash. HGETALL used to be called here,
# which dragged along heavyweight fields like the Storable-frozen `pagefiles`
# cache and `thumbhash` on every search-result row. HMGET cuts that to only
# the fields we serialize.
my @ARCHIVE_JSON_FIELDS = qw(
  name title tags summary file isnew progress pagecount lastreadtime arcsize toc spreadstart
  firstspreadstart firstspreadstart_confidence firstspreadstart_reason firstspreadstart_v
);

# Builds a JSON object for an archive registered in the database and returns it.
# If you need to get many JSONs at once, use the multi variant.
sub get_archive_json ( $redis, $id ) {

    my $arcdata;

    eval {
        #Extra check in case we've been given a bogus ID
        die unless $redis->exists($id);

        if ( $id =~ /^TANK/ ) {

            $arcdata = build_tank_json($id);
        } else {
            # HMGET just the serialized fields — avoids pulling the
            # pagefiles Storable blob and other heavyweight hash fields.
            my @vals = @{ $redis->hmget( $id, @ARCHIVE_JSON_FIELDS ) };
            my %hash = map { ( $ARCHIVE_JSON_FIELDS[$_] => $vals[$_] ) } ( 0 .. $#ARCHIVE_JSON_FIELDS );
            $arcdata = build_json( $id, %hash );
        }
    };

    return $arcdata;
}

# Uses Redis' MULTI to get an archive JSON for each ID.
sub get_archive_json_multi (@ids) {

    my $redis = LANraragi::Model::Config->get_redis;

    # Get the archive JSON for each ID.
    my @archives;
    my @results;
    eval {
        $redis->multi;
        foreach my $id (@ids) {

            # Tanks can be mixed in with search results, and need to be handled differently than archive hashes.
            if ( $id =~ /^TANK/ ) {

                # Just get the name -- We'll have to call the tank API afterwards to get full data anyway.
                $redis->zrangebyscore( $id, 0, 0, qw{LIMIT 0 1} );
            } else {
                $redis->hmget( $id, @ARCHIVE_JSON_FIELDS );
            }
        }
        @results = $redis->exec;
        $redis->quit;
    };

    # Build the archive JSONs.
    for my $i ( 0 .. $#results ) {
        my $id = $ids[$i];

        # If we got no results for one ID/hmget, skip it.
        next unless ( $results[$i] );

        my $arcdata;

        if ( $id =~ /^TANK/ ) {
            # For tanks, $results[$i] is just the name array from zrangebyscore, not a hash
            # build_tank_json will fetch the full data
            $arcdata = build_tank_json($id);
        } else {
            # HMGET returns values in the requested field order; zip with field names.
            my @vals = @{ $results[$i] };
            my %hash = map { ( $ARCHIVE_JSON_FIELDS[$_] => $vals[$_] ) } ( 0 .. $#ARCHIVE_JSON_FIELDS );
            $arcdata = build_json( $id, %hash );
        }

        if ($arcdata) {
            push @archives, $arcdata;
        }
    }

    return @archives;
}

sub get_tags ($id) {
    my $redis = LANraragi::Model::Config->get_redis;
    my $tags  = $redis->hget( $id, "tags" );
    $redis->quit();
    return $tags // "";
}

# Internal function for building an archive JSON.
sub build_json ( $id, %hash ) {

    # Grab all metadata from the hash
    my (
        $name, $title, $tags, $summary, $file, $isnew, $progress, $pagecount, $lastreadtime, $arcsize, $toc,
        $spreadstart, $firstspreadstart, $firstspreadstart_confidence, $firstspreadstart_reason, $firstspreadstart_v
    ) = @hash{
        qw(
          name title tags summary file isnew progress pagecount lastreadtime arcsize toc
          spreadstart firstspreadstart firstspreadstart_confidence firstspreadstart_reason firstspreadstart_v
        )
    };

    $file = create_path($file);

    # Return undef if the file doesn't exist.
    return unless ( defined($file) && -e $file );

    # Parameters have been obtained, let's decode them.
    ( $_ = LANraragi::Utils::Redis::redis_decode($_) ) for ( $name, $title, $tags, $summary );

    my @chapters = ();

    if ( defined $toc ) {
        eval { $toc = decode_json($toc) };

        if ( my $decode_error = $@ ) {
            get_logger( "Archive", "lanraragi" )->error("Failed to parse ToC JSON for archive $id: $decode_error");
            $toc = undef;
        }
        if ( defined $toc && ref($toc) eq 'HASH' ) {
            foreach my $page ( keys %$toc ) {
                push @chapters, { page => $page + 0, name => $toc->{$page} };
            }
        } elsif ( defined $toc ) {
            get_logger( "Archive", "lanraragi" )->error("ToC is not a hash: $toc");
        }

        # Sort chapters by page number
        @chapters = sort { $a->{page} <=> $b->{page} } @chapters;
    }

    # Workaround if title was incorrectly parsed as blank
    if ( !defined($title) || $title =~ /^\s*$/ ) {
        $title = $name;
    }

    my $arcdata = {
        arcid        => $id,
        title        => $title,
        filename     => $name,
        tags         => $tags // "",
        summary      => $summary,
        isnew        => $isnew ? $isnew : "false",
        extension    => lc( ( split( /\./, $file ) )[-1] ),
        progress     => $progress     ? int($progress)     : 0,
        pagecount    => $pagecount    ? int($pagecount)    : 0,
        lastreadtime => $lastreadtime ? int($lastreadtime) : 0,
        size         => $arcsize      ? int($arcsize)      : 0,
        toc                      => \@chapters,
        spreadstart              => do {
            my $value = $spreadstart // '';
            $value = 'pair2' if $value eq 'none' || $value eq 'always';
            $value = 'auto' unless $value eq 'auto' || $value eq 'pair2';
            $value;
        },
        firstspreadstart            => $firstspreadstart,
        firstspreadstart_confidence => $firstspreadstart_confidence,
        firstspreadstart_reason     => $firstspreadstart_reason,
        firstspreadstart_v          => $firstspreadstart_v
    };

    return $arcdata;
}

# Ditto for Tank IDs.
sub build_tank_json ($id) {
    my %tank = LANraragi::Model::Tankoubon::get_tankoubon( $id, 1 );

    # Aggregate data of all archives in the tank
    my $aggregate_names     = "";
    my $aggregate_isnew     = 0;
    my $aggregate_pagecount = 0;
    my $latest_readtime     = 0;
    my $aggregate_size      = 0;

    my @archive_tag_strings;
    foreach my $archive_info ( @{ $tank{full_data} } ) {
        push @archive_tag_strings, %$archive_info{tags} // "";
        $aggregate_names .= %$archive_info{title} . ",";
        $aggregate_isnew     = $aggregate_isnew || (%$archive_info{isnew} eq "true");
        $aggregate_pagecount = $aggregate_pagecount + %$archive_info{pagecount};
        $aggregate_size      = $aggregate_size + %$archive_info{size};
        $latest_readtime     = max( $latest_readtime, %$archive_info{lastreadtime} // 0);
    }

    chop $aggregate_names;

    # Get unified tagset using shared function
    my $tagset = LANraragi::Model::Tankoubon::get_tank_unified_tags( $id, \@archive_tag_strings );
    my $deduped_tags = join( ",", @{ $tagset->{own_tags} }, @{ $tagset->{imputed_tags} } );

    my $arcdata = {
        arcid         => $id,
        title         => $tank{name},
        filename      => "",
        tags          => $deduped_tags,
        summary       => "Tankoubon containing: $aggregate_names",
        isnew         => $aggregate_isnew ? "true" : "false",
        extension     => ".tank",
        progress      => $tank{progress} || 0,
        pagecount     => $aggregate_pagecount,
        lastreadtime  => $latest_readtime,
        size          => $aggregate_size,
        archive_count => scalar @{ $tank{archives} }
    };

    return $arcdata;
}

# drop_database()
# Drops the entire database. Hella dangerous
# TODO: Might be worth it to add versions that only do flushdb on certain databases like the config/archive data one?
sub drop_database {
    my $redis = LANraragi::Model::Config->get_redis;

    $redis->flushall();
    $redis->quit;
}

# clean_database()
# Remove entries from the database that don't have a matching archive on the filesystem.
# Returns the number of entries deleted/unlinked.
sub clean_database {
    my $redis        = LANraragi::Model::Config->get_redis;
    my $redis_config = LANraragi::Model::Config->get_redis_config;
    my $logger       = get_logger( "Archive", "lanraragi" );

    eval {
        # Save an autobackup somewhere before cleaning
        my $outfile = getcwd() . "/autobackup.json";
        $logger->info("Saving automatic backup to $outfile");
        open( my $fh, '>', $outfile );
        print $fh LANraragi::Model::Backup::build_backup_JSON();
        close $fh;
    };

    if ($@) {
        $logger->warn("Unable to open a file to save backup before cleaning database! $@");
    }

    # Get the filemap for ID checks later down the line
    my @filemapids = $redis_config->exists("LRR_FILEMAP") ? $redis_config->hvals("LRR_FILEMAP") : ();
    my %filemap    = map { $_ => 1 } @filemapids;

    # Archive IDs via maintained set (B.3). Lazy backfill inside.
    my @keys = all_archive_ids($redis);

    my $deleted_arcs  = 0;
    my $unlinked_arcs = 0;

    # Batch-fetch file paths in bounded pipelines instead of 2N serial round trips.
    my %cached_files;
    my $batch_size = 256;
    for ( my $i = 0; $i < @keys; $i += $batch_size ) {
        my $end = $i + $batch_size - 1;
        $end    = $#keys if $end > $#keys;
        for my $id ( @keys[ $i .. $end ] ) {
            $redis->hget( $id, "file", sub { $cached_files{$id} = [ $_[0], $_[1] ] } );
        }
        $redis->wait_all_responses;
    }

    foreach my $id (@keys) {
        my ( $raw_file, $err ) = @{ $cached_files{$id} || [] };

        if ( defined $err ) {
            _load_archive_model();
            LANraragi::Model::Archive::delete_archive($id);
            $deleted_arcs++;
            next;
        }

        # Check if the linked file exists
        my $file = defined $raw_file ? create_path($raw_file) : "";
        unless ( defined $file && $file ne "" && -e $file ) {
            _load_archive_model();
            LANraragi::Model::Archive::delete_archive($id);
            $deleted_arcs++;
            next;
        }

        # If the linked file exists, check if its ID is in the filemap
        unless ( $file eq "" || exists $filemap{$id} ) {
            $logger->warn("File exists but its ID is no longer $id!");
            $logger->warn("Trying to find its new ID in the Shinobu filemap...");

            if ( $redis_config->hexists( "LRR_FILEMAP", $file ) ) {
                my $newid = $redis_config->hget( "LRR_FILEMAP", $file );
                $logger->warn("Found $newid in the filemap! Changing ID from $id to it.");

                if ( $redis->exists($newid) ) {
                    $logger->warn("ID $newid already exists in the database! Deleting orphan record for old ID $id.");
                    # Blank the file ref first so delete_archive's -e check skips the file
                    # (the file now belongs to $newid, we must not unlink it).
                    $redis->hset( $id, "file", "" );
                    _load_archive_model();
                    LANraragi::Model::Archive::delete_archive($id);
                    $deleted_arcs++;
                } else {
                    change_archive_id( $id, $newid );
                    $redis_config->hset( "LRR_FILEMAP", $file, $newid );
                }

            } else {
                $logger->warn("File $file not found in the filemap! Removing file reference in the database entry for $id.");
                $redis->hset( $id, "file", "" );
                $unlinked_arcs++;
            }

        }
    }

    $redis->quit;
    $redis_config->quit;

    # clean_database may blank/remove the file path for any number of ids, so
    # drop the whole per-worker id->path memo rather than tracking per-id.
    _load_archive_model();
    LANraragi::Model::Archive::invalidate_archive_path_cache();

    return ( $deleted_arcs, $unlinked_arcs );
}

sub set_title ( $id, $newtitle ) {

    my $redis        = LANraragi::Model::Config->get_redis;
    my $redis_search = LANraragi::Model::Config->get_redis_search;

    if ( $newtitle ne "" ) {

        # Remove old title from search set
        if ( $redis->hexists( $id, "title" ) ) {
            my $oldtitle = lc( LANraragi::Utils::Redis::redis_decode( $redis->hget( $id, "title" ) ) );
            $oldtitle = trim($oldtitle);
            $oldtitle = trim_CRLF($oldtitle);
            $oldtitle = LANraragi::Utils::Redis::redis_encode($oldtitle);
            $redis_search->zrem( "LRR_TITLES", "$oldtitle\0$id" );
        }

        # Set actual title in metadata DB
        $redis->hset( $id, "title", LANraragi::Utils::Redis::redis_encode($newtitle) );

        # Set title/ID key in search set
        $newtitle = lc($newtitle);
        $newtitle = trim($newtitle);
        $newtitle = trim_CRLF($newtitle);
        $newtitle = LANraragi::Utils::Redis::redis_encode($newtitle);
        $redis_search->zadd( "LRR_TITLES", 0, "$newtitle\0$id" );
    }
    $redis->quit;
    $redis_search->quit;
}

# Set $tags for the archive with id $id.
# Set $append to 1 if you want to append the tags instead of replacing them.
sub set_tags ( $id, $newtags, $append = 0 ) {

    my $redis   = LANraragi::Model::Config->get_redis;
    my $oldtags = $redis->hget( $id, "tags" );
    $oldtags = LANraragi::Utils::Redis::redis_decode($oldtags);
    my $original_oldtags = $oldtags // "";

    if ($append) {

        # If the new tags are empty, don't do anything
        unless ( length $newtags ) { return; }

        if ($oldtags) {
            $oldtags = trim($oldtags);

            if ( $oldtags ne "" ) {
                $newtags = $oldtags . "," . $newtags;
            }
        }
    }

    $newtags = join_tags_to_string( uniq( split_tags_to_array($newtags) ) );

    # Update sets depending on the added/removed tags
    update_indexes( $id, $oldtags, $newtags );

    $redis->hset( $id, "tags", LANraragi::Utils::Redis::redis_encode($newtags) );
    $redis->quit;

    # Update imputed indexes for any tanks containing this archive
    foreach my $tank_id ( LANraragi::Model::Tankoubon::get_tankoubons_containing_archive($id) ) {
        LANraragi::Model::Tankoubon::update_tank_imputed_indexes( $tank_id, [ split_tags_to_array($original_oldtags) ] );
    }

    invalidate_cache();
}

sub set_summary ( $id, $summary ) {

    my $redis = LANraragi::Model::Config->get_redis;
    $redis->hset( $id, "summary", LANraragi::Utils::Redis::redis_encode($summary) );
    $redis->quit;
}

# Set $isnew for the archive with id $id.
sub set_isnew ( $id, $isnew ) {

    my $redis        = LANraragi::Model::Config->get_redis;
    my $redis_search = LANraragi::Model::Config->get_redis_search;

    # Just set isnew for the provided ID.
    my $newval = $isnew ne "false" ? "true" : "false";

    $redis->hset( $id, "isnew", $newval );

    if ( $newval eq "true" ) {
        $redis_search->sadd( "LRR_NEW", $id );
    } else {
        $redis_search->srem( "LRR_NEW", $id );
    }

    $redis_search->quit;
    $redis->quit;

    invalidate_cache();
}

# Splits both old and new tags, and:
# Removes the ID from all sets of the old tags
# Adds it back to all sets of the new tags.
sub update_indexes ( $id, $oldtags, $newtags ) {

    my $is_tank = ( $id =~ /^TANK/ );
    my $redis   = LANraragi::Model::Config->get_redis_search;
    $redis->multi;

    my @oldtags  = split( /,\s?/, $oldtags // "" );
    my @newtags  = split( /,\s?/, $newtags // "" );
    my $has_tags = 0;

    foreach my $tag (@oldtags) {

        unless ($is_tank) {
            if ( $tag =~ /source:(.*)/i ) {
                my $url = trim_url($1);
                $redis->hdel( "LRR_URLMAP", $url );
            }
        }

        # Tag is lowercased here to avoid redundancy/dupes
        $tag = LANraragi::Utils::Redis::redis_encode( lc($tag) );

        # Update tag index and stats for the tag
        $redis->srem( "INDEX_" . $tag, $id );
        $redis->zincrby( "LRR_STATS", -1, $tag );
    }

    foreach my $tag (@newtags) {

        # The following are basic and therefore don't count as "tagged"
        $has_tags = 1 unless $tag =~ /(artist|parody|series|language|event|group|date_added|timestamp|source):.*/;

        unless ($is_tank) {
            # If the tag is a source: tag, add it to the URL index
            if ( $tag =~ /source:(.*)/i ) {
                my $url = trim_url($1);
                $redis->hset( "LRR_URLMAP", $url, $id );
            }
        }

        $tag = LANraragi::Utils::Redis::redis_encode( lc($tag) );

        # Update tag index and stats for the tag
        $redis->sadd( "INDEX_" . $tag, $id );
        $redis->zincrby( "LRR_STATS", 1, $tag );

        # Maintain the lex-sorted set of index names (B.4) so Search.pm can
        # ZRANGEBYLEX instead of KEYS 'INDEX_*'.
        $redis->zadd( "LRR_TAG_INDEX_NAMES", 0, "INDEX_" . $tag );
    }

    # Add or remove the ID from the untagged list (not applicable to tanks)
    unless ($is_tank) {
        if ($has_tags) {
            $redis->srem( "LRR_UNTAGGED", $id );
        } else {
            $redis->sadd( "LRR_UNTAGGED", $id );
        }
    }

    $redis->exec;
    $redis->quit;
}

# This function is used for all ID computation in LRR.
# Takes the path to the file as an argument.
# Keep the prefix ID as the compatibility identifier for existing archives.
sub resolve_archive_id ( $file, $prefix_id, $redis, $mapped_id = undef, $separate_copy = 0 ) {
    if ( defined $mapped_id && $redis->exists($mapped_id) ) {
        my $mapped_path = get_archive_path($redis, $mapped_id);
        return $mapped_id if defined $mapped_path && "$mapped_path" eq "$file";
    }
    my $canonical = $redis->exists($prefix_id) ? get_archive_path($redis, $prefix_id) : undef;
    return $prefix_id if defined $canonical && "$canonical" eq "$file";
    if ( !defined $canonical ) {
        my $config = LANraragi::Model::Config->get_redis_config;
        my $split = $config->sismember('LRR_SPLIT_PREFIXES', $prefix_id);
        $config->quit;
        return $prefix_id unless $split;
    }
    my $digest = sub ($path) {
        open_path_or_die( my $handle, '<:raw', $path );
        my $sha = Digest::SHA->new(256);
        $sha->addfile($handle);
        close $handle;
        return $sha->hexdigest;
    };
    my $full_hash = $digest->($file);
    my $variant_id = sha1_hex("lrr-content:$prefix_id:$full_hash");
    my $copy_id = sub ($content_id) {
        my $relative = "$file";
        my $root = LANraragi::Model::Config->get_userdir;
        $relative =~ s/^\Q$root\E[\\\/]?//;
        $relative = encode_utf8($relative) if utf8::is_utf8($relative);
        return sha1_hex("lrr-copy:$content_id:$relative");
    };
    if ( defined $canonical && -f $canonical ) {
        return $separate_copy ? $copy_id->($prefix_id) : $prefix_id
            if $digest->($canonical) eq $full_hash;
    }
    # A previously separated variant keeps its ID even after the original is
    # deleted. Confirm its bytes instead of treating a prefix match as proof.
    if ( $redis->exists($variant_id) ) {
        my $variant = get_archive_path($redis, $variant_id);
        if ( defined $variant && -f $variant ) {
            die "Full-content identity changed; rescan the archive before uploading.\n"
                unless $digest->($variant) eq $full_hash;
            return $separate_copy && "$variant" ne "$file" ? $copy_id->($variant_id) : $variant_id;
        }
        return $variant_id;
    }
    return $variant_id if defined $canonical && -f $canonical;
    return $prefix_id;
}

sub compute_id ($file) {

    #Read the first 512 KBs only (allows for faster disk speeds )
    open_path_or_die( my $handle, '<:raw', $file );
    my $data;
    my $len = read $handle, $data, 512000;
    close $handle;

    #Compute a SHA-1 hash of this data
    my $ctx = Digest::SHA->new(1);
    $ctx->add($data);
    my $digest = $ctx->hexdigest;

    if ( $digest eq "da39a3ee5e6b4b0d3255bfef95601890afd80709" ) {
        die "Computed ID is for a null value, invalid source file.";
    }

    return $digest;

}

# Bust the current search cache in Redis.
# Bumps LRR_SEARCHCACHE_GEN so previously-written entries (keyed by the old gen) become
# unreachable by reads. They carry a TTL and expire naturally — no blocking mass DEL.
# Clears the legacy LRR_SEARCHCACHE hash and re-sets the `created` sentinel that metrics
# consumers read. Any residual pre-migration entries in that hash are dropped here too.
# Add "1" as a parameter to rebuild stat hashes as well. (Use with caution!)
sub invalidate_cache ( $rebuild_indexes = 0 ) {

    my $redis = LANraragi::Model::Config->get_redis_search;
    $redis->incr("LRR_SEARCHCACHE_GEN");
    $redis->del("LRR_SEARCHCACHE");
    $redis->hset( "LRR_SEARCHCACHE", "created", time );
    $redis->quit();

    if ($rebuild_indexes) {
        LANraragi::Model::Config->get_minion->enqueue( build_stat_hashes => [] => { priority => 3 } );
    }
}

sub save_computed_tagrules ($tagrules) {

    my $redis = LANraragi::Model::Config->get_redis_config;
    $redis->del("LRR_TAGRULES");

    if (@$tagrules) {
        my @flat         = reverse flat(@$tagrules);
        my @encoded_flat = map { LANraragi::Utils::Redis::redis_encode($_) } @flat;
        $redis->lpush( "LRR_TAGRULES", @encoded_flat );
    }

    $redis->quit();
    return;
}

sub get_computed_tagrules {
    my @tagrules;

    my $redis = LANraragi::Model::Config->get_redis_config;

    if ( $redis->exists("LRR_TAGRULES") ) {
        my @flattened_rules = $redis->lrange( "LRR_TAGRULES", 0, -1 );
        my @decoded_rules   = map { LANraragi::Utils::Redis::redis_decode($_) } @flattened_rules;
        @tagrules = unflat_tagrules( \@decoded_rules );
    } else {
        @tagrules = tags_rules_to_array( restore_CRLF( LANraragi::Model::Config->get_tagrules ) );
        if (@tagrules) {
            my @encoded_flat = map { LANraragi::Utils::Redis::redis_encode($_) } reverse flat(@tagrules);
            $redis->lpush( "LRR_TAGRULES", @encoded_flat );
        }
    }

    $redis->quit();
    return @tagrules;
}

sub add_arcsize ( $redis, $id ) {
    my $file = get_archive_path( $redis, $id );
    $redis->hset( $id, "arcsize", -s $file );
}

sub get_arcsize ( $redis, $id ) {
    return $redis->hget( $id, "arcsize" );
}

# DEPRECATED - Please use LANraragi::Utils::Redis::redis_decode instead, this function will be removed at some point
sub redis_encode ($data) {
    return LANraragi::Utils::Redis::redis_encode($data);
}

# DEPRECATED - Please use LANraragi::Utils::Redis::redis_decode instead, this function will be removed at some point
sub redis_decode ($data) {
    return LANraragi::Utils::Redis::redis_decode($data);
}

1;

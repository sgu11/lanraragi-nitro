package LANraragi::Model::Search;

use feature qw(signatures);
no warnings 'experimental::signatures';

use strict;
use warnings;
use utf8;

use List::Util qw(min);
use Redis;
use Storable qw/ nfreeze thaw /;
use Sort::Naturally;
use Cpanel::JSON::XS qw(decode_json encode_json);
use Digest::SHA qw(sha256_hex);
use Time::HiRes      qw(time);

use LANraragi::Utils::Generic qw(intersect_arrays);
use LANraragi::Utils::String  qw(trim);
use LANraragi::Utils::Redis   qw(redis_decode redis_encode);
use LANraragi::Utils::RedisScript qw(evalsha_cached);
use LANraragi::Utils::SearchCache qw(store_results read_result_page);
use LANraragi::Utils::Logging qw(get_logger);

use LANraragi::Model::Archive;
use LANraragi::Model::Category;
use LANraragi::Model::Metrics;
use LANraragi::Model::Tankoubon qw(tank_has_archive_in_set get_tank_unified_tags);

# Wall time of the sort phase of the last search_uncached call, read back by
# do_search for phase metrics. Workers serve one request at a time, so a
# package scalar is safe scratch space.
my $last_sort_seconds = 0;

# Preserve parameter boundaries even when filters and namespaces contain hyphens.
sub search_cache_key (@parts) {
    return 'v3:' . sha256_hex( encode_json( [ map { defined $_ ? "$_" : "" } @parts ] ) );
}

# Progress writes intentionally do not invalidate metadata/sort caches.
# Dynamic categories can carry the same live predicates as the explicit filter.
sub search_depends_on_progress ( $filter, $category_id, $sortkey, $hidecompleted ) {
    return 1 if $hidecompleted || ( $sortkey // "" ) eq "lastread";
    my @tokens = compute_search_filter($filter);
    if ( length( $category_id // "" ) ) {
        my %category = LANraragi::Model::Category::get_category($category_id);
        push @tokens, compute_search_filter( $category{search} ) if $category{search};
    }
    return scalar grep { $_->{tag} =~ /^read:(?:>=|<=|>|<)?\d+$/ } @tokens;
}

# do_search (filter, category_id, page, key, order, newonly, untaggedonly, grouptanks, hidecompleted)
# Performs a search on the database.
sub do_search ( $filter, $category_id, $start, $sortkey, $sortorder, $newonly, $untaggedonly, $grouptanks, $hidecompleted ) {

    my $start_time = time();

    $filter  //= "";
    $sortkey //= "";

    my $redis  = LANraragi::Model::Config->get_redis_search;
    my $logger = get_logger( "Search Engine", "lanraragi" );

    unless ( $redis->exists("LAST_JOB_TIME") ) {
        $logger->warn("Search engine is not initialized yet. Please wait a few seconds.");

        # TODO - This is the only case where the API returns -1, but it's not really handled well clientside at the moment.
        return ( -1, -1, () );
    }

    $filter = $filter // "";
    my $tankcount = $redis->scard("LRR_TANKGROUPED") + 0;

    # Tank-id count via the LRR_TANKS maintained set (B.3). Falls back to a
    # KEYS scan + backfill inside all_tank_ids on first run after upgrade.
    my $tank_redis = LANraragi::Model::Config->get_redis;
    my $tankidscount;
    my $maintained = $tank_redis->scard("LRR_TANKS") + 0;
    if ($maintained) {
        $tankidscount = $maintained;
    } else {
        $tankidscount = scalar LANraragi::Utils::Database::all_tank_ids($tank_redis);
    }
    $tank_redis->quit;

    # Total number of archives (as int)
    my $total = $grouptanks ? $tankcount : $redis->zcard("LRR_TITLES") - $tankidscount;

    # Look in searchcache first
    my $sortorder_inv = $sortorder ? 0 : 1;
    my $cachekey = search_cache_key( $category_id, $filter, $sortkey, $sortorder, $newonly, $untaggedonly, $grouptanks, $hidecompleted );
    my $cachekey_inv =
      search_cache_key( $category_id, $filter, $sortkey, $sortorder_inv, $newonly, $untaggedonly, $grouptanks, $hidecompleted );
    my $live = search_depends_on_progress( $filter, $category_id, $sortkey, $hidecompleted );
    # Capture once: a concurrent invalidation must not publish old results into
    # the new generation, including the full-corpus order built below.
    my $gen = $redis->get("LRR_SEARCHCACHE_GEN") // 0;

    my $preamble_done = time();
    my $keysperpage = LANraragi::Model::Config->get_pagesize;
    my ( $cachehit, $filtered_count, @filtered ) = $live ? (0, 0) : read_result_page(
        $redis, "LRR_SEARCHCACHE:$gen:$cachekey", "LRR_SEARCHCACHE:$gen:$cachekey_inv", $start, $keysperpage
    );
    my $cacheget_done = time();

    my $cache_status   = $live ? "bypass" : $cachehit ? "hit" : "miss";
    my $search_seconds = 0;
    my $sort_seconds   = 0;

    # Don't use cache for history searches since setting lastreadtime doesn't (and shouldn't) cachebust
    unless ($cachehit) {
        $logger->debug("No cache available (or history-sorted search), doing a full DB parse.");
        my $keyed_count;
        ( $keyed_count, @filtered ) =
          search_uncached( $category_id, $filter, $sortkey, $sortorder, $newonly, $untaggedonly, $grouptanks, $hidecompleted, $gen );
        $search_seconds = time() - $cacheget_done;
        $sort_seconds   = $last_sort_seconds;

        # Per-entry TTL (5 min). invalidate_cache bumps LRR_SEARCHCACHE_GEN which makes every prior key unreachable;
        # those old keys expire naturally via TTL rather than via a blocking mass DEL.
        eval {
            store_results( $redis, "LRR_SEARCHCACHE:$gen:$cachekey", $keyed_count, \@filtered ) unless $live;
        };
        if ($@) {
            $logger->warn("Failed to write search result cache: $@");
        }
    }
    $redis->quit();

    LANraragi::Model::Metrics::record_search_metrics(
        cache_status     => $cache_status,
        duration_seconds => time() - $start_time,
        preamble_seconds => $preamble_done - $start_time,
        cacheget_seconds => $cacheget_done - $preamble_done,
        filter_seconds   => $search_seconds - $sort_seconds,
        sort_seconds     => $sort_seconds,
    );

    return ( $total, $filtered_count, @filtered ) if $cachehit;

    # If start is negative, return all possible data.
    if ( $start == -1 ) {
        return ( $total, $#filtered + 1, @filtered );
    }

    # Only get the first X keys
    # Return total keys and the filtered ones
    my $end = min( $start + $keysperpage - 1, $#filtered );
    return ( $total, $#filtered + 1, @filtered[ $start .. $end ] );
}

sub check_cache ( $cachekey, $cachekey_inv, $gen = undef ) {
    my $redis = LANraragi::Model::Config->get_redis_search;
    $gen //= $redis->get("LRR_SEARCHCACHE_GEN") // 0;
    my ( $hit, $count, @ids ) = read_result_page(
        $redis, "LRR_SEARCHCACHE:$gen:$cachekey", "LRR_SEARCHCACHE:$gen:$cachekey_inv", -1, 0
    );
    $redis->quit();
    return ( $hit, @ids );
}

# Grab all our IDs, then filter them down according to the following filters and tokens' ID groups.
sub search_uncached ( $category_id, $filter, $sortkey, $sortorder, $newonly, $untaggedonly, $grouptanks, $hidecompleted, $gen = undef ) {

    my $redis    = LANraragi::Model::Config->get_redis_search;
    my $redis_db = LANraragi::Model::Config->get_redis;
    my $logger   = get_logger( "Search Core", "lanraragi" );

    # Compute search filters
    my @tokens = compute_search_filter($filter);

    # Prepare array: For each token, we'll have a list of matching archive IDs.
    # We intersect those lists as we proceed to get the final result.
    my @filtered;
    if ($grouptanks) {

        # Start with our tank IDs, and all other archive IDs that aren't in tanks
        @filtered = $redis->smembers("LRR_TANKGROUPED");
    } else {

        # Start with all our archive IDs. Tank IDs won't be present in this search.
        @filtered = LANraragi::Utils::Database::all_archive_ids($redis_db);
    }

    # If we're using a category, we'll need to get its source data first.
    my %category = LANraragi::Model::Category::get_category($category_id);

    if (%category) {

        # If the category is dynamic, get its search predicate and add it to the tokens.
        # If it's static however, we can use its ID list as the base for our result array.
        if ( $category{search} ne "" ) {
            my @cat_tokens = compute_search_filter( $category{search} );
            push @tokens, @cat_tokens;
        } else {
            @filtered = intersect_arrays( $category{archives}, \@filtered, 0 );
        }
    }

    # If the untagged filter is enabled, call the untagged files API
    if ($untaggedonly) {
        my @untagged = $redis->smembers("LRR_UNTAGGED");
        @filtered = intersect_arrays( \@untagged, \@filtered, 0 );
    }

    # Check new filter
    if ($newonly) {
        my @new     = $redis->smembers("LRR_NEW");
        my %new_set = map { $_ => 1 } @new;
        @filtered = grep { /^TANK/ ? tank_has_archive_in_set( $_, \%new_set ) : $new_set{$_} } @filtered;
    }

    # Iterate through each token and intersect the results with the previous ones.
    unless ( scalar @tokens == 0 || scalar @filtered == 0 ) {
        foreach my $token (@tokens) {

            my $tag     = $token->{tag};
            my $isneg   = $token->{isneg};
            my $isexact = $token->{isexact};

            $logger->debug("Searching for $tag, isneg=$isneg, isexact=$isexact");

            # Encode tag as we'll use it in redis operations
            $tag = redis_encode($tag);

            my @ids = ();

           # Specific case for pagecount searches
           # You can search for galleries with a specific number of pages with pages:20, or with a page range: pages:>20 pages:<=30.
           # Or you can search for galleries with a specific number of pages read with read:20, or any pages read: read:>0
            if ( $tag =~ /^(read|pages):(>|<|>=|<=)?(\d+)$/ ) {
                my $col       = $1;
                my $operator  = $2;
                my $pagecount = $3;

                # If no operator is specified, we assume it's an exact match
                $operator = "=" if !$operator;
                $logger->debug("Searching for IDs with $operator $pagecount $col");

                # Change the column based off the tag searched.
                # "pages" -> "pagecount"
                # "read" -> "progress"
                $col = $col eq "pages" ? "pagecount" : "progress";

                # Bound queued callbacks while avoiding one network round-trip per archive.
                my @archives = grep { !/^TANK/ } @filtered;
                while (@archives) {
                    my @batch = splice @archives, 0, 256;
                    my %counts;
                    my $error;
                    foreach my $id (@batch) {
                        $redis_db->hget( $id, $col, sub {
                            my ( $reply, $err ) = @_;
                            $error //= $err;
                            $counts{$id} = $reply || 0;
                        } );
                    }
                    $redis_db->wait_all_responses;
                    die $error if defined $error;
                    foreach my $id (@batch) {
                        my $count = $counts{$id};
                        if (   ( $operator eq "=" && $count == $pagecount )
                            || ( $operator eq ">"  && $count > $pagecount )
                            || ( $operator eq ">=" && $count >= $pagecount )
                            || ( $operator eq "<"  && $count < $pagecount )
                            || ( $operator eq "<=" && $count <= $pagecount ) ) {
                            push @ids, $id;
                        }
                    }
                }
            } else {

                # For exact tag searches, just check if an index for it exists
                if ($isexact) {

                    # Get the list of IDs for this tag
                    @ids = $redis->smembers("INDEX_$tag") if $redis->exists("INDEX_$tag");
                    $logger->debug( "Found tag index for $tag, containing " . scalar @ids . " IDs" );
                } else {

                    # Walk the LRR_TAG_INDEX_NAMES lex-sorted set (B.4) instead of
                    # KEYS 'INDEX_*'. Namespaced tag ("ns:val*") gets a prefix
                    # ZRANGEBYLEX; bare tag ("*val*") needs a full scan + regex.
                    my @keys = _index_keys_matching( $redis, $tag );

                    # Get the list of IDs for each key
                    foreach my $key (@keys) {
                        my @keyids = $redis->smembers($key);
                        $logger->trace( "Found index $key for $tag, containing " . scalar @ids . " IDs" );
                        push @ids, @keyids;
                    }
                }

                # Append fuzzy title search.
                # Exact tokens without glob/escape chars are a pure "title\x00" prefix
                # match — LRR_TITLES is lex-sorted (all scores 0), so ZRANGEBYLEX
                # answers in one round-trip instead of a full COUNT-chunked ZSCAN.
                if ( $isexact && $tag !~ /[\\*?\[\]]/ ) {
                    my @matches = $redis->zrangebylex( "LRR_TITLES", "[$tag\x00", "[$tag\x00\x{ff}" );
                    foreach my $title (@matches) {
                        $logger->trace("Found title match: $title");
                        push @ids, substr( $title, index( $title, "\x00" ) + 1 );
                    }
                } else {
                    my $namesearch = $isexact ? "$tag\x00*" : "*$tag*";
                    my $scan       = -1;
                    while ( $scan != 0 ) {

                        # First iteration
                        if ( $scan == -1 ) { $scan = 0; }
                        $logger->trace("Scanning for $namesearch, cursor=$scan");

                        # COUNT 5000: at 10k-archive scale a COUNT of 100 turns this
                        # scan into ~100 sequential round-trips per token.
                        my @result = $redis->zscan( "LRR_TITLES", $scan, "MATCH", $namesearch, "COUNT", 5000 );
                        $scan = $result[0];

                        foreach my $title ( @{ $result[1] } ) {

                            if ( $title eq "0" ) { next; }    # Skip scores
                            $logger->trace("Found title match: $title");

                            # Strip everything before \x00 to get the ID out of the key
                            my $id = substr( $title, index( $title, "\x00" ) + 1 );
                            push @ids, $id;
                        }
                    }
                }
            }

            if ( scalar @ids == 0 && !$isneg ) {

                # No more results, we can end search here
                $logger->trace("No results for this token, halting search.");
                @filtered = ();
                last;
            } else {
                $logger->trace( "Found " . scalar @ids . " results for this token." );

                # Intersect the new list with the previous ones
                @filtered = intersect_arrays( \@ids, \@filtered, $isneg );

                if ( scalar @filtered == 0 ) {
                    $logger->trace("No more results after intersection, halting search.");
                    last;
                }
            }
        }
    }

    # Hide completed archives (Consider an archive read if progress is past 85 % of total)
    if ($hidecompleted) {

        # Separate tanks from regular archives (It's likely we'll need a progress search index once tanks are live)
        my @tanks     = grep { /^TANK/ } @filtered;
        my @non_tanks = grep { !/^TANK/ } @filtered;

        if ( scalar @non_tanks > 0 ) {

            # Use a Lua script to check completion status in bulk, avoiding per-ID round-trips
            my $script = <<'LUA';
            local result = {}
            for i = 1, #ARGV do
                local id = ARGV[i]
                local progress  = tonumber(redis.call('HGET', id, 'progress')  or "0") or 0
                local pagecount = tonumber(redis.call('HGET', id, 'pagecount') or "0") or 0
                if not (pagecount > 0 and (progress / pagecount) > 0.85) then
                    result[#result + 1] = id
                end
            end
            if #result == 0 then return "[]" end
            return cjson.encode(result)
LUA

            my @incomplete;
            while (@non_tanks) {
                my @batch = splice @non_tanks, 0, 256;
                my $data = eval { decode_json( evalsha_cached( $redis_db, "hidecompleted", $script, @batch ) ) };
                if ($@) {
                    $logger->debug("Lua unavailable or failed for hidecompleted filter, falling back to per-ID queries. ($@)");
                    push @incomplete, grep {
                        my $progress  = $redis_db->hget( $_, "progress" )  || 0;
                        my $pagecount = $redis_db->hget( $_, "pagecount" ) || 0;
                        !( $pagecount > 0 && ( $progress / $pagecount > 0.85 ) );
                    } @batch;
                } else {
                    push @incomplete, @$data;
                }
            }
            @non_tanks = @incomplete;
        }

        @filtered = ( @tanks, @non_tanks );
    }

    $last_sort_seconds = 0;

    if ( scalar @filtered > 0 ) {
        $logger->debug( "Found " . scalar @filtered . " results after filtering." );

        my $sort_start = time();

        if ( !$sortkey ) {
            $sortkey = "title";
        }

        my $small_namespace_result = $sortkey ne "title" && scalar(@filtered) <= 128
            && scalar(@filtered) * 8 < $redis->zcard("LRR_TITLES");
        if ( $sortkey eq "lastread" || $small_namespace_result ) {

            # lastread order changes without a cache-gen bump (reading doesn't
            # invalidate caches), so it's sorted per-request, never from cache.
            my $keyed_count;
            ( $keyed_count, @filtered ) = sort_results( $sortkey, $sortorder, @filtered );
            $last_sort_seconds = time() - $sort_start;

            $redis->quit();
            $redis_db->quit();
            return ( $keyed_count, @filtered );
        }

        # Every other sortkey (title nsort, tag namespaces like date_added)
        # depends only on archive metadata, which bumps LRR_SEARCHCACHE_GEN on
        # change — so the full-library ascending order is computed once per
        # (gen, sortkey) and shared by every query instead of re-sorted per
        # cache miss.
        my ( $order_keyed_count, @ordered ) = get_sort_order( $redis, $redis_db, $sortkey, $gen );

        # Walk the full order and keep the IDs that survived filtering.
        # Survivors inside the keyed prefix of the full order form the keyed
        # prefix of the result.
        my %leftover = map { $_ => 1 } @filtered;
        my @sorted;
        my $keyed_count = 0;
        for my $i ( 0 .. $#ordered ) {
            my $id = $ordered[$i];
            next unless delete $leftover{$id};
            push @sorted, $id;
            $keyed_count++ if $i < $order_keyed_count;
        }

        # Safety net: IDs not present in the cached order (shouldn't happen
        # within a generation) go to the back instead of being dropped.
        if ( scalar @sorted < scalar @filtered ) {
            push @sorted, grep { $leftover{$_} } @filtered;
        }

        # Descending order reverses the keyed prefix only; unkeyed entries
        # stay at the back (same convention as check_cache's inverse path).
        if ( $sortorder && $keyed_count > 0 ) {
            if ( $keyed_count < scalar @sorted ) {
                @sorted = ( reverse( @sorted[ 0 .. $keyed_count - 1 ] ), @sorted[ $keyed_count .. $#sorted ] );
            } else {
                @sorted = reverse @sorted;
            }
        }
        $last_sort_seconds = time() - $sort_start;

        $redis->quit();
        $redis_db->quit();
        return ( $keyed_count, @sorted );
    }

    $redis->quit();
    $redis_db->quit();

    # No results
    return ( -1, @filtered );
}

# Transform the search engine syntax into a list of tokens.
# A token object contains the tag, whether it must be an exact match, and whether it must be absent.
sub compute_search_filter ($filter) {

    my $logger = get_logger( "Search Core", "lanraragi" );
    my @tokens = ();
    if ( !$filter ) { $filter = ""; }

    # Special characters:
    # "" for exact search (or $, but is that one really useful now?)
    # ?/_ for any character
    # * % for multiple characters
    # - to exclude the next tag

    $b = reverse($filter);
    while ( $b ne "" ) {

        my $char  = chop $b;
        my $isneg = 0;

        # Skip spaces
        while ( $char eq " " && $b ne "" ) {
            $char = chop $b;
        }

        if ( $char eq "-" ) {
            $isneg = 1;
            $char  = chop $b;
        }

        # Get characters until the next comma, or the next " if the following char is "
        my $delimiter = ',';
        if ( $char eq '"' ) {
            $delimiter = '"';
            $char      = chop $b;
        }

        my $tag     = "";
        my $isexact = 0;
      TAGBUILD: while (1) {
            if ( $char eq $delimiter || $char eq "" ) { last TAGBUILD; }
            $tag  = $tag . $char;    # Add characters in reverse order since we used reverse earlier on
            $char = chop $b;
        }

        #If last char is $ or delimiter was ", enable isexact
        if ( $delimiter eq '"' ) {
            $isexact = 1;

            # Quotes then $ is an accepted syntax, even though it does nothing
            $char = chop $b;
            unless ( $char eq "\$" ) {
                $b = $b . $char;
            }
        } else {
            $char = chop $tag;
            if ( $char eq "\$" ) {
                $isexact = 1;
            } else {
                $tag = $tag . $char;
            }
        }

        # Escape already present regex characters
        $logger->debug("Pre-escaped tag: $tag");

        $tag = trim($tag);

        # Escape characters according to redis zscan rules
        $tag =~ s/([\[\]\^\\])/\\$1/g;

        # Replace placeholders with glob-style patterns,
        # ? or _ => ?
        $tag =~ s/\_/\?/g;

        # * or % => *
        $tag =~ s/\%/\*/g;

        if ( $tag ne "" ) {    # Blank tokens shouldn't be added as theyll slow down search
            push @tokens,
              { tag     => lc($tag),
                isneg   => $isneg,
                isexact => $isexact
              };
        }

    }
    return @tokens;
}

# Full-corpus ascending sort order, cached per (searchcache gen, sortkey).
# Stored in the search DB under the same generation prefix as the query cache,
# so metadata changes (gen bump) and build_stat_hashes' FLUSHDB invalidate both
# together. Returns (keyed_count, @ordered_ids); IDs missing the sort namespace
# sit at the back, past the keyed prefix.
sub get_sort_order ( $redis, $redis_db, $sortkey, $gen = undef ) {

    my $logger = get_logger( "Search Sort", "lanraragi" );

    $gen //= $redis->get("LRR_SEARCHCACHE_GEN") // 0;
    my $cachekey = "LRR_SORTCACHE:v2:$gen:" . redis_encode($sortkey);

    my $frozendata = eval { $redis->get($cachekey) };
    if ( defined $frozendata && length $frozendata ) {
        $logger->debug("Using cached $sortkey sort order.");
        my @cached      = @{ thaw $frozendata };
        my $keyed_count = shift @cached;
        return ( $keyed_count, @cached );
    }

    my $keyed_count;
    my @ordered;

    if ( $sortkey eq "title" ) {

        # LRR_TITLES is lex-sorted but not naturally-sorted; the nsort over the
        # full title list is the expensive part this cache amortizes.
        @ordered = nsort( $redis->zrangebylex( "LRR_TITLES", "-", "+" ) );

        # Remove the titles from the keys, which are stored as "title\x00id"
        @ordered     = map { substr( $_, index( $_, "\x00" ) + 1 ) } @ordered;
        $keyed_count = scalar @ordered;
    } else {

        # Sort every archive and tank; any query result is a subset of this.
        my @corpus = LANraragi::Utils::Database::all_archive_ids($redis_db);
        push @corpus, LANraragi::Utils::Database::all_tank_ids($redis_db);
        ( $keyed_count, @ordered ) = sort_results( $sortkey, 0, @corpus );
    }

    # The gen prefix already guarantees freshness; the TTL is just garbage
    # collection for orders whose generation has been superseded.
    eval { $redis->set( $cachekey, nfreeze( [ $keyed_count, @ordered ] ), 'EX', 3600 ); };

    return ( $keyed_count, @ordered );
}

sub sort_results ( $sortkey, $sortorder, @filtered ) {

    my $start_time = time();
    my $redis      = LANraragi::Model::Config->get_redis;
    my $logger     = get_logger( "Search Sort", "lanraragi" );
    my %tmpfilter  = ();
    my @sorted     = ();

    # Should there be no IDs requiring sorting, return an empty array directly
    if ( scalar @filtered == 0 ) {
        return ( 0, @sorted );
    }

    # Employ Lua scripting to fetch data in bulk, thereby minimizing network request frequency
    if ( $sortkey eq "lastread" ) {

        # Prepare a Lua script to retrieve the lastreadtime for both tanks (via ZRANGEBYSCORE of member archives)
        # and regular archives (via HGET)
        my $script = <<'LUA';
        local result = {}
        for i = 1, #ARGV do
            local id = ARGV[i]
            local value
            if string.sub(id, 1, 4) == "TANK" then
                local members = redis.call('ZRANGEBYSCORE', id, 1, '+inf')
                local max_time = 0
                for j = 1, #members do
                    local t = tonumber(redis.call('HGET', members[j], 'lastreadtime') or "0") or 0
                    if t > max_time then max_time = t end
                end
                value = tostring(max_time)
            else
                value = redis.call('HGET', id, 'lastreadtime') or "0"
            end
            result[i] = {id, value}
        end
        return cjson.encode(result)
LUA

        my $lua_ok = eval {
            my $chunk_size = 512;
            for ( my $i = 0; $i < @filtered; $i += $chunk_size ) {
                my $end   = $i + $chunk_size - 1;
                $end      = $#filtered if $end > $#filtered;
                my @chunk = @filtered[ $i .. $end ];
                my $data  = decode_json( evalsha_cached( $redis, "lastread_sort", $script, @chunk ) );
                foreach my $item (@$data) {
                    $tmpfilter{ $item->[0] } = $item->[1];
                }
            }
            1;
        };
        if ( !$lua_ok ) {
            $logger->debug("Lua unavailable or failed for lastread sort, falling back to per-ID queries. ($@)");
            %tmpfilter = ();
            _fallback_lastread( $redis, \%tmpfilter, @filtered );
        }

        # Sorting remains done in Perl -- Invert sort order for lastreadtime, biggest timestamps come first
        @sorted = map { $_->[0] }                    # Map back to only having the ID
          sort { $b->[1] <=> $a->[1] }               # Sort by the timestamp
          grep { defined $_->[1] && $_->[1] > 0 }    # Remove nil timestamps
          map  { [ $_, $tmpfilter{$_} ] }            # Map to an array containing the ID and the timestamp
          @filtered;                                 # List of IDs

        if ($sortorder) {
            @sorted = reverse @sorted;
        }

        my $total_time = time() - $start_time;
        $logger->debug("[PERF] sort_results completed in ${total_time}s");

        # lastread: all returned archives are keyed (nil timestamps excluded)
        return ( -1, @sorted );

    } else {

        # Prepare a Lua script to retrieve all tags for both tanks (tags stored in ZSET at score -2)
        # and regular archives (tags stored in HGET)
        my $script = <<'LUA';
        local result = {}
        for i = 1, #ARGV do
            local id = ARGV[i]
            local tags
            if string.sub(id, 1, 4) == "TANK" then
                local raw = redis.call('ZRANGEBYSCORE', id, -2, -2)
                if #raw > 0 and string.sub(raw[1], 1, 5) == "tags_" then
                    tags = string.sub(raw[1], 6)
                else
                    tags = ""
                end
            else
                tags = redis.call('HGET', id, 'tags') or ""
            end
            result[i] = {id, tags}
        end
        return cjson.encode(result)
LUA

        # Treat user-controlled sort namespaces as literals (ReDoS / unintended match).
        my $re     = qr/\Q$sortkey\E/;
        my $lua_ok = eval {
            my $chunk_size = 512;
            for ( my $i = 0; $i < @filtered; $i += $chunk_size ) {
                my $end   = $i + $chunk_size - 1;
                $end      = $#filtered if $end > $#filtered;
                my @chunk = @filtered[ $i .. $end ];
                my $data  = decode_json( evalsha_cached( $redis, "tag_sort", $script, @chunk ) );
                foreach my $item (@$data) {
                    my $id   = $item->[0];
                    my $tags = $item->[1];

                    # Find and use the first tag that matches the sortkey/namespace.
                    # (If no tag, defaults to "zzzz")
                    $tmpfilter{$id} = ( $tags =~ m/.*${re}:(.*?)(\,.*|$)/ ) ? $1 : "zzzz";
                }
            }
            1;
        };
        if ( !$lua_ok ) {
            $logger->debug("Lua unavailable or failed for tag sort, falling back to per-ID queries. ($@)");
            %tmpfilter = ();
            _fallback_tags( $redis, \%tmpfilter, $re, @filtered );
        }

        # If this is a date_added/timestamp sort, we need to have the same behavior here
        # as in Tankoubon::get_tank_unified_tags, where timestamps are inferred by the containing archives.
        if ( $sortkey eq "date_added" || $sortkey eq "timestamp" ) {
            _impute_tank_date_tags( \%tmpfilter, $sortkey, @filtered );
        }

        # Partition: IDs that have the sort namespace vs those that don't
        my @keyed_ids   = grep { $tmpfilter{$_} ne "zzzz" } @filtered;
        my @unkeyed_ids = sort grep { $tmpfilter{$_} eq "zzzz" } @filtered;

        # Read comments from the bottom up for a better understanding of this sort algorithm.
        @sorted = map { $_->[0] }                  # Map back to only having the ID
          sort { ncmp( $a->[1], $b->[1] ) || $a->[0] cmp $b->[0] }        # Sort by the tag
          map  { [ $_, lc( $tmpfilter{$_} ) ] }    # Map to an array containing the ID and the lowercased tag
          @keyed_ids;                              # List of keyed archive IDs

        if ($sortorder) {
            @sorted = reverse @sorted;
        }

        # IDs missing the sort namespace always go to the back
        push @sorted, @unkeyed_ids;

        my $total_time = time() - $start_time;
        $logger->debug("[PERF] sort_results completed in ${total_time}s");
        return ( scalar @keyed_ids, @sorted );
    }
}

# For tanks currently unkeyed in search results (filter is at "zzzz"),
# get the unified tags from the model and check if any of them match the sortkey namespace.
# This is mostly meant for date_added/timestamp, which are inferred from the member archives if not present on the tank itself.
sub _impute_tank_date_tags ( $tmpfilter, $sortkey, @filtered ) {
    foreach my $id (@filtered) {
        next unless $id =~ /^TANK/;
        next unless ( $tmpfilter->{$id} // "zzzz" ) eq "zzzz";

        my $unified = get_tank_unified_tags($id);
        foreach my $tag ( @{ $unified->{imputed_tags} } ) {
            if ( $tag =~ /^\Q$sortkey\E:(\d+)$/i ) {
                $tmpfilter->{$id} = $1;
                last;
            }
        }
    }
}

# B.4 helper: return all INDEX_* key names that match the user's tag token.
#
# Namespaced tag (ns:val) → ZRANGEBYLEX on the maintained LRR_TAG_INDEX_NAMES
# set. True O(log N + M) prefix match; this is where B.4's win lives.
# Explicit wildcard tokens still need the fuzzy scan path.
#
# Bare tag (*val*) → falls back to KEYS 'INDEX_*$tag*'. The maintained-set
# alternatives (ZRANGE+Perl-grep, ZSCAN MATCH) were measured 2-5× slower than
# KEYS on this library size. The keyspace being scanned here is only the
# search DB (DB 3), which holds the INDEX_* sets plus a handful of small
# keys — a few tens of ms at 10k-archive scale.
sub _index_keys_matching ( $redis, $tag ) {
    if ( $tag =~ /:/ && $tag !~ /[*?]/ ) {
        my $prefix = "INDEX_$tag";
        return $redis->zrangebylex( "LRR_TAG_INDEX_NAMES", "[$prefix", "[$prefix\x{ff}" );
    }
    return $redis->keys("INDEX_*$tag*");
}

# Fallback for lastread sorting when Lua is unavailable.
# Fetches lastreadtime manually for each ID, computing max across member archives for tanks.
sub _fallback_lastread ( $redis, $tmpfilter, @filtered ) {
    my @tank_ids    = grep { /^TANK/ } @filtered;
    my @archive_ids = grep { !/^TANK/ } @filtered;

    foreach my $tank_id (@tank_ids) {
        my @arc_ids  = $redis->zrangebyscore( $tank_id, 1, "+inf" );
        my $max_time = 0;
        foreach my $arc_id (@arc_ids) {
            my $t = $redis->hget( $arc_id, "lastreadtime" ) // 0;
            $max_time = $t if $t > $max_time;
        }
        $tmpfilter->{$tank_id} = $max_time;
    }

    %$tmpfilter = ( %$tmpfilter, map { $_ => $redis->hget( $_, "lastreadtime" ) } @archive_ids );
}

# Fallback for tag-based sorting when Lua is unavailable.
# Fetches tags via ZRANGEBYSCORE for tanks and HGET for archives, then extracts the sort key value.
sub _fallback_tags ( $redis, $tmpfilter, $re, @filtered ) {
    my @tank_ids    = grep { /^TANK/ } @filtered;
    my @archive_ids = grep { !/^TANK/ } @filtered;

    foreach my $tank_id (@tank_ids) {
        my @raw      = $redis->zrangebyscore( $tank_id, -2, -2 );
        my $tags_str = "";
        if ( @raw && $raw[0] =~ /^tags_(.*)/ ) {
            $tags_str = redis_decode($1) // "";
        }
        $tmpfilter->{$tank_id} = ( $tags_str =~ m/.*${re}:(.*?)(\,.*|$)/ ) ? $1 : "zzzz";
    }

    %$tmpfilter = (
        %$tmpfilter,
        map { $_ => ( $redis->hget( $_, "tags" ) =~ m/.*${re}:(.*?)(\,.*|$)/ ) ? $1 : "zzzz" } @archive_ids
    );
}

1;

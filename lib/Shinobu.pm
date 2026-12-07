package Shinobu;

# LANraragi File Watcher.
#  Uses inotify watches to keep track of filesystem happenings.
#  My main tasks are:
#
#    Tracking all files in the content folder and making sure they're sync'ed with the database
#

use strict;
use warnings;
use utf8;
use feature qw(say signatures);
no warnings 'experimental::signatures';

use local::lib;

use FindBin;
use MCE::Loop;
use Storable   qw(lock_store);
use Mojo::JSON qw(to_json);
use Digest::SHA qw(sha256_hex);
use Config;

#As this is a new process, reloading the LRR libs into INC is needed.
BEGIN { unshift @INC, "$FindBin::Bin/../lib"; }

use Mojolicious;    # Needed by Model::Config to read the Redis address/port.
use File::ChangeNotify;
use File::Basename;
use Encode;

use LANraragi::Utils::Archive    qw(extract_thumbnail);
use LANraragi::Utils::Database   qw(invalidate_cache compute_id resolve_archive_id change_archive_id get_arcsize add_timestamp_tag add_archive_to_redis add_arcsize add_pagecount);
use LANraragi::Utils::Logging    qw(get_logger);
use LANraragi::Utils::Generic    qw(is_archive exec_with_lock_pure get_minion_mce_worker_count);
use LANraragi::Utils::Redis      qw(redis_encode);
use LANraragi::Utils::RedisScript qw(release_owned_lease);
use LANraragi::Utils::Path       qw(create_path open_path find_path get_archive_path);
use LANraragi::Utils::PageCache  qw(clear_by_id);
use LANraragi::Utils::PageSide   qw(clear_first_spread_start_detection enqueue_first_spread_start_detection);

use LANraragi::Model::Config;
use LANraragi::Model::Plugins;
use LANraragi::Model::Metrics;
use LANraragi::Model::Dedup::CoverIndex;
use LANraragi::Utils::Plugins;    # Needed here since Shinobu doesn't inherit from the main LRR package
use LANraragi::Model::Search;     # idem

use constant IS_UNIX => ( $Config{osname} ne 'MSWin32' );

# Logger and Database objects
my $logger = get_logger( "Shinobu", "shinobu" );

sub _watcher_args ($userdir) {
    return (
        directories     => [$userdir],
        filter          => qr/\.(?:zip|rar|7z|tar|tar\.gz|lzma|xz|cbz|cbr|cb7|cbt|cbw|pdf|epub|tar\.zst|zst)$/i,
        follow_symlinks => 1,
        exclude         => [ 'thumb', '.' ],
    );
}

sub _invalidate_and_enqueue_cover_dedup_signals ($redis_arc, $id) {
    my $redis_cfg = LANraragi::Model::Config->get_redis_config;
    LANraragi::Model::Dedup::CoverIndex::invalidate_cover_dedup_signals($redis_arc, $redis_cfg, $id);
    $redis_cfg->quit;

    # cover_fp is not used for pair scoring yet — do not auto-enqueue fingerprint
    # dual-write on replacement. coverhash alone rebuilds the active cover deck.
    _enqueue_dedup_signals_for_archive( $id, mode => "replacement" );
}

# Enqueue Minion dedup work for an archive according to get_dedup_auto_signals():
#   cover_only (default) — compute_coverhash only
#   all                  — pagehashes + coverhash + fingerprint + relation signals
#   none                 — no auto dedup jobs
# Replacement mode never auto-enqueues fingerprint (M2: dual-write paused).
sub _enqueue_dedup_signals_for_archive ( $id, %opts ) {
    my $mode   = $opts{mode} // "new";
    my $policy = LANraragi::Model::Config->get_dedup_auto_signals;
    return if $policy eq "none";

    my $minion = LANraragi::Model::Config->get_minion;
    if ( $policy eq "all" ) {
        $minion->enqueue( compute_pagehashes => [ $id ] => { priority => 0 } );
        $minion->enqueue( compute_coverhash  => [ $id ] => { priority => 0 } );
        # Fingerprint scoring is not production-active; skip dual-write cost.
        $minion->enqueue( compute_dedup_signals => [ $id ] => { priority => 0 } )
          if $mode eq "new";
        return;
    }

    # cover_only (default product path for /duplicates_custom)
    $minion->enqueue( compute_coverhash => [ $id ] => { priority => 0 } );
}

#Subroutine for new and deleted files that takes inotify events
my $inotifysub = sub {
    my $e    = shift;
    my $name = create_path( $e->path );
    my $type = $e->type;

    $logger->debug("Received inotify event $type on $name");

    if ( $type eq "create" || $type eq "modify" ) {
        new_file_callback($name);
    }

    if ( $type eq "delete" ) {
        deleted_file_callback($name);
    }

};

sub initialize_from_new_process {

    if ( !IS_UNIX ) {
        # Enable autoflush
        $| = 1;
    }

    my $userdir = LANraragi::Model::Config->get_userdir;
    my $metrics_enabled = LANraragi::Model::Config->enable_metrics;

    if ($metrics_enabled) {
        LANraragi::Model::Metrics::unregister_shinobu();
    }

    $logger->info("Shinobu File Watcher started.");
    $logger->info("Content folder is $userdir.");

    update_filemap();
    $logger->info("Initial scan complete! Adding watcher to content folder to monitor for further file edits.");

    # Add watcher to content directory
    my $contentwatcher = File::ChangeNotify->instantiate_watcher( _watcher_args($userdir) );

    my $class = ref($contentwatcher);
    $logger->debug("Watcher class is $class");

    # Track the content directory inode to detect ZFS dataset changes
    # (inotify watches are inode-based and become stale if the inode changes)
    my $watched_ino = (stat $userdir)[1];
    $logger->debug("Content directory inode: $watched_ino");

    # manual event loop
    $logger->info("All done! Now dutifully watching your files. ");

    my $running = 1;
    my $metrics_counter = 0;
    my $inode_check_counter = 0;

    while ($running) {
        local $SIG{INT} = sub { $running = 0 };

        # Check events on files
        for my $event ( $contentwatcher->new_events ) {
            $inotifysub->($event);
        }

        # Every 60 seconds, verify the content directory inode hasn't changed
        # (ZFS receive/rollback/rename can change inodes, silently breaking inotify)
        if ( ++$inode_check_counter >= 60 ) {
            $inode_check_counter = 0;
            my $current_ino = (stat $userdir)[1];
            if ( defined $current_ino && $current_ino != $watched_ino ) {
                $logger->warn("Content directory inode changed ($watched_ino -> $current_ino), re-creating watcher.");
                $contentwatcher = File::ChangeNotify->instantiate_watcher( _watcher_args($userdir) );
                $watched_ino = $current_ino;
                $logger->info("Watcher re-created. Running filemap update to catch any missed files.");
                update_filemap();
            }
        }

        # Collect metrics every 30 seconds (30 * 1 second intervals)
        if ( $metrics_enabled && ++$metrics_counter >= 30 ) {
            LANraragi::Model::Metrics::collect_process_metrics( "shinobu" );
            $metrics_counter = 0;
        }

        sleep 1;
    }

    if ( !IS_UNIX ) {
        # Cleanly shutdown filewatcher
        $contentwatcher->dispose;
    }
}

# Update the filemap. This acts as a masterlist of what's in the content directory.
# This computes IDs for all new archives and henceforth can get rather expensive!
sub update_filemap {

    $logger->info("Scanning content folder for changes...");
    my $redis = LANraragi::Model::Config->get_redis_config;

    # Clear hash
    my $dirname = LANraragi::Model::Config->get_userdir;
    my @files;

    # Get all files in content directory and subdirectories.
    find_path(
        sub {
            $_ = create_path($_);
            return if -d $_;    #Directories are excluded on the spot
            return unless is_archive($_);
            push @files, $_;    #Push files to array
        },
        $dirname
    );

    # Cross-check with filemap to get recorded files that aren't on the FS, and new files that aren't recorded.
    my %filemap = $redis->exists("LRR_FILEMAP") ? $redis->hgetall("LRR_FILEMAP") : ();

    my %fshash = map { $_ => 1 } @files;

    my @newfiles     = grep { !exists $filemap{$_} } @files;
    my @deletedfiles = grep { !$fshash{$_} } keys %filemap;

    $logger->info( "Found " . scalar @newfiles . " new files." );
    $logger->info( scalar @deletedfiles . " files were found on the filemap but not on the filesystem." );

    # Delete old files from filemap
    foreach my $deletedfile (@deletedfiles) {
        $logger->debug("Removing $deletedfile from filemap.");
        $redis->hdel( "LRR_FILEMAP", $deletedfile ) || $logger->warn("Couldn't delete previous filemap data.");
        $redis->hdel( "LRR_FILEMAP_PENDING", $deletedfile );
    }

    # Verify arcsize for existing files — detect files replaced on disk with same first 512KB
    my @existingfiles = grep { exists $filemap{$_} } @files;

    if (@existingfiles) {
        my $redis_arc = LANraragi::Model::Config->get_redis;

        # Batch-fetch arcsize and canonical file path in one pipeline round-trip
        # instead of issuing N serial get_archive_path() calls on startup.
        # Pipelined hmget callback is (reply, error) — use $_[0] for the arrayref.
        my @ids = map { $filemap{$_} } @existingfiles;
        my @cached_meta;
        for my $id (@ids) {
            $redis_arc->hmget( $id, "arcsize", "file", sub { push @cached_meta, $_[0] } );
        }
        $redis_arc->wait_all_responses;

        for my $i ( 0 .. $#existingfiles ) {
            my $file            = $existingfiles[$i];
            my $id              = $ids[$i];
            my $meta            = $cached_meta[$i] || [];
            my $current_arcsize = $meta->[0] // 0;
            my $actual_size     = -s $file;
            my $canonical       = defined $meta->[1] ? create_path( $meta->[1] ) : undef;
            # Alias sizes cannot describe the selected file. Re-ingest missing
            # hashes and aliases so full-content collisions get separate IDs.
            if ( !defined $canonical || "$canonical" ne "$file" ) {
                push @newfiles, $file;
                next;
            }

            if ( $actual_size && $current_arcsize != $actual_size ) {
                $logger->info("arcsize mismatch for $id (cached: " . ($current_arcsize || "none") . ", actual: $actual_size), updating!");
                $redis_arc->hdel( $id, "pagefiles" );
                clear_by_id($id);
                clear_first_spread_start_detection( $redis_arc, $id );
                add_arcsize( $redis_arc, $id );
                $logger->debug("Recalculating pagecount for $id");
                add_pagecount( $redis_arc, $id );

                # Invalidate cover dedup signals; re-enqueue after Shinobu recalc.
                eval {
                    _invalidate_and_enqueue_cover_dedup_signals($redis_arc, $id);
                };
                $logger->warn("Failed to invalidate/re-enqueue cover dedup signals for $id: $@") if $@;

                eval { enqueue_first_spread_start_detection($id); };
                $logger->warn("Failed to enqueue first-spread-start detection for $id: $@") if $@;
            }
        }

        $redis_arc->quit;
    }

    $redis->quit();

    eval {
        if ( IS_UNIX ) {
            # Now that we have all new files, process them...with multithreading!
        MCE::Loop->init( { max_workers => get_minion_mce_worker_count() } );
            mce_loop {
                add_new_files(@{ $_ });
            } \@newfiles;
            MCE::Loop->finish;
        } else {
            # libarchive does not support threading on Windows
            add_new_files(@newfiles);
        }
    };

    if ($@) {
        $logger->error("Error while scanning content folder: $@");
    }
}

sub add_to_filemap ( $redis_cfg, $file ) {

    my $redis_arc = LANraragi::Model::Config->get_redis;
    if ( is_archive($file) ) {

        $logger->debug("Adding $file to Shinobu filemap.");

        # Stabilize newly observed paths before committing their filemap entry.
        # A retry after a partial ingest must still take the new-file path.
        if ( !$redis_cfg->hexists( "LRR_FILEMAP", $file ) && !wait_for_stable_size($file) ) {
            die "Archive disappeared or did not stabilize before ingest: $file\n";
        }

        #Freshly created files might not be complete yet.
        #We have to wait before doing any form of calculation.
        while (1) {
            last unless -e $file;    # Sanity check to avoid sticking in this loop if the file disappears
            last if open_path( my $handle, '<', $file );
            $logger->debug("Waiting for file to be openable");
            sleep(1);
        }

        # Wait for file to be more than 512 KBs or bailout after 5s and assume that file is smaller
        my $cnt = 0;
        while (1) {
            last if ( ( ( -s $file ) >= 512000 ) || $cnt >= 5 );
            $logger->debug("Waiting for file to be fully written");
            sleep(1);
            $cnt++;
        }

        #Compute the ID of the archive and add it to the hash
        my $id = "";
        eval { $id = compute_id($file); };
        my $compute_error = $@;

        if ($compute_error && -e $file) {
            $logger->error("Couldn't open $file for ID computation: $compute_error");
            die $compute_error;
        } elsif ($compute_error) {
            $logger->warn("File $file no longer exists; giving up on adding it to the filemap.");
            die $compute_error;
        }

        my $prefix_id = $id;
        $id = resolve_archive_id($file, $prefix_id, $redis_arc, $redis_cfg->hget("LRR_FILEMAP", $file), 1);
        # Serialize the shared prefix as well as the resolved content ID.
        my ($acquired, $is_new) = exec_with_lock_pure(
            [ sort map { "archive-write:$_" } ($prefix_id eq $id ? ($id) : ($prefix_id, $id)) ],
            sub {
                die "Archive identity changed during ingest; retry.\n"
                    unless resolve_archive_id($file, $prefix_id, $redis_arc, $redis_cfg->hget("LRR_FILEMAP", $file), 1) eq $id;
                my $new = update_filemap_entry( $logger, $id, $file, $redis_cfg, $redis_arc );
                if ( $new && !$redis_arc->exists($id) ) {
                    my $search = LANraragi::Model::Config->get_redis_search;
                    add_archive_to_redis($id, $file, $redis_arc, $search);
                    $search->quit;
                }
                $redis_cfg->sadd('LRR_SPLIT_PREFIXES', $prefix_id) if $id ne $prefix_id;
                return $new;
            },
            undef, 60
        );

        if ( !$acquired ) {
            $logger->warn("Write lock already acquired for archive $file with ID $id, skipping.");
        }

        # New file handling runs outside the lock so auto-plugin can acquire its own lock.
        if ( $acquired && $is_new ) {
            add_new_file( $id, $file );
            $redis_cfg->hdel( "LRR_FILEMAP_PENDING", $file );
            invalidate_cache();
        }

    } else {
        $logger->debug("$file not recognized as archive, skipping.");
    }
    $redis_arc->quit;
}

sub update_filemap_entry ( $logger, $id, $file, $redis_cfg, $redis_arc ) {

    $logger->debug("Computed ID is $id.");
    unless ( -e $file ) {
        # A race condition check, if the file was deleted after ID computation but before a lock was acquired.
        $logger->warn("File does not exist; giving up on adding it to the filemap: $file");
        return;
    }

    # If the id already exists on the server, throw a warning about duplicates
    if ( $redis_cfg->hexists( "LRR_FILEMAP", $file ) ) {

        my $filemap_id = $redis_cfg->hget( "LRR_FILEMAP", $file );
        my $pending_id = $redis_cfg->hget( "LRR_FILEMAP_PENDING", $file );

        # A filemap entry is reserved before the expensive archive ingest.
        # Keep every pending retry on the new-file path until add_new_file completes,
        # even if the archive contents changed after a partial ingest failure.
        if ( defined $pending_id ) {
            if ( $filemap_id ne $id || $pending_id ne $id ) {
                my $partial_id = $redis_arc->exists($filemap_id) ? $filemap_id
                  : $pending_id ne $filemap_id && $redis_arc->exists($pending_id) ? $pending_id
                  : undef;

                my $partial_path = defined $partial_id ? get_archive_path($redis_arc, $partial_id) : undef;
                if ( defined $partial_id && $partial_id ne $id
                    && defined $partial_path && "$partial_path" eq "$file" ) {
                    change_archive_id( $partial_id, $id );
                    eval { enqueue_first_spread_start_detection($id); };
                    $logger->warn("Failed to enqueue first-spread-start detection for $id: $@") if $@;
                }

                $redis_cfg->hset( "LRR_FILEMAP",         $file, $id );
                $redis_cfg->hset( "LRR_FILEMAP_PENDING", $file, $id );
            }
            return 1;
        }

        $logger->debug("$file was logged but is already in the filemap!");

        if ( $filemap_id ne $id ) {
            my $previous_path = $redis_arc->exists($filemap_id) ? get_archive_path($redis_arc, $filemap_id) : undef;
            if ( !defined $previous_path || "$previous_path" ne "$file" ) {
                # This is a hidden variant, not a modification of the selected
                # archive. Never rename its metadata or reading state.
                $redis_cfg->hset("LRR_FILEMAP", $file, $id);
                my $selected = $redis_arc->exists($id) ? get_archive_path($redis_arc, $id) : undef;
                if ( defined $selected && -f $selected ) {
                    $redis_cfg->hdel("LRR_FILEMAP_PENDING", $file);
                    return 0;
                }
                $redis_cfg->hset("LRR_FILEMAP_PENDING", $file, $id);
                return 1;
            }
            $logger->debug("$file has a different ID than the one in the filemap! ($filemap_id)");
            $logger->info("$file has been modified, updating its ID from $filemap_id to $id.");

            # Note: The logic here is technically different than the one in Upload.pm.
            # Upload.pm checks replace_duplicates and wipes the previous ID/metadata.
            # Shinobu just updates the ID in the database and leaves the old metadata in place.
            # There's no way to assess user intent just from a filewatcher though, so we act non-destructively.
            change_archive_id( $filemap_id, $id );
            eval { enqueue_first_spread_start_detection($id); };
            $logger->warn("Failed to enqueue first-spread-start detection for $id: $@") if $@;

            # Don't forget to update the filemap, later operations will behave incorrectly otherwise
            $redis_cfg->hset( "LRR_FILEMAP", $file, $id );
            $redis_cfg->hdel( "LRR_FILEMAP_PENDING", $file );
        } else {
            $logger->debug(
                "$file has the same ID as the one in the filemap. Duplicate inotify events? Cleaning cache just to make sure");
            invalidate_cache();
        }

        # Even for files already in the filemap, verify arcsize is still accurate
        if ( $redis_arc->exists($id) ) {
            my $current_arcsize = get_arcsize( $redis_arc, $id );
            my $actual_size     = -s $file;

            if ( !$current_arcsize || $current_arcsize != $actual_size ) {
                $logger->info("arcsize mismatch for $id (cached: " . ($current_arcsize // "none") . ", actual: $actual_size), updating!");
                $redis_arc->hdel( $id, "pagefiles" );
                clear_by_id($id);
                clear_first_spread_start_detection( $redis_arc, $id );
                add_arcsize( $redis_arc, $id );
                $logger->debug("Recalculating pagecount for $id");
                add_pagecount( $redis_arc, $id );

                eval {
                    _invalidate_and_enqueue_cover_dedup_signals($redis_arc, $id);
                };
                $logger->warn("Failed to invalidate/re-enqueue cover dedup signals for $id: $@") if $@;

                eval { enqueue_first_spread_start_detection($id); };
                $logger->warn("Failed to enqueue first-spread-start detection for $id: $@") if $@;
            } elsif ( !$redis_arc->hget( $id, "pagecount" ) ) {
                $logger->debug("Pagecount not calculated for $id, doing it now!");
                add_pagecount( $redis_arc, $id );
            }
        }

        return;

    } else {
        $redis_cfg->hset( "LRR_FILEMAP_PENDING", $file, $id );
        $redis_cfg->hset( "LRR_FILEMAP", $file, $id );    # raw FS path so no encoding/decoding whatsoever
    }

    # Filename sanity check
    if ( $redis_arc->exists($id) ) {

        my $filecheck = get_archive_path( $redis_arc, $id );

        #Update the real file path and title if they differ from the saved one
        #This is meant to always track the current filename for the OS.
        unless ( $file eq $filecheck ) {
            if ( defined $filecheck && -f $filecheck ) {
                # Byte-identical copies share an entry without stealing its
                # selected file or leaving an unfinished ingestion marker.
                $redis_cfg->hdel("LRR_FILEMAP_PENDING", $file);
                return 0;
            }
            $logger->debug("File name discrepancy detected between DB and filesystem!");
            $logger->debug("Filesystem: $file");
            $logger->debug("Database: $filecheck");
            my ( $name, $path, $suffix ) = fileparse( $file, qr/\.[^.]*/ );
            $redis_arc->hset( $id, "file", $file );
            $redis_arc->hset( $id, "name", redis_encode($name) );
            $redis_arc->wait_all_responses;

            # The on-disk path for $id changed; clear the per-worker id->path
            # memo so the next page extraction resolves the new filename.
            # Deferred fully-qualified call avoids a compile-time circular use.
            LANraragi::Model::Archive::invalidate_archive_path_cache($id);

            invalidate_cache();
        }

        my $current_arcsize = get_arcsize( $redis_arc, $id );
        my $actual_size     = -s $file;

        if ( !$current_arcsize || $current_arcsize != $actual_size ) {
            $logger->debug("arcsize mismatch or unset for $id, updating!");
            $redis_arc->hdel( $id, "pagefiles" );
            clear_by_id($id);
            clear_first_spread_start_detection( $redis_arc, $id );
            add_arcsize( $redis_arc, $id );

            # File changed on disk, recalculate pagecount too
            $logger->debug("Recalculating pagecount for $id");
            add_pagecount( $redis_arc, $id );

            eval {
                _invalidate_and_enqueue_cover_dedup_signals($redis_arc, $id);
            };
            $logger->warn("Failed to invalidate/re-enqueue cover dedup signals for $id: $@") if $@;

            eval { enqueue_first_spread_start_detection($id); };
            $logger->warn("Failed to enqueue first-spread-start detection for $id: $@") if $@;
        } elsif ( !$redis_arc->hget( $id, "pagecount" ) ) {
            $logger->debug("Pagecount not calculated for $id, doing it now!");
            add_pagecount( $redis_arc, $id );
        }

    } else {

        # Signal that this is a new file; caller will handle add_new_file outside the lock.
        return 1;
    }

    return 0;
}

# Only handle new files. As per the ChangeNotify doc, it
# "handles the addition of new subdirectories by adding them to the watch list"
sub new_file_callback ($name) {

    $logger->debug("New file detected: $name");
    return if -d $name || !is_archive($name);

    # A create/modify burst must not block File::ChangeNotify while an archive
    # is still being copied. Coalesce events with a short Redis lease and move
    # stability checks, hashing, thumbnails and plugins into Minion.
    my $lock_key = "LRR_INGEST_PENDING:" . sha256_hex( Encode::encode_utf8($name) );
    my $lease_token = sha256_hex(join ':', time(), $$, rand(), $name);
    my $redis = LANraragi::Model::Config->get_redis_config;
    my $acquired = eval { $redis->set( $lock_key, $lease_token, "NX", "EX", 900 ) };
    $redis->quit();
    return if !$acquired;

    my $job_id = eval {
        LANraragi::Model::Config->get_minion->enqueue(
            ingest_archive_file => [ $name, $lock_key, $lease_token,
                unpack('H*', utf8::is_utf8($name) ? Encode::encode_utf8($name) : $name) ]
                => { priority => 5, attempts => 3 }
        );
    };
    if ( !$job_id ) {
        my $error = $@ || "Minion did not return a job id";
        my $cleanup = LANraragi::Model::Config->get_redis_config;
        release_owned_lease($cleanup, $lock_key, $lease_token);
        $cleanup->quit();
        $logger->error("Error queueing new file $name: $error");
    }
}

# Deleted files are simply dropped from the filemap.
# Deleted subdirectories trigger deleted events for every file deleted.
sub deleted_file_callback ($name) {

    # A queued deletion event can arrive after an upload atomically replaced
    # the path. Never remove the replacement's newly committed file mapping.
    return if -e $name;

    $logger->info("$name was deleted from the content folder!");
    unless ( -d $name ) {

        my $redis = LANraragi::Model::Config->get_redis_config;

        # Prune file from filemap
        $redis->hdel( "LRR_FILEMAP", $name );
        $redis->hdel( "LRR_FILEMAP_PENDING", $name );

        eval { invalidate_cache(); };

        $redis->quit();
    }
}

sub add_new_files (@files) {
    my $redis = LANraragi::Model::Config->get_redis_config;

    foreach my $file (@files) {
        $logger->debug("Processing $file");

        # Individual files are also eval'd so we can keep scanning
        eval { add_to_filemap( $redis, $file ); };

        if ($@) {
            $logger->error("Error scanning $file: $@");
        }
    }

    $redis->quit();
}


# Block until the file's size has been unchanged for 2 consecutive 1-second polls,
# indicating the writer has closed it. For zips built in-place the central directory
# is written in the final flush, so size-stability is a reliable "archive is readable"
# signal. Bails after a 5-minute ceiling or if the file disappears mid-wait.
sub wait_for_stable_size ( $file, $max_polls = 300, $poll_seconds = 1 ) {
    my $prev   = -1;
    my $stable = 0;
    for ( 1 .. $max_polls ) {
        return 0 unless -e $file;
        my $size = -s $file // 0;
        if ( $size == $prev ) {
            return 1 if ++$stable >= 2;
        } else {
            $stable = 0;
        }
        $prev = $size;
        sleep $poll_seconds if $poll_seconds;
    }
    $logger->warn("Timed out waiting for file size to stabilize: $file");
    return 0;
}

sub add_new_file ( $id, $file ) {

    my $redis        = LANraragi::Model::Config->get_redis;
    my $redis_search = LANraragi::Model::Config->get_redis_search;
    $logger->info("Adding new file $file with ID $id");

    my $error;
    eval {
        add_archive_to_redis( $id, $file, $redis, $redis_search ) unless $redis->exists($id);
        add_timestamp_tag( $redis, $id );
        add_pagecount( $redis, $id );

        # Generate thumbnail
        my $thumbdir = LANraragi::Model::Config->get_thumbdir;
        extract_thumbnail( $thumbdir, $id, 1, 1, 1 );

        # Enqueue dedup signals per get_dedup_auto_signals (default cover_only).
        # Lowest priority so it never delays user-visible work.
        eval { _enqueue_dedup_signals_for_archive( $id, mode => "new" ); };
        if ($@) {
            $logger->warn("Failed to enqueue dedup hashes for $id: $@");
        }

        eval { enqueue_first_spread_start_detection($id); };
        if ($@) {
            $logger->warn("Failed to enqueue first-spread-start detection for $id: $@");
        }

        # AutoTagging using enabled plugins goes here!
        LANraragi::Model::Plugins::exec_enabled_plugins_on_file($id);
    };

    if ($@) {
        $error = $@;
        $logger->error("Error while adding file: $error");
    }
    $redis->quit;
    $redis_search->quit;
    die $error if $error;
}

__PACKAGE__->initialize_from_new_process unless caller;

1;

package LANraragi::Utils::Minion;

use strict;
use warnings;

use Encode;
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Mojo::JSON qw(encode_json decode_json);
use Mojo::UserAgent;
use MCE::Loop;
use MCE::Shared;
use Config;

use LANraragi::Utils::Generic    qw(exec_with_lock_pure);
use LANraragi::Utils::Logging    qw(get_logger);
use LANraragi::Utils::Redis      qw(redis_decode);
use LANraragi::Utils::RedisScript qw(evalsha_cached release_owned_lease);
use LANraragi::Utils::Archive    qw(extract_thumbnail copy_thumbnail);
use LANraragi::Utils::Database   ();
use LANraragi::Utils::Plugins    qw(get_downloader_for_url get_plugin get_plugin_parameters use_plugin);
use LANraragi::Utils::String     qw(trim_url);
use LANraragi::Utils::TempFolder qw(get_temp);
use LANraragi::Utils::Generic    qw(get_minion_mce_worker_count);

use LANraragi::Model::Upload;
use LANraragi::Model::Config;
use LANraragi::Model::Stats;
use LANraragi::Model::Backup;
use LANraragi::Utils::Minion::Dedup;
use LANraragi::Utils::Minion::PageSide;
use LANraragi::Utils::Minion::Tachiyomi;

use constant IS_UNIX => ( $Config{osname} ne 'MSWin32' );
use constant INSTALL_LOCK_TTL => 300;

sub _clear_thumbnail_job_lock {
    my ( $lock_key, $job_id ) = @_;
    return unless $lock_key && defined $job_id;

    my $redis = LANraragi::Model::Config->get_redis_config;
    _release_owned_lease($redis, $lock_key, $job_id);
    $redis->quit;
}

sub _release_owned_lease {
    my ($redis, $key, $token) = @_;
    return release_owned_lease($redis, $key, $token);
}

# Add Tasks to the Minion instance.
sub add_tasks {
    my $minion = shift;

    $minion->add_task(
        ingest_archive_file => sub {
            my ( $job, $file, $lock_key, $lease_token, $path_hex ) = @_;
            my $logger = get_logger( "Minion", "minion" );
            my $redis_cfg = LANraragi::Model::Config->get_redis_config;
            my $error;

            eval {
                # JSON serializes strings, not raw Unix filename bytes. New
                # jobs carry an exact byte payload; old queued jobs still work.
                if ( defined $path_hex ) {
                    die "Invalid archive path payload\n" unless $path_hex =~ /\A(?:[a-f0-9]{2})+\z/;
                    $file = pack('H*', $path_hex);
                }
                require Shinobu;
                die "Archive disappeared before ingest: $file\n" unless -e $file;
                Shinobu::add_to_filemap( $redis_cfg, $file );
                1;
            } or $error = $@ || "Unknown ingest failure";

            if ($error) {
                $logger->error("Failed to ingest $file: $error");
                $job->fail( { errors => [$error], file => $file } );
                my $state = eval { $job->info->{state} } // '';
                _release_owned_lease($redis_cfg, $lock_key, $lease_token) if $state eq 'failed';
                $redis_cfg->quit;
                return;
            }
            _release_owned_lease($redis_cfg, $lock_key, $lease_token);
            $redis_cfg->quit;
            $job->finish( { file => $file } );
        }
    );

    $minion->add_task(validated_upload_postprocess => sub {
        my ($job, $id, $stamp) = @_;
        my $redis = LANraragi::Model::Config->get_redis;
        my $current = sub {
            my ($owner, $recorded) = @{$redis->hmget($id, qw(upload_postprocess_job upload_validation_stamp))};
            return ($owner // '') eq $job->id && ($recorded // '') eq $stamp
                && LANraragi::Model::UploadOperation::matches_stamp($redis, $id, $stamp);
        };
        my ($acquired, $ready) = exec_with_lock_pure(["archive-write:$id"], sub {
            return 0 unless $current->();
            eval { extract_thumbnail(LANraragi::Model::Config->get_thumbdir, $id, 1, 1, 1); 1 }
                or get_logger("Minion", "minion")->warn("Thumbnail generation failed for validated upload $id.");
            eval { LANraragi::Utils::PageSide::enqueue_first_spread_start_detection($id) if $current->(); 1 }
                or get_logger("Minion", "minion")->warn("First spread detection could not be queued for $id.");
            return 1;
        }, undef, 300);
        die "Validated upload is still locked\n" unless $acquired;
        return $job->finish({skipped => 'archive_changed'}) unless $ready;
        my ($success, $failed) = LANraragi::Model::Plugins::exec_enabled_plugins_on_file($id, $current);
        LANraragi::Utils::Database::invalidate_cache() if $success;
        $job->finish({plugins_succeeded => $success, plugins_failed => $failed});
    });

    $minion->add_task(
        thumbnail_task => sub {
            my ( $job, @args ) = @_;
            my ( $thumbdir, $id, $page, $lock_key ) = @args;

            my $logger = get_logger( "Minion", "minion" );

            # Non-cover thumbnails are rendered in low quality by default.
            my $use_hq    = $page eq 0 || LANraragi::Model::Config->get_hqthumbpages;
            my $thumbname = "";

            # Take a shortcut here - Minion jobs can keep the old basic behavior of page 0 = cover.
            eval { $thumbname = extract_thumbnail( $thumbdir, $id, $page, $page eq 0, $use_hq ); };
            if ($@) {
                my $msg = "Error building thumbnail: $@";
                $logger->error($msg);
                $job->fail( { errors => [$msg] } );
            } else {
                _clear_thumbnail_job_lock( $lock_key, $job->id );
                $job->finish($thumbname);
            }

        }
    );

    $minion->add_task(
        tank_thumbnail_task => sub {
            my ( $job, @args ) = @_;
            my ( $thumbdir, $tank_id, $lock_key ) = @args;

            my $logger = get_logger( "Minion", "minion" );

            my $redis    = LANraragi::Model::Config->get_redis;
            my @archives = $redis->zrangebyscore( $tank_id, 1, "+inf", "LIMIT", 0, 1 );
            $redis->quit;

            unless (@archives) {
                $logger->info("Tank $tank_id has no archives, skipping thumbnail generation.");
                _clear_thumbnail_job_lock( $lock_key, $job->id );
                $job->finish("No archives in tank.");
                return;
            }

            my $first_arc = $archives[0];
            my $thumbname = "";

            eval {
                my $use_jxl = LANraragi::Model::Config->get_jxlthumbpages;
                my $format = LANraragi::Model::Config->enable_avif_thumbnails ? 'avif' : $use_jxl ? 'jxl' : 'jpg';

                # Extract first page of first archive without setting it as the archive's cover
                $thumbname = extract_thumbnail( $thumbdir, $first_arc, 0, 0, 1 );

                # Copy to tank's thumbnail path
                my $tank_thumb = "$thumbdir/TA/$tank_id.$format";
                make_path("$thumbdir/TA");
                
                copy_thumbnail($thumbname, $tank_thumb);
                $thumbname = $tank_thumb;
            };

            if ($@) {
                my $msg = "Error building tank thumbnail for $tank_id: $@";
                $logger->error($msg);
                $job->fail( { errors => [$msg] } );
            } else {
                _clear_thumbnail_job_lock( $lock_key, $job->id );
                $job->finish($thumbname);
            }
        }
    );

    $minion->add_task(
        page_thumbnails => sub {

            my ( $job, @args )  = @_;
            my ( $id,  $force, $token ) = @args;

            my $logger = get_logger( "Minion", "minion" );
            $logger->debug("Generating page thumbnails for archive $id...");

            # Get the number of pages in the archive
            my $redis = LANraragi::Model::Config->get_redis;
            require LANraragi::Model::Archive;
            my $owns_job = defined $token
                ? LANraragi::Model::Archive::claim_page_thumbnail_job($redis, $id, $job->id, $token)
                : (($redis->hget($id, 'thumbjob') // '') eq $job->id
                    && !$redis->hexists($id, 'thumbjob_token') && !$redis->sismember('LRR_DELETING', $id));
            unless ($owns_job) {
                $redis->quit;
                $job->finish({errors => [], skipped => 1});
                return;
            }
            my $pages = $redis->hget( $id, "pagecount" );

            my $use_hq   = LANraragi::Model::Config->get_hqthumbpages;
            my $thumbdir = LANraragi::Model::Config->get_thumbdir;

            my $use_avif  = LANraragi::Model::Config->enable_avif_thumbnails;
            my $use_jxl   = LANraragi::Model::Config->get_jxlthumbpages;
            my $format    = $use_avif ? 'avif' : $use_jxl ? 'jxl' : 'jpg';
            my $subfolder = substr( $id, 0, 2 );

            my $errors = MCE::Shared->array;

            # Generate thumbnails for all pages -- Cover should already be handled in higher resolution
            my @keys = ();
            for ( my $i = 1; $i <= $pages; $i++ ) {
                push @keys, $i;
            }

            # Regen thumbnails for errythang if $force = 1, only missing thumbs otherwise
            my $sub = sub {
                my (@keys) = @_;

                foreach my $i (@keys) {

                    my $thumbname = "$thumbdir/$subfolder/$id/$i.$format";
                    my $status = "processed";
                    unless ( $force == 0 && -s $thumbname ) {
                        $logger->debug("Generating thumbnail for page $i... ($thumbname)");
                        eval { $thumbname = extract_thumbnail( $thumbdir, $id, $i, 0, $use_hq ); };
                        if ($@) {
                            $logger->warn("Error while generating thumbnail: $@");
                            $errors->push($@);
                            $status = "failed";
                        }
                    }

                    # Add page number to note field so it can be fetched by the API
                    $job->note( $i => $status, total_pages => $pages, id => $id );

                }
            };

            eval {
                if ( IS_UNIX ) {
                    MCE::Loop->init( { max_workers => get_minion_mce_worker_count() } );
                    mce_loop {
                        $sub->( @{$_} );
                    }
                    \@keys;
                    MCE::Loop->finish;
                } else {

                    # libarchive does not support threading on Windows
                    $sub->(@keys);
                }
            };

            $errors->push($@) if $@;
            my @err = $errors->values;
            @err ? $job->fail({errors => \@err}) : $job->finish({errors => []});
            if (!@err || ($job->info->{state} // '') eq 'failed') {
                LANraragi::Model::Archive::release_page_thumbnail_job($redis, $id, $job->id, $token);
            }
            $redis->quit;

            # Crashes on Windows so don't run it there
            if (IS_UNIX) {
                MCE::Shared->stop;
            }
        }
    );

    $minion->add_task(
        regen_all_thumbnails => sub {
            my ( $job,      @args )  = @_;
            my ( $thumbdir, $force ) = @args;

            my $logger = get_logger( "Minion", "minion" );
            my $redis  = LANraragi::Model::Config->get_redis;
            my @keys   = LANraragi::Utils::Database::all_archive_ids($redis);
            $redis->quit();

            $logger->info("Starting thumbnail regen job (force = $force)");
            my $errors = MCE::Shared->array;

            # Regen thumbnails for errythang if $force = 1, only missing thumbs o therwise
            my $sub = sub {
                my (@keys) = @_;

                foreach my $id (@keys) {

                    my $use_avif  = LANraragi::Model::Config->enable_avif_thumbnails;
                    my $use_jxl   = LANraragi::Model::Config->get_jxlthumbpages;
                    my $format    = $use_avif ? 'avif' : $use_jxl ? 'jxl' : 'jpg';
                    my $subfolder = substr( $id, 0, 2 );
                    my $thumbname = "$thumbdir/$subfolder/$id.$format";

                    unless ( $force == 0 && -e $thumbname ) {
                        eval {
                            $logger->debug("Regenerating for $id...");
                            extract_thumbnail( $thumbdir, $id, 0, 1, 1 );
                        };

                        if ($@) {
                            $logger->warn("Error while generating thumbnail: $@");
                            $errors->push($@);
                        }
                    }
                }
            };

            eval {
                if ( IS_UNIX ) {
                    MCE::Loop->init( { max_workers => get_minion_mce_worker_count() } );
                    mce_loop {
                        $sub->( @{$_} );
                    }
                    \@keys;
                    MCE::Loop->finish;
                } else {

                    # libarchive does not support threading on Windows
                    $sub->(@keys);
                }
            };

            my @err = $errors->values;

            # Crashes on Windows so don't run it there
            if (IS_UNIX) {
                MCE::Shared->stop;
            }

            # Regen thumbnails for all tankoubons (sequential - fewer items than archives)
            my $redis_tank = LANraragi::Model::Config->get_redis;
            my @tank_keys  = $redis_tank->keys('TANK_??????????');
            $redis_tank->quit();

            $logger->info("Regenerating thumbnails for " . scalar(@tank_keys) . " tankoubons...");

            foreach my $tank_id (@tank_keys) {
                my $use_jxl   = LANraragi::Model::Config->get_jxlthumbpages;
                my $format = LANraragi::Model::Config->enable_avif_thumbnails ? 'avif' : $use_jxl ? 'jxl' : 'jpg';
                my $subfolder = substr( $tank_id, 0, 2 );
                my $thumbname = "$thumbdir/$subfolder/$tank_id.$format";

                unless ( $force == 0 && -e $thumbname ) {
                    eval {
                        $logger->debug("Regenerating tank thumbnail for $tank_id...");

                        my $redis_t  = LANraragi::Model::Config->get_redis;
                        my @archives = $redis_t->zrangebyscore( $tank_id, 1, "+inf", "LIMIT", 0, 1 );
                        $redis_t->quit;

                        if (@archives) {
                            my $src = extract_thumbnail( $thumbdir, $archives[0], 0, 0, 1 );
                            make_path("$thumbdir/$subfolder");
                            copy_thumbnail($src, $thumbname);
                        }
                    };

                    if ($@) {
                        $logger->warn("Error while generating tank thumbnail for $tank_id: $@");
                        push @err, $@;
                    }
                }
            }

            $job->finish( { errors => \@err } );
        }
    );

    # Fork: dedup task suite lives in its own module to keep upstream merges small.
    LANraragi::Utils::Minion::Dedup::add_tasks($minion);
    LANraragi::Utils::Minion::PageSide::add_tasks($minion);
    LANraragi::Utils::Minion::Tachiyomi::add_tasks($minion);

    $minion->add_task(
        build_stat_hashes => sub {
            my ( $job, @args ) = @_;
            LANraragi::Model::Stats->build_stat_hashes;
            $job->finish;
        }
    );

    $minion->add_task(
        handle_upload => sub {
            my ( $job,  @args )  = @_;
            my ( $file, $catid ) = @args;

            my $logger = get_logger( "Minion", "minion" );

            if (IS_UNIX) {
                $file = decode_utf8($file);
            }

            $logger->info("Processing uploaded file $file...");

            # Since we already have a file, this goes straight to handle_incoming_file.
            my ( $status_code, $id, $title, $message, $details ) =
              LANraragi::Model::Upload::handle_incoming_file( $file, $catid, "", "", "", undef, undef, 1 );
            my $status = $status_code == 200 ? 1 : 0;
            $job->finish(
                {   success  => $status,
                    id       => $id,
                    category => $catid,
                    title    => redis_decode($title),    # Fix display issues in the response
                    message  => $message,
                    ( $details && $details->{existing_archive} ? (existing_archive => 1) : () )
                }
            );
        }
    );

    $minion->add_task(
        download_url => sub {
            my ( $job, @args )  = @_;
            my ( $url, $catid ) = @args;

            my $ua     = Mojo::UserAgent->new;
            my $logger = get_logger( "Minion", "minion" );
            $logger->info("Downloading requested URL...");

            # Keep a clean copy of the url for display and tagging
            my $og_url = $url;
            $og_url = trim_url($og_url);

            # If the URL is already recorded, abort the download
            my $recorded_id = LANraragi::Model::Stats::is_url_recorded($og_url);
            if ($recorded_id) {
                $job->finish(
                    {   success => 0,
                        url     => $og_url,
                        id      => $recorded_id,
                        message => "URL already downloaded!"
                    }
                );
                return;
            }

            # Check downloader plugins for one matching the given URL
            my $downloader = get_downloader_for_url($url);

            if ($downloader) {

                $logger->info( "Found downloader " . $downloader->{namespace} );
                my $tempdir = tempdir( CLEANUP => 1 );

                # Use the downloader to transform the URL
                my $plugname = $downloader->{namespace};
                my $plugin   = get_plugin($plugname);
                my %settings = get_plugin_parameters($plugname);

                my $plugin_result = LANraragi::Model::Plugins::exec_download_plugin( $plugin, $url, $tempdir, %settings );

                if ( exists $plugin_result->{error} ) {
                    $job->finish(
                        {   success => 0,
                            url     => $url,
                            message => $plugin_result->{error}
                        }
                    );
                    return;
                }

                # Check if the plugin provided a direct file path instead of a URL to download
                if ( exists $plugin_result->{file_path} ) {
                    my $tempfile = $plugin_result->{file_path};
                    $logger->info("Plugin directly provided file at: $tempfile");

                    # Add the url as a source: tag
                    my $tag = "source:$og_url";

                    # Hand off the result to handle_incoming_file
                    my ( $status_code, $id, $title, $message, $details ) =
                      LANraragi::Model::Upload::handle_incoming_file( $tempfile, $catid, $tag, "", "", undef, undef, 1 );
                    my $status = $status_code == 200 ? 1 : 0;

                    $job->finish(
                        {   success  => $status,
                            url      => $og_url,
                            id       => $id,
                            category => $catid,
                            title    => $title,
                            message  => $message,
                            ( $details && $details->{existing_archive} ? (existing_archive => 1) : () )
                        }
                    );
                    return;
                } else {

                    # Plugin provided a URL and User-Agent to download
                    $url = $plugin_result->{download_url};
                    $ua  = $plugin_result->{user_agent};
                    $logger->info("Downloader plugin provided a transformed URL.");
                }
            } else {
                $logger->debug("No downloader found, trying direct URL.");
            }

            # Download the URL
            eval {
                my $tempfile = LANraragi::Model::Upload::download_url( $url, $ua );
                $logger->info("URL downloaded to $tempfile");

                # Add the url as a source: tag
                my $tag = "source:$og_url";

                # Hand off the result to handle_incoming_file
                my ( $status_code, $id, $title, $message, $details ) =
                  LANraragi::Model::Upload::handle_incoming_file( $tempfile, $catid, $tag, "", "", undef, undef, 1 );
                my $status = $status_code == 200 ? 1 : 0;

                eval {
                    # Title might or might not be utf8 encoded
                    $title = decode_utf8($title);
                };

                $job->finish(
                    {   success  => $status,
                        url      => $og_url,
                        id       => $id,
                        category => $catid,
                        title    => $title,
                        message  => $message,
                        ( $details && $details->{existing_archive} ? (existing_archive => 1) : () )
                    }
                );
            };

            if ($@) {

                # Downloading failed...
                $job->finish(
                    {   success => 0,
                        url     => $og_url,
                        message => $@
                    }
                );
            }
        }
    );

    $minion->add_task(
        run_plugin => sub {
            my ( $job, @args ) = @_;
            my ( $namespace, $id, $scriptarg ) = @args;

            my $logger = get_logger( "Minion", "minion" );
            $logger->info("Running plugin $namespace...");

            my ( $pluginfo, $plugin_result ) = use_plugin( $namespace, $id, $scriptarg );

            $job->finish(
                {   type    => $pluginfo->{type},
                    success => ( exists $plugin_result->{error} ? 0 : 1 ),
                    error   => $plugin_result->{error},
                    data    => $plugin_result
                }
            );
        }
    );

    # Clear the stale thumbjob field when a page_thumbnails job fails or exhausts its retries.
    # Without this, a subsequent request sees thumbjob set and won't re-enqueue.
    $minion->on(
        failed => sub {
            my ( $minion, $job ) = @_;
            if ( $job->task eq 'page_thumbnails' ) {
                my ($id, undef, $token) = @{ $job->args };
                return unless $id;
                return if defined $token && ($job->info->{state} // '') ne 'failed';
                require LANraragi::Model::Archive;
                my $redis = LANraragi::Model::Config->get_redis;
                LANraragi::Model::Archive::release_page_thumbnail_job($redis, $id, $job->id, $token);
                $redis->quit;
            } elsif ( $job->task eq 'thumbnail_task' || $job->task eq 'tank_thumbnail_task' ) {
                my $lock_key = $job->args->[-1];
                _clear_thumbnail_job_lock( $lock_key, $job->id );
            }
        }
    );

    $minion->add_task(
        install_plugin => sub {
            my ( $job, @args ) = @_;
            my ( $namespace, $registry_id, $version, $force ) = @args;

            my $logger = get_logger( "Minion", "minion" );
            $logger->info("Installing managed plugin '$namespace' from registry '$registry_id'...");

            my $redis = LANraragi::Model::Config->get_redis_config;
            my ( $acquired, $result ) = eval {
                exec_with_lock_pure(
                    [ "plugin-write:" . uc($namespace) ],
                    sub {
                        my ( $status, $plugmeta, $message ) =
                            LANraragi::Model::Plugins::install_plugin( $namespace, $redis, $registry_id, $version, $force );
                        return { status => $status, plugmeta => $plugmeta, message => $message };
                    },
                    $redis,
                    INSTALL_LOCK_TTL
                );
            };
            my $err = $@;
            eval { $redis->quit(); 1 } or $logger->warn("Failed to close Redis connection after install of '$namespace': $@");

            if ($err) {
                $logger->error("install_plugin failed for '$namespace': $err");
                return $job->fail( { error => "Plugin installation failed." } );
            }

            unless ($acquired) {
                return $job->finish(
                    { success => 0, error => "Another plugin operation is already in progress for '$namespace'." } );
            }

            my ( $status, $plugmeta, $message ) = ( $result->{status}, $result->{plugmeta}, $result->{message} );
            if ( $status != 200 ) {
                return $job->finish( { success => 0, error => $message } );
            }

            $job->finish(
                {   success => 1,
                    error   => undef,
                    data    => {
                        name      => $plugmeta->{name},
                        namespace => $namespace,
                        version   => $plugmeta->{version},
                        registry  => $plugmeta->{registry},
                        sha256    => $plugmeta->{sha256},
                    }
                }
            );
        }
    );

    $minion->add_task(
        backup_json => sub {
            my ( $job, @args ) = @_;

            my $logger = get_logger( "Minion", "minion" );
            $logger->info("Starting backup JSON generation...");

            eval {
                # Generate the backup JSON with progress reporting
                my $json = LANraragi::Model::Backup::build_backup_JSON($job);

                # Write JSON to temp file
                my $tempdir  = get_temp();
                my $filename = "backup_" . $job->id . ".json";
                my $filepath = "$tempdir/$filename";

                open my $fh, '>', $filepath
                  or die "Cannot write to $filepath: $!";
                print $fh $json;
                close $fh;

                $logger->info("Backup JSON generated successfully at $filepath");

                $job->finish(
                    {   success  => 1,
                        filename => $filename,
                        path     => $filepath
                    }
                );
            };

            if ($@) {
                my $error = "Error generating backup JSON: $@";
                $logger->error($error);
                $job->fail( { error => $error } );
            }
        }
    );

    $minion->add_task(
        restore_backup => sub {
            my ( $job, @args ) = @_;
            my ($json_data) = @args;

            my $logger = get_logger( "Minion", "minion" );
            $logger->info("Starting backup restoration...");

            eval {
                LANraragi::Model::Backup::restore_job($json_data, $job);

                $logger->info("Backup restored successfully");

                $job->finish( { success => 1 } );
            };

            if ($@) {
                my $error = "Error restoring backup: $@";
                $logger->error($error);
                $job->fail( { error => $error } );
            }
        }
    );
}

1;

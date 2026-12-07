package LANraragi;

use local::lib;

use open ':std', ':encoding(UTF-8)';

use Mojo::Base 'Mojolicious';
use Mojo::File;
use Mojo::JSON;
use Storable;
use Sys::Hostname;
use Config;
use URI::Escape;
use Time::HiRes qw(gettimeofday);
use Compress::Zlib qw(memGzip);
use Digest::SHA qw(sha1_hex);
use File::Find qw(find);

use LANraragi::Utils::Generic    qw(start_shinobu start_minion get_version);
use LANraragi::Utils::Logging    qw(get_logger get_logdir);
use LANraragi::Utils::Plugins    qw(get_plugins);
use LANraragi::Utils::TempFolder qw(get_temp);
use LANraragi::Utils::Routing;
use LANraragi::Utils::Minion;
use LANraragi::Utils::I18N;
use LANraragi::Utils::I18NInitializer;

use LANraragi::Model::Search;
use LANraragi::Model::Config;
use LANraragi::Model::Plugins;
use LANraragi::Model::Registry;
use LANraragi::Model::Server;
use LANraragi::Model::Setup      qw(first_install_actions);
use LANraragi::Model::Metrics;

use constant IS_UNIX => ( $Config{osname} ne 'MSWin32' );

sub _is_archive_db_lrr_key {
    my $key = shift // "";
    return 1 if $key =~ /^LRR_(?:ALL_ARCHIVES|CATEGORIES|TANKS)(?::initialized)?$/;
    return 1 if $key eq 'LRR_DELETING';
    return 1 if $key =~ /^LRR_(?:UPLOAD_OPERATION|ADAPTIVE_OFFSET|TANK_THUMBJOB|INGEST_PENDING):/;
    return 0;
}

sub _generate_session_secret {
    if ( open my $fh, '<:raw', '/dev/urandom' ) {
        my $bytes = '';
        my $n     = read( $fh, $bytes, 32 );
        close $fh;
        return unpack( 'H*', $bytes ) if defined $n && $n == 32;
    }

    my $seed = join( ":", $$, time, gettimeofday(), map { rand() } 1 .. 16 );
    return sha1_hex($seed) . sha1_hex( reverse $seed );
}

sub is_baseurl_cookie_exempt {
    my $path = shift // "";

    return 1 if $path =~ m{(?:^|/)(?:css|js|themes|img)/};
    return 1 if $path =~ m{/(?:favicon\.ico|robots\.txt|app\.webappmanifest)$};
    return 1 if $path =~ m{(?:^|/)api/archives/[A-Fa-f0-9]{40}/thumbnail$};
    return 1 if $path =~ m{(?:^|/)api/archives/[A-Fa-f0-9]{40}/page$};
    return 1 if $path =~ m{(?:^|/)api/tankoubons/TANK_[^/]+/thumbnail$};

    return 0;
}

sub get_git_revision {
    my $gitdir = Mojo::File->new(".git");

    if ( -f $gitdir ) {
        my $gitfile = $gitdir->slurp;
        return unless $gitfile =~ /^gitdir:\s*(.+?)\s*$/m;
        $gitdir = Mojo::File->new($1);
    }

    return unless -d $gitdir;

    my $head_path = $gitdir->child("HEAD");
    return unless -e $head_path;

    my $head = $head_path->slurp;
    chomp $head;

    my $revision = $head;
    if ( $head =~ /^ref:\s*(.+)$/ ) {
        my $ref_path = $gitdir->child($1);
        return unless -e $ref_path;
        $revision = $ref_path->slurp;
        chomp $revision;
    }

    return unless $revision =~ /^([0-9a-f]{7,40})$/i;
    return substr( $1, 0, 12 );
}

sub get_source_asset_revision {
    my @roots = grep { -e $_ } qw(templates public/js public/css public/themes);
    return unless @roots;

    my @entries;
    find(
        {
            no_chdir => 1,
            wanted   => sub {
                return unless -f $_;

                my @stat = stat _;
                push @entries, join( ":", $File::Find::name, $stat[7], $stat[9] );
            }
        },
        @roots
    );

    return unless @entries;
    return substr( sha1_hex( join( "\n", sort @entries ) ), 0, 12 );
}

sub build_asset_version {
    my $version = shift;
    my $revision = $ENV{LRR_ASSET_REVISION} // get_git_revision() // get_source_asset_revision();

    return $version unless defined $revision && $revision =~ /^[0-9A-Za-z._-]+$/;
    return "$version-$revision";
}

# This method will run once at server start
sub startup {
    my $self = shift;

    if ( !IS_UNIX ) {
        # Enable autoflush
        $| = 1;
    }

    say "";
    say "";
    say "ｷﾀ━━━━━━(ﾟ∀ﾟ)━━━━━━!!!!!";

    my $version_info = get_version;

    my $version = $version_info->{version};
    my $vername = $version_info->{version_name};
    my $descstr = $version_info->{description};
    my $asset_version = build_asset_version($version);

    my $secret          = "";
    my $secretfile_path = get_temp . "/oshino";
    if ( -e $secretfile_path ) {
        $secret = Mojo::File->new($secretfile_path)->slurp;
    } else {

        # Generate a 256-bit random string as the secret and store it in a private file
        $secret = _generate_session_secret();
        Mojo::File->new($secretfile_path)->spew($secret);
        chmod 0600, $secretfile_path if IS_UNIX;
    }

    # Use the hostname alongside the random secret
    $self->secrets( [ $secret . hostname() ] );
    $self->plugin('RenderFile');

    # Set Template::Toolkit as default renderer so we can use the LRR templates
    $self->plugin('TemplateToolkit');
    $self->renderer->default_handler('tt2');

    #Remove upload limit
    $self->max_request_size(0);

    #Helper so controllers can reach the app's Redis DB quickly
    #(they still need to declare use Model::Config)
    $self->helper( LRR_CONF    => sub { LANraragi::Model::Config:: } );
    $self->helper( LRR_VERSION => sub { return $version; } );
    $self->helper( LRR_ASSET_VERSION => sub { return $asset_version; } );
    $self->helper( LRR_VERNAME => sub { return $vername; } );
    $self->helper( LRR_DESC    => sub { return $descstr; } );
    $self->defaults( asset_version => $asset_version );

    #Helper to JSON-encode a value for safe embedding in templates
    $self->helper( json_esc => sub { shift; return Mojo::JSON::to_json(shift); } );

    #Helper to build logger objects quickly
    $self->helper(
        LRR_LOGGER => sub {
            return get_logger( "LANraragi", "lanraragi" );
        }
    );

    # for some reason I can't call the one under LRR_CONF from the
    # templates, so create a separate helper here
    my $prefix = $self->LRR_CONF->get_baseurl();
    $self->helper( LRR_BASEURL => sub { return $prefix } );

    #Check if a Redis server is running on the provided address/port
    eval { $self->LRR_CONF->get_redis->ping(); };
    if ($@) {
        say "(╯・_>・）╯︵ ┻━┻";
        say "It appears your Redis database is currently not running.";
        say "The program will cease functioning now.";
        die;
    }

    # Catch Redis errors on our first connection. This is useful in case of temporary LOADING errors,
    # Where Redis lets us send commands but doesn't necessarily reply to them properly.
    # (https://github.com/redis/redis/issues/4624)
    while (1) {
        eval { $self->LRR_CONF->get_redis->keys('*') };

        last unless ($@);

        say "Redis error encountered: $@";
        say "Trying again in 2 seconds...";
        sleep 2;
    }

    # Initialize cache
    LANraragi::Utils::PageCache::initialize();

    # Load i18n
    LANraragi::Utils::I18NInitializer::initialize($self);

    # Check old settings and migrate them if needed.
    # Ignore archive-DB index sets and operational keys — those belong in DB 0.
    my @legacy_keys = grep { !_is_archive_db_lrr_key($_) } $self->LRR_CONF->get_redis->keys('LRR_*');
    if ( @legacy_keys ) {
        say "Migrating old settings to new format...";
        migrate_old_settings($self);
    }

    if ( $self->LRR_CONF->enable_devmode ) {
        $self->mode('development');
        $self->LRR_LOGGER->info("LANraragi $version (re-)started. (Debug Mode)");
    } else {
        $self->mode('production');
        $self->LRR_LOGGER->info("LANraragi $version started. (Production Mode)");
    }

    # Route Mojolicious/plugin logs (including OpenAPI validation warnings)
    # through LRR's rotating logger pipeline.
    $self->log( get_logger( "Mojolicious", "mojo" ) );

    # Reconcile discovered plugins with Redis state.
    my $redis_config = $self->LRR_CONF->get_redis_config;
    LANraragi::Model::Plugins::scan_plugins($redis_config);

    # Refresh plugin registries at server start.
    # This doesn't really help long-running servers, but those can just hit manual refreshes
    # in the Registry UI.
    foreach my $registry ( LANraragi::Model::Registry::get_registry_list($redis_config) ) {
        my $registry_id = $registry->{id};
        my ( $status, undef, $error ) = LANraragi::Model::Registry::refresh_registry( $registry_id, $redis_config );
        unless ( $status == 200 ) {
            $self->LRR_LOGGER->warn("Startup refresh of registry '$registry_id' failed: $error");
        }
    }

    # Reset restart flag.
    LANraragi::Model::Server::clear_restart_pending($redis_config);
    $redis_config->quit();

    #Plugin listing
    my @plugins = get_plugins("metadata");
    foreach my $pluginfo (@plugins) {
        my $name = $pluginfo->{name};
        $self->LRR_LOGGER->info( "Plugin Detected: " . $name );
    }

    @plugins = get_plugins("script");
    foreach my $pluginfo (@plugins) {
        my $name = $pluginfo->{name};
        $self->LRR_LOGGER->info( "Script Detected: " . $name );
    }

    @plugins = get_plugins("download");
    foreach my $pluginfo (@plugins) {
        my $name = $pluginfo->{name};
        $self->LRR_LOGGER->info( "Downloader Detected: " . $name );
    }

    # Enable Minion capabilities in the app
    if ( IS_UNIX ) {
        shutdown_from_pid( get_temp . "/minion.pid" );
    }

    my $redisad = $self->LRR_CONF->get_redisad;

    # URL encode the unix socket path so it can be recognized as the host
    if ( $redisad =~ m{^/} ) { $redisad = uri_escape( $redisad ); }

    my $miniondb      = $redisad . "/" . $self->LRR_CONF->get_miniondb;
    my $redispassword = $self->LRR_CONF->get_redispassword;

    # If the password is non-empty, add the required delimiters
    if ($redispassword) { $redispassword = "x:" . $redispassword . "@"; }

    say "Minion will use the Redis database at $miniondb";
    $self->plugin( 'Minion' => { Redis => "redis://$redispassword$miniondb" } );
    $self->LRR_LOGGER->info("Successfully connected to Minion database.");
    $self->minion->missing_after(5);    # Clean up older workers after 5 seconds of unavailability

    LANraragi::Utils::Minion::add_tasks( $self->minion );
    $self->LRR_LOGGER->debug("Registered tasks with Minion.");

    # Rebuild stat hashes
    # /!\ Enqueuing tasks must be done either before starting the worker, or once the IOLoop is started!
    # Anything else can cause weird database lockups.
    $self->minion->enqueue('build_stat_hashes');

    # Start a Minion worker in a subprocess
    start_minion($self);

    # Start File Watcher
    if ( IS_UNIX ) {
        shutdown_from_pid( get_temp . "/shinobu.pid" );
    }
    start_shinobu($self);

    # Check if this is a first-time installation.
    first_install_actions();

    # Hook to SIGTERM to cleanly kill minion+shinobu on server shutdown
    # As this is executed during before_dispatch, this code won't work if you SIGTERM without loading a single page!
    # (https://stackoverflow.com/questions/60814220/how-to-manage-myself-sigint-and-sigterm-signals)
    $self->hook(
        before_dispatch => sub {
            my $c = shift;
            if ( IS_UNIX ) {
                state $unused = add_sigint_handler();
            }

            my $prefix = $self->LRR_BASEURL;
            if ($prefix) {
                if ( !($prefix =~ m|^/[^"]*[^/"]$|) ) {
                    say "Warning: configured URL prefix '$prefix' invalid, ignoring";

                    # if prefix is invalid, then set it to empty for the cookie
                    $prefix = "";
                } else {
                    $c->req->url->base->path($prefix);
                }
            }

            # Skip cookie write on static asset requests so shared HTTP caches can reuse them.
            # The lrr_baseurl cookie is only consumed by page-level JS, not by /css|js|themes|img/*.
            # Match the tail of the path so this works with or without a base_url_path prefix.
            my $path = $c->req->url->path->to_string;
            unless ( is_baseurl_cookie_exempt($path) ) {
                # SameSite=Lax is the default behavior here; I set it
                # explicitly to get rid of a warning in the browser
                $c->cookie( "lrr_baseurl" => $prefix, { samesite => "lax", path => "/" } );
            }
        }
    );

    # Long-cache static assets. Templates append the deploy-specific asset version
    # for cache-busting, so a 1-day max-age is safe across fork deploys.
    $self->hook(
        after_static => sub {
            my $c    = shift;
            my $path = $c->req->url->path->to_string;
            if ( $path =~ m{(?:^|/)(?:css|js|themes|img)/} ) {
                $c->res->headers->cache_control("public, max-age=86400");
            }
        }
    );

    # Baseline security headers and response compression middleware:
    # gzip compressible text/JSON/JS/XML/SVG responses when the client advertises
    # Accept-Encoding: gzip. Allowlisting avoids slurping PDFs, EPUBs, archives,
    # images, or media into worker RAM. Compress::Zlib is already a dependency.
    $self->hook(
        after_dispatch => sub {
            my $c       = shift;
            my $headers = $c->res->headers;

            $headers->header( 'X-Content-Type-Options' => 'nosniff' )      unless defined $headers->header('X-Content-Type-Options');
            $headers->header( 'Referrer-Policy'        => 'same-origin' )  unless defined $headers->header('Referrer-Policy');
            $headers->header( 'X-Frame-Options'        => 'SAMEORIGIN' )   unless defined $headers->header('X-Frame-Options');

            return if $headers->content_encoding;

            my $ae = $c->req->headers->accept_encoding // '';
            return unless $ae =~ /gzip/i;

            my $content_type = $headers->content_type // '';
            return unless $content_type =~ m{^(?:text/|application/(?:json|javascript|xml|atom\+xml|xhtml\+xml)|image/svg\+xml)}i;

            my $body = $c->res->body;
            return unless defined $body && length($body) >= 500;

            my $compressed = memGzip($body);
            return unless defined $compressed;

            $c->res->body($compressed);
            $headers->content_encoding('gzip');
            $headers->content_length(length($compressed));
            $headers->append('Vary', 'Accept-Encoding');
        }
    );

    # Enable metrics collection if configured.
    # Metrics collection occurs at 2 layers, the API handling layer and the process layer
    # API metrics collection is done passively whenever an API call is processed.
    # Process metrics collection is done actively on a periodic basis.
    if (LANraragi::Model::Config->enable_metrics) {

        # Clean up metrics from previous server sessions
        LANraragi::Model::Metrics::cleanup_metrics();

        # Hook to start metrics timing (controllers are owned by their request)
        $self->hook(
            before_dispatch => sub {
                my $c = shift;
                $c->stash( 'metrics.start_time' => [ gettimeofday ] );
            }
        );

        # Hook to collect HTTP request metrics
        $self->hook(
            after_dispatch => sub {
                my $c = shift;
                LANraragi::Model::Metrics::collect_request_metrics($c);
            }
        );

        Mojo::IOLoop->recurring(1 => sub {
            LANraragi::Model::Metrics::flush_phase_metrics();
        });

        # Periodically collect process metrics and flush cached request metrics to redis
        Mojo::IOLoop->recurring(30 => sub {
            LANraragi::Model::Metrics::collect_process_metrics( "http" );
            LANraragi::Model::Metrics::flush_request_metrics_to_redis();
        });

        # Manage Mojo worker lifecycles
        $self->hook(
            before_server_start => sub {
                my ( $server, $app ) = @_;

                # track all active workers.
                $server->on(
                    spawn => sub {
                        my ( $prefork, $pid ) = @_;
                        LANraragi::Model::Metrics::register_worker($pid);
                    }
                );
                $server->on(
                    reap => sub {
                        my ( $prefork, $pid ) = @_;
                        LANraragi::Model::Metrics::unregister_worker($pid);
                    }
                );
            }
        );

        $self->LRR_LOGGER->info("Metrics collection is enabled.");

    }

    LANraragi::Utils::Routing::apply_routes($self);
    $self->LRR_LOGGER->info("Routing done! Ready to receive requests.");
}

sub shutdown_from_pid {
    my $file = shift;

    if ( -e $file && eval { retrieve($file); } ) {

        # Deserialize process
        my $oldproc = ${ retrieve($file) };
        my $pid     = $oldproc->pid;

        say "Killing process $pid from $file";
        $oldproc->kill();
        unlink($file);
    }
}

sub add_sigint_handler {
    my $old_int = $SIG{INT};
    $SIG{INT} = sub {
        if (LANraragi::Model::Config->enable_metrics) {
            LANraragi::Model::Metrics::flush_request_metrics_to_redis();
            LANraragi::Model::Metrics::flush_phase_metrics();
        }
        shutdown_from_pid( get_temp . "/shinobu.pid" );
        shutdown_from_pid( get_temp . "/minion.pid" );

        $old_int->(@_) if ref($old_int) eq 'CODE';    # Calling the old handler to cleanly exit the server
    }
}

sub migrate_old_settings {
    my $self = shift;

    # Grab all legacy LRR_* keys from LRR_CONF->get_redis and move them to the config DB.
    # Exclude archive-DB index sets and operational keys — those belong in DB 0.
    my $redis     = $self->LRR_CONF->get_redis;
    my $config_db = $self->LRR_CONF->get_configdb;
    my @keys      = grep { !_is_archive_db_lrr_key($_) } $redis->keys('LRR_*');

    foreach my $key (@keys) {
        say "Migrating $key to database $config_db";
        $redis->move( $key, $config_db );
    }

}

1;

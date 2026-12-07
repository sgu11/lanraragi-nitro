package LANraragi::Model::Archive;

use v5.36;
use experimental 'try';

use strict;
use warnings;
use utf8;

use Cwd 'abs_path';
use Encode qw(encode_utf8);
use Digest::SHA qw(sha256_hex);
use Redis;
use Mojo::JSON  qw(decode_json encode_json);
use Time::HiRes qw(gettimeofday tv_interval);
use File::Path  qw(remove_tree);
use File::Basename;
use File::Copy "cp";
use File::Path qw(make_path);

use LANraragi::Utils::Generic    qw(render_api_response);
use LANraragi::Utils::String     qw(trim trim_CRLF);
use LANraragi::Utils::TempFolder qw(get_temp);
use LANraragi::Utils::Logging    qw(get_logger);
use LANraragi::Utils::Archive    qw(extract_single_file extract_thumbnail is_cbw cbw_content_digest detect_cbw_image);
use LANraragi::Utils::Database   qw(invalidate_cache set_title set_tags set_summary get_archive_json get_archive_json_multi);
use LANraragi::Utils::ImageTransform qw(_crop_cache_key _crop_resize_cache_key _crop_nocrop_cache_key _apply_border_crop);
use LANraragi::Utils::ImagePipeline;
use LANraragi::Utils::ImageResponse qw(render_thumbnail_placeholder render_thumbnail_file);
use LANraragi::Utils::Login      qw(is_logged_in_api);
use LANraragi::Utils::PageCache  qw(fetch put clear_by_id get_generation is_current_generation);
use LANraragi::Utils::Redis      qw(redis_decode redis_encode);
use LANraragi::Utils::RedisScript qw(evalsha_cached);
use LANraragi::Utils::Vips       ();
use LANraragi::Model::Dedup::CoverIndex;
use LANraragi::Utils::Path       qw(unlink_path get_archive_path);
use LANraragi::Model::Metrics;

# get_title(id)
#   Returns the title for the archive matching the given id.
#   Returns undef if the id doesn't exist.
sub get_title ($id) {

    my $logger = get_logger( "Archives", "lanraragi" );
    my $redis  = LANraragi::Model::Config->get_redis;

    if ( $id eq "" ) {
        $logger->debug("No archive ID provided.");
        return ();
    }

    return redis_decode( $redis->hget( $id, "title" ) );
}

# Functions used when dealing with archives.

# Generates an array of all the archive JSONs in the database that have existing files.
# This doesn't include Tanks. 
sub generate_archive_list {

    my $redis = LANraragi::Model::Config->get_redis;
    my @keys  = LANraragi::Utils::Database::all_archive_ids($redis);
    $redis->quit;

    return get_archive_json_multi(@keys);
}

sub update_thumbnail {

    my ( $self, $id ) = @_;

    my $page = $self->req->param('page');
    $page = 1 unless $page;

    my $thumbdir = LANraragi::Model::Config->get_thumbdir;
    my $use_avif = LANraragi::Model::Config->enable_avif_thumbnails;
    my $use_jxl  = LANraragi::Model::Config->get_jxlthumbpages;
    my $format   = $use_avif ? 'avif' : $use_jxl ? 'jxl' : 'jpg';

    # Thumbnails are stored in the content directory, thumb subfolder.
    # Another subfolder with the first two characters of the id is used for FS optimization.
    my $subfolder = substr( $id, 0, 2 );
    my $thumbname = "$thumbdir/$subfolder/$id.$format";    # Path to main thumbnail

    my $newthumb = "";

    # Get the required thumbnail we want to make the main one
    no warnings 'experimental::try';
    try {
        $newthumb = extract_thumbnail( $thumbdir, $id, $page, 1, 1 )
    } catch ($e) {
        render_api_response( $self, "update_thumbnail", $e );
        return;
    }

    if ( !$newthumb ) {
        render_api_response( $self, "update_thumbnail", "Thumbnail not generated." );
    } else {
        $self->render(
            openapi => {
                operation     => "update_thumbnail",
                new_thumbnail => $newthumb,
                success       => 1
            }
        );
    }

}

sub generate_page_thumbnails {

    my ( $self, $id ) = @_;

    my $force = $self->req->param('force');
    $force = ( $force && $force eq "true" ) || "0";    # Prevent undef warnings by checking the variable first

    if ( $force && !is_logged_in_api($self) ) {
        $self->render(
            openapi => {
                operation => "generate_page_thumbnails",
                success   => 0,
                error     => "Authentication is required to force thumbnail regeneration."
            },
            status => 401
        );
        return;
    }

    my $logger   = get_logger( "Archives", "lanraragi" );
    my $thumbdir = LANraragi::Model::Config->get_thumbdir;
    my $use_avif = LANraragi::Model::Config->enable_avif_thumbnails;
    my $use_jxl  = LANraragi::Model::Config->get_jxlthumbpages;
    my $format   = $use_avif ? 'avif' : $use_jxl ? 'jxl' : 'jpg';

    # Get the number of pages in the archive
    my $redis = LANraragi::Model::Config->get_redis;
    if (!$redis->exists($id) || $redis->sismember('LRR_DELETING', $id)) {
        $redis->quit;
        return $self->render(
            openapi => {operation => "generate_page_thumbnails", success => 0, error => "Archive not found."},
            status => 404
        );
    }
    my $pages = $redis->hget( $id, "pagecount" ) // 0;

    my $subfolder = substr( $id, 0, 2 );
    my $thumbname = "$thumbdir/$subfolder/$id.$format";

    my $should_queue_job = 0;

    for ( my $page = 1; $page <= $pages; $page++ ) {
        my $thumbname = "$thumbdir/$subfolder/$id/$page.$format";

        unless ( $force == 0 && -e $thumbname ) {
            $logger->debug("Thumbnail for page $page doesn't exist (path: $thumbname or force=$force), queueing job.");
            $should_queue_job = 1;
            last;
        }
    }

    if (!$should_queue_job) {
        $redis->quit;
        return $self->render(
            openapi => {operation => "generate_page_thumbnails", success => 1,
                message => "No job queued, all thumbnails already exist."},
            status => 200
        );
    }

    my $minion = $self->minion;
    my $existing = $redis->hget($id, 'thumbjob') // '';
    my $job_id = $existing;
    unless (_is_active_minion_job($self, $existing)) {
        my $token = sha256_hex(join(':', $id, $$, gettimeofday(), rand()));
        my $reservation = evalsha_cached($redis, 'reserve_page_thumbnails', <<'LUA', $id, $existing, $token);
local id, previous, token = unpack(ARGV)
if redis.call('EXISTS', id) == 0 or redis.call('SISMEMBER', 'LRR_DELETING', id) == 1 then return -1 end
if (redis.call('HGET', id, 'thumbjob') or '') ~= previous then return 0 end
local now = tonumber(redis.call('TIME')[1])
local pending = tonumber(redis.call('HGET', id, 'thumbjob_reserved_until')) or 0
if previous == '' and pending > now then return 0 end
redis.call('HDEL', id, 'thumbjob')
redis.call('HSET', id, 'thumbjob_token', token, 'thumbjob_reserved_until', now + 30)
return 1
LUA
        if ($reservation < 1) {
            $job_id = $redis->hget($id, 'thumbjob') // '';
            unless ($reservation == 0 && _is_active_minion_job($self, $job_id)) {
                $redis->quit;
                $self->res->headers->header('Retry-After' => 1) if $reservation == 0;
                return $self->render(
                    openapi => {operation => "generate_page_thumbnails", success => 0,
                        error => $reservation == 0 ? "Thumbnail job is being registered. Retry shortly." : "Archive not found."},
                    status => $reservation == 0 ? 423 : 404
                );
            }
        } else {
            $job_id = eval { $minion->enqueue(page_thumbnails => [$id, $force, $token] => {priority => 0, attempts => 3}) };
            unless ($job_id) {
                release_page_thumbnail_job($redis, $id, '', $token);
                $redis->quit;
                return $self->render(
                    openapi => {operation => "generate_page_thumbnails", success => 0, error => "Could not queue thumbnail job."},
                    status => 503
                );
            }
            # A fast worker may already have released this reservation.
            claim_page_thumbnail_job($redis, $id, $job_id, $token);
        }
    }
    $self->render(
        openapi => {operation => "generate_page_thumbnails", success => 1, job => $job_id},
        status => 202
    );

    $redis->quit;
}

sub claim_page_thumbnail_job ($redis, $id, $job_id, $token) {
    return evalsha_cached($redis, 'claim_page_thumbnails', <<'LUA', $id, $job_id, $token);
local id, job, token = unpack(ARGV)
if redis.call('HGET', id, 'thumbjob_token') ~= token
    or redis.call('SISMEMBER', 'LRR_DELETING', id) == 1 then return 0 end
local current = redis.call('HGET', id, 'thumbjob')
if current and current ~= job then return 0 end
redis.call('HSET', id, 'thumbjob', job)
redis.call('HDEL', id, 'thumbjob_reserved_until')
return 1
LUA
}

sub release_page_thumbnail_job ($redis, $id, $job_id, $token = undef) {
    return evalsha_cached($redis, 'release_page_thumbnails', <<'LUA', $id, $job_id, $token // '');
local id, job, token = unpack(ARGV)
local owner = redis.call('HGET', id, 'thumbjob_token')
if token ~= '' then
    if owner ~= token then return 0 end
elseif owner or redis.call('HGET', id, 'thumbjob') ~= job then
    return 0
end
return redis.call('HDEL', id, 'thumbjob', 'thumbjob_token', 'thumbjob_reserved_until')
LUA
}

sub _thumbnail_format {
    my $use_avif = LANraragi::Model::Config->enable_avif_thumbnails;
    my $use_jxl  = LANraragi::Model::Config->get_jxlthumbpages;
    return $use_avif ? 'avif' : $use_jxl ? 'jxl' : 'jpg';
}

sub _thumbnail_mime ($format) {
    return {
        avif => "image/avif",
        jpg  => "image/jpeg",
        jxl  => "image/jxl",
        png  => "image/png",
    }->{$format} // "application/octet-stream";
}

sub _page_mime ($format) {
    return {
        avif => "image/avif",
        bmp  => "image/bmp",
        gif  => "image/gif",
        heic => "image/heic",
        heif => "image/heif",
        jpeg => "image/jpeg",
        jpg  => "image/jpeg",
        jxl  => "image/jxl",
        png  => "image/png",
        webp => "image/webp",
    }->{ lc( $format // "" ) } // "application/octet-stream";
}

sub _render_thumbnail_file ( $self, $thumbname, $format ) {
    return render_thumbnail_file($self, $thumbname, _thumbnail_mime($format));
}

sub _single_thumbnail_lock_key ( $id, $page, $format ) {
    return "LRR_THUMBJOB:$id:$page:$format";
}

sub _is_active_minion_job ( $self, $job_id ) {
    return 0 unless defined $job_id;

    my $existing_job = $self->minion->job($job_id);
    my $job_state    = $existing_job ? $existing_job->info->{state} : undef;
    return defined $job_state && ( $job_state eq "active" || $job_state eq "inactive" );
}

sub _queue_single_thumbnail_job ( $self, $lock_key, $task, $args ) {
    my $redis = LANraragi::Model::Config->get_redis_config;

    my $existing_id = $redis->get($lock_key);
    if ( _is_active_minion_job( $self, $existing_id ) ) {
        $redis->quit;
        return $existing_id;
    }
    $redis->del($lock_key) if defined $existing_id;

    my $job_id = $self->minion->enqueue( $task => [ @$args, $lock_key ] => { priority => 0, attempts => 3 } );
    my $claimed = $redis->set( $lock_key, $job_id, "NX", "EX", 600 );
    if ( !$claimed ) {
        my $winner = $redis->get($lock_key);
        eval { $self->minion->job($job_id)->remove; };
        $job_id = $winner if defined $winner;
    }

    $redis->quit;
    return $job_id;
}

sub serve_thumbnail {

    my ( $self, $id ) = @_;

    my $page = $self->req->param('page');
    $page = 0 unless defined($page) && length($page);
    unless ( $page =~ /^\d+$/ ) {
        return $self->render(
            openapi => { operation => "serve_thumbnail", success => 0, error => "Invalid thumbnail page." },
            status  => 400
        );
    }
    my $is_first_page = $page == 0;

    my $no_fallback = $self->req->param('no_fallback');
    $no_fallback = ( $no_fallback && $no_fallback eq "true" ) || "0";    # Prevent undef warnings by checking the variable first

    my $thumbdir = LANraragi::Model::Config->get_thumbdir;

    my $subfolder = substr( $id, 0, 2 );
    my $thumbbase = ($is_first_page) ? "$thumbdir/$subfolder/$id" : "$thumbdir/$subfolder/$id/$page";

    # Search for an existing thumbnail file matching the best format the client
    # supports: client-advertised formats first (avif > jxl), then all remaining,
    # with jpg always last as universal fallback.
    my $accept = $self->req->headers->accept // '';
    my @accept_formats;
    my @remaining;
    for my $fmt (qw(avif jxl jpg)) {
        if ($fmt eq 'jpg' || $accept =~ /image\/\Q$fmt\E/) {
            push @accept_formats, $fmt;
        } else {
            push @remaining, $fmt;
        }
    }
    push @accept_formats, @remaining;

    my $thumbname;
    for my $fmt (@accept_formats) {
        my $candidate = "$thumbbase.$fmt";
        if ( -s $candidate ) {
            $thumbname = $candidate;
            last;
        }
    }

    unless ($thumbname) {

        if ($no_fallback) {

            # A public miss may enqueue work, so bind it to a real archive and
            # one of that archive's pages instead of accepting arbitrary keys.
            my $archive_redis = LANraragi::Model::Config->get_redis;
            my $exists        = $archive_redis->exists($id);
            my $bulk_job = $exists ? $archive_redis->hget($id, 'thumbjob') : undef;
            my $pagecount     = $exists ? ( $archive_redis->hget( $id, "pagecount" ) // 0 ) : 0;
            $archive_redis->quit;

            unless ($exists) {
                return $self->render(
                    openapi => { operation => "serve_thumbnail", success => 0, error => "Archive not found." },
                    status  => 404
                );
            }
            if ( $page > 0 && $page > $pagecount ) {
                return $self->render(
                    openapi => { operation => "serve_thumbnail", success => 0, error => "Thumbnail page is out of range." },
                    status  => 400
                );
            }

            # Queue a Minion job to generate the thumbnail. The config-DB lock coalesces
            # duplicate misses for the same page/format while the job is active.
            my $format   = _thumbnail_format();
            my $lock_key = _single_thumbnail_lock_key( $id, $page, $format );
            my $job_id = $page > 0 && _is_active_minion_job($self, $bulk_job) ? $bulk_job
                : _queue_single_thumbnail_job($self, $lock_key, thumbnail_task => [ $thumbdir, $id, $page ]);
            $self->res->headers->cache_control('no-store');
            $self->res->headers->header('Retry-After', '1');
            $self->render(
                openapi => {
                    operation => "serve_thumbnail",
                    success   => 1,
                    job       => $job_id
                },
                status => 202
            );
        } else {
            render_thumbnail_placeholder($self);
        }
        return;
    }

    my ( $n, $p, $file_ext ) = fileparse( $thumbname, qr/\.[^.]*/ );
    _render_thumbnail_file( $self, $thumbname, substr( $file_ext, 1 ) );
}

sub get_page_data ( $id, $path, $metrics = undef, $generation = undef ) {
    $generation //= get_generation($id);
    my $archive = _resolve_archive_path($id);
    my $cache_path = _content_cache_path( $archive, $path );
    my $cachekey = "page/$id/$cache_path";
    my $content  = fetch($cachekey, $generation);
    if ( !defined($content) ) {
        $metrics->{cache_status} = "miss" if defined $metrics;

        # Extract the file from the parent archive if it doesn't exist
        my $extract_start = [gettimeofday];
        $content = extract_single_file( $archive, $path );
        $metrics->{extract_seconds} = tv_interval($extract_start) if defined $metrics;
        die "Requested image is missing or empty\n" unless defined($content) && length($content);
        put( $cachekey, $content, $generation );
    } else {
        $metrics->{cache_status} = "hit" if defined $metrics;
    }
    die "Archive content changed during image request\n" unless is_current_generation($id, $generation);
    return $content;
}

sub _content_cache_path ( $archive, $path ) {
    $path = encode_utf8($path) if utf8::is_utf8($path);
    return $path unless is_cbw($archive);
    return cbw_content_digest($archive) . "/$path";
}

# Per-worker memo of id -> on-disk archive path.
#
# The archive path for a given id is content-hash-stable: it only changes when
# the archive is replaced, re-id'd, or cleaned up. Resolving it on every
# PageCache miss used to open a fresh Redis connection (`get_redis` + AUTH +
# SELECT + HGET `file` + `quit`) per page. With reader preload firing several
# page requests in parallel, cold-reading a new archive paid this round-trip
# multiple times for a value that is invariant across the whole session.
#
# The memo is invalidated by invalidate_archive_path_cache(), which the
# archive-content mutation paths call (change_archive_id, delete_archive,
# clean_database, Shinobu filename-discrepancy rewrite). Per-worker is safe:
# a stale entry here only risks pointing at an old path, and the extraction
# call sites already handle missing files.
my %ARCHIVE_PATH_CACHE;
my $ARCHIVE_PATH_CACHE_GENERATION;

sub _archive_path_cache_generation_path {
    my $temp = eval { get_temp() };
    return unless $temp;
    return "$temp/archive-path-cache.generation";
}

sub _read_archive_path_cache_generation {
    my $path = _archive_path_cache_generation_path();
    return "" unless $path && -e $path;

    open( my $fh, '<', $path ) or return "";
    local $/ = undef;
    my $generation = <$fh> // "";
    close $fh;
    return $generation;
}

sub _bump_archive_path_cache_generation {
    my $path = _archive_path_cache_generation_path();
    return unless $path;

    my ( $sec, $usec ) = gettimeofday;
    my $tmp = "$path.$$.$usec.tmp";
    open( my $fh, '>', $tmp ) or return;
    print {$fh} "$sec.$usec.$$";
    close $fh or do { unlink $tmp; return; };
    rename( $tmp, $path ) or unlink $tmp;
}

sub _sync_archive_path_cache_generation {
    my $generation = _read_archive_path_cache_generation();
    if ( !defined $ARCHIVE_PATH_CACHE_GENERATION ) {
        $ARCHIVE_PATH_CACHE_GENERATION = $generation;
        return;
    }

    return if $ARCHIVE_PATH_CACHE_GENERATION eq $generation;

    %ARCHIVE_PATH_CACHE = ();
    $ARCHIVE_PATH_CACHE_GENERATION = $generation;
}

sub _resolve_archive_path ($id) {
    _sync_archive_path_cache_generation();
    return $ARCHIVE_PATH_CACHE{$id} if exists $ARCHIVE_PATH_CACHE{$id};

    my $redis   = LANraragi::Model::Config->get_redis;
    my $archive = get_archive_path( $redis, $id );
    $redis->quit();

    $ARCHIVE_PATH_CACHE{$id} = $archive;
    return $archive;
}

# Clear the per-worker archive-path memo. Call after any mutation that can
# change an archive's on-disk path or id mapping: change_archive_id,
# delete_archive, clean_database, and Shinobu's filename-discrepancy rewrite.
sub invalidate_archive_path_cache {
    my ($id) = @_;
    if ( defined $id ) {
        delete $ARCHIVE_PATH_CACHE{$id};
    } else {
        %ARCHIVE_PATH_CACHE = ();
    }
    _bump_archive_path_cache_generation();
}

sub serve_page {
    my ( $self, $id, $path ) = @_;

    my $logger = get_logger( "File Serving", "lanraragi" );

    $logger->debug("Page /$id/$path was requested");

    my $serving_start = [gettimeofday];
    my %image_metrics = (
        kind             => "page",
        variant          => "original",
        cache_status     => "miss",
        extract_seconds  => 0,
        resize_seconds   => 0,
        crop_seconds     => 0,
        crop_dims_seconds => 0,
    );
    my $crop_borders = ( $self->req->param('crop') // "" ) eq "border";
    my $generation = get_generation($id);

    my ( $n, $p, $file_ext ) = fileparse( $path, qr/\.[^.]*/ );
    my $format = substr( $file_ext, 1 ) || "jpg";
    my $archive = eval { _resolve_archive_path($id) };
    return $self->render(status => 404, text => 'Archive not found.') unless defined($archive) && length($archive);
    my $is_cbw_page = is_cbw($archive);
    my $cache_path = _content_cache_path($archive, $path);

    my $size = $self->req->param('size') // '';
    return $self->render(status => 400, text => 'Unsupported display size.')
        if length($size) && $size !~ /^(1280|1920|2560|3200|4096)$/;
    my $original = ($self->req->param('original') // '') eq 'true';
    $size = 0 if $original;
    my $resize = !$original && (LANraragi::Model::Config->enable_resize || $size);
    my $threshold = $resize ? LANraragi::Model::Config->get_threshold : undef;
    my $quality = $resize ? (LANraragi::Model::Config->enable_resize ? LANraragi::Model::Config->get_readquality : 85) : undef;
    $quality //= 85;
    my $cachekey = $resize
        ? ($crop_borders ? _crop_resize_cache_key($id, $cache_path, $threshold, $quality)
                         : "resize_page/$id/$cache_path/$threshold/$quality")
        : ($crop_borders ? _crop_cache_key($id, $cache_path, $format) : "page/$id/$cache_path");
    $cachekey .= "/display-v1/$size" if $size;
    # Earlier transformed entries could flatten animations whose member suffix
    # was uppercase or mislabeled. Do not reuse those variants after this fix.
    $cachekey .= "/animation-v2" if $resize || $crop_borders;
    $image_metrics{variant} = $resize ? ($crop_borders ? "cropped_resized" : "resized")
                                     : ($crop_borders ? "cropped" : "original");

    my $failed = sub ($error) {
        return unless $self->tx && !$self->tx->is_finished;
        $logger->warn("Image processing failed: $error");
        $self->render(status => 503, text => "Image processing failed. Retry shortly.");
    };
    my $render = sub ($result) {
        # A cancelled reader preload may finish after its HTTP transaction is
        # gone. Keep shared work/cache alive without rendering to that client.
        return unless $self->tx && !$self->tx->is_finished;
        return $failed->("Archive content changed during image request") unless is_current_generation($id, $generation);
        my $content = $result->{content};
        my $etag = '"' . sha256_hex($content) . '"';
        $self->res->headers->cache_control('private, no-cache');
        $self->res->headers->etag($etag);
        return $self->rendered(304) if ($self->req->headers->if_none_match // '') eq $etag;
        LANraragi::Model::Metrics::record_image_serving_metrics(
            %image_metrics, %{ $result->{metrics} // {} },
            duration_seconds => tv_interval($serving_start), bytes => length($content)
        );
        my $mime = image_mime($content, $format);
        $self->render_file(data => $content, content_disposition => 'inline', content_type => $mime,
            filename => $n . $file_ext);
    };

    # Cache hits render immediately. Misses share a variant-specific subprocess
    # and cross-worker file lease, without sleeping in the web event loop.
    my $lookup = sub {
        my $content = fetch($cachekey, $generation);
        if (!defined $content && $crop_borders && !$resize && defined fetch(_crop_nocrop_cache_key($id, $cache_path), $generation)) {
            $content = fetch("page/$id/$cache_path", $generation);
        }
        return defined $content ? {content => $content, metrics => {cache_status => 'hit'}} : undef;
    };
    my $cached = eval { $lookup->() };
    return $failed->($@) if $@;
    if ($cached) { return $render->($cached); }
    $self->render_later;
    my $job = {id => $id, path => $path, generation => $generation, cache_path => $cache_path,
        cachekey => $cachekey, crop => $crop_borders, resize => $resize, size => $size,
        quality => $quality, threshold => $threshold, format => $format, cbw => $is_cbw_page};
    return LANraragi::Utils::ImagePipeline::run_p("$cachekey/generation/$generation", $lookup,
        sub { compute_page($job) }, $job)->then($render)->catch($failed);
}

# Runs only in the fresh image interpreter on production cache misses.
sub compute_page ($job) {
    my ($id, $generation) = @$job{qw(id generation)};
    my %metrics = (cache_status => 'miss');
    my %page_metrics;
    my $content = get_page_data($id, $job->{path}, \%page_metrics, $generation);
    die "Requested image is missing or empty\n" unless defined($content) && length($content);
    my $source_format = lc($job->{cbw} ? detect_cbw_image($content)->{format} : $job->{format});
    my $animated = $content =~ /\AGIF8[79]a/s
        || (substr($content, 0, 8) eq "\x89PNG\r\n\x1a\n" && $content =~ /acTL/s)
        || (substr($content, 0, 4) eq 'RIFF' && substr($content, 8, 4) eq 'WEBP' && substr($content, 12, 4) eq 'VP8X'
            && (ord(substr($content, 20, 1)) & 2));
    my $cropped = 0;
    if ($job->{crop} && !$animated) {
        my $fused_resize = ( $job->{resize} && ( $job->{size} // 0 ) > 0 )
          ? { size => $job->{size}, quality => $job->{quality} }
          : undef;
        ($content, $cropped) = _apply_border_crop($id, $job->{cache_path}, $source_format,
            $content, \%metrics, $generation, $fused_resize);
    }
    if ($job->{resize} && !$animated && !delete $metrics{crop_fused_resize}) {
        my $started = [gettimeofday];
        $content = LANraragi::Model::Reader::resize_image($content, $job->{quality}, $job->{threshold}, $job->{size});
        $metrics{resize_seconds} = tv_interval($started);
    }
    $metrics{extract_seconds} = $page_metrics{extract_seconds} // 0;
    die "Archive content changed during image request\n" unless is_current_generation($id, $generation);
    put($job->{cachekey}, $content, $generation) if $job->{resize} || $cropped;
    return {content => $content, metrics => \%metrics};
}

sub image_mime ($content, $format) {
    return 'image/jpeg' if substr($content, 0, 2) eq "\xff\xd8";
    return 'image/png' if substr($content, 0, 8) eq "\x89PNG\r\n\x1a\n";
    return 'image/gif' if $content =~ /\AGIF8[79]a/s;
    return 'image/webp' if substr($content, 0, 4) eq 'RIFF' && substr($content, 8, 4) eq 'WEBP';
    return _page_mime($format);
}

sub update_metadata {
    my ( $id, $title, $tags, $summary ) = @_;

    unless ( defined $title || defined $tags ) {
        return "No metadata parameters (Please supply title, tags or summary)";
    }

    # Clean up the user's inputs and encode them.
    ( $_ = trim($_) )      for ( $title, $tags );
    ( $_ = trim_CRLF($_) ) for ( $title, $tags );

    if ( defined $title ) {
        set_title( $id, $title );
    }

    if ( defined $tags ) {
        set_tags( $id, $tags );
    }

    if ( defined $summary ) {
        set_summary( $id, $summary );
    }

    # Bust cache
    invalidate_cache();

    # No errors.
    return "";
}

sub add_toc_entry {
    my ( $id, $page, $title ) = @_;

    my $redis  = LANraragi::Model::Config->get_redis;
    my $logger = get_logger( "Archives", "lanraragi" );
    my $toc    = $redis->hget( $id, "toc" );

    no warnings 'experimental::try';
    try {
        $toc          = decode_json($toc);
        $toc->{$page} = $title;
        $toc          = encode_json($toc);
    } catch ($e) {
        $logger->warn(
            "Error while updating ToC: $e -- Will overwrite with a ToC containing the new data. (This is normal if this ID had no ToC yet.)"
        );
        $toc          = {};
        $toc->{$page} = $title;
        $toc          = encode_json($toc);
    }
    $redis->hset( $id, "toc", $toc );

    $redis->quit();
    return "";
}

sub remove_toc_entry {
    my ( $id, $page ) = @_;

    my $redis  = LANraragi::Model::Config->get_redis;
    my $logger = get_logger( "Archives", "lanraragi" );
    my $toc    = $redis->hget( $id, "toc" );

    no warnings 'experimental::try';
    try {
        $toc = decode_json($toc);
        delete $toc->{$page};
        $toc = encode_json($toc);
    } catch ($e) {
        $logger->warn("Error while updating ToC: $e -- Will overwrite with a blank ToC.");
        $toc = "{}";
    }
    $redis->hset( $id, "toc", $toc );

    $redis->quit();
    return "";
}

# Delete the selected physical file. Keep the archive when another mapped copy survives.
sub delete_archive ( $id, $options = undef ) {
    $options //= {};

    my $redis    = LANraragi::Model::Config->get_redis;
    my $filename = get_archive_path( $redis, $id );
    my $had_file = defined $filename && -e $filename;
    my $redis_config;
    my @mapped_paths;
    unless ( $options->{preserve_file} ) {
        $redis_config = LANraragi::Model::Config->get_redis_config;
        my %filemap = $redis_config->hgetall("LRR_FILEMAP");
        @mapped_paths = grep { $filemap{$_} eq $id } keys %filemap;
        my @survivors = sort grep { $_ ne ($filename // '') && -f $_ } @mapped_paths;
        # A stale mapping must never connect this ID to different contents.
        for my $path (@survivors) {
            my $prefix_id = LANraragi::Utils::Database::compute_id($path);
            die "Archive file mapping changed; rescan the library before deleting.\n"
                unless LANraragi::Utils::Database::resolve_archive_id(
                    $path, $prefix_id, $redis, { mapped_id => $id }
                ) eq $id;
        }
        if ( defined $filename && -e $filename ) {
            my $owner = $filemap{$filename};
            die "Archive file mapping changed; rescan the library before deleting.\n"
                if defined $owner && $owner ne $id;
        }
        if (@survivors) {
            my $survivor = $survivors[0];
            my ( $name ) = fileparse( $survivor, qr/\.[^.]*/ );
            my @previous = $redis->hmget( $id, qw(file name arcsize) );
            # Publish a valid surviving path before the unlink event can reach
            # Shinobu. Human metadata and collection memberships remain intact.
            $redis->hset( $id, file => $survivor, name => redis_encode($name), arcsize => -s $survivor );
            invalidate_archive_path_cache($id);
            clear_by_id($id);
            if ( defined $filename && -e $filename && !unlink_path($filename) ) {
                for my $i ( 0 .. 2 ) {
                    my $field = (qw(file name arcsize))[$i];
                    defined $previous[$i] ? $redis->hset($id, $field, $previous[$i]) : $redis->hdel($id, $field);
                }
                invalidate_archive_path_cache($id);
                clear_by_id($id);
                $redis_config->quit;
                $redis->quit;
                return "0";
            }
            $redis->hdel( $id, qw(pagefiles pagecount thumbhash) );
            LANraragi::Utils::PageSide::clear_first_spread_start_detection($redis, $id);
            LANraragi::Model::Dedup::CoverIndex::invalidate_cover_dedup_signals($redis, $redis_config, $id);
            for my $path (@mapped_paths) {
                next if -e $path;
                $redis_config->hdel("LRR_FILEMAP", $path);
                $redis_config->hdel("LRR_FILEMAP_PENDING", $path);
            }
            # Missing derived data is safe to rebuild from the surviving path;
            # never drop its archive hash if recalculation fails.
            LANraragi::Utils::Database::add_pagecount($redis, $id);
            my $thumbdir = LANraragi::Model::Config->get_thumbdir;
            my $subfolder = substr( $id, 0, 2 );
            unlink "$thumbdir/$subfolder/$id.$_" for qw(jpg jxl avif);
            remove_tree("$thumbdir/$subfolder/$id/");
            invalidate_cache();
            $redis_config->quit;
            $redis->quit;
            return $filename // $survivor;
        }
        # Unlink failure must leave all metadata and indexes available for retry.
        if ( defined $filename && -e $filename && !unlink_path($filename) ) {
            $redis_config->quit;
            $redis->quit;
            return "0";
        }
        for my $path (@mapped_paths) {
            $redis_config->hdel("LRR_FILEMAP", $path);
            $redis_config->hdel("LRR_FILEMAP_PENDING", $path);
        }
        $redis_config->quit;
    }
    my $oldtags  = $redis->hget( $id, "tags" );
    $oldtags = redis_decode($oldtags);

    my $oldtitle = lc( redis_decode( $redis->hget( $id, "title" ) ) );
    $oldtitle = trim($oldtitle);
    $oldtitle = trim_CRLF($oldtitle);
    $oldtitle = redis_encode($oldtitle);

    # Retire the ID before scanning any collection. Membership commits check
    # this fence in the archive DB. Retrying deletion can finish a partial cleanup.
    $redis->sadd( "LRR_DELETING", $id );
    foreach my $tank_id ( LANraragi::Model::Tankoubon::get_tankoubons_containing_archive($id) ) {
        LANraragi::Model::Tankoubon::remove_from_tankoubon( $tank_id, $id );
    }
    require LANraragi::Model::Category;
    LANraragi::Model::Category::remove_deleted_member($redis, $id);

    my $stamps = $redis->hget($id, "stamps");
    my $keys = defined $stamps ? eval { decode_json($stamps) } : [];
    # Historical collisions can point at another archive's stamp. Delete only
    # records currently owned by the archive being retired.
    for my $stamp (ref $keys eq 'ARRAY' ? @$keys : ()) {
        next unless defined $stamp && $stamp =~ /^STAMPS_\d+_\d+$/;
        $redis->del($stamp) if ($redis->hget($stamp, 'archive_id') // '') eq $id;
    }
    $redis->multi;
    $redis->srem( "LRR_ALL_ARCHIVES", $id );
    $redis->del($id);
    $redis->srem( "LRR_DELETING", $id );
    $redis->exec;
    $redis->quit();

    # Drop the per-worker id->path memo so a future re-added archive at the
    # same id resolves fresh, and clear all page-byte variants for that id.
    invalidate_archive_path_cache($id);
    clear_by_id($id);

    # Clean up cover duplicate pairs for the deleted archive.
    eval {
        my $redis_cfg = LANraragi::Model::Config->get_redis_config;
        LANraragi::Model::Dedup::CoverIndex::remove_pairs_for_archive($redis_cfg, $id);
        $redis_cfg->quit;
    };

    LANraragi::Utils::Database::update_indexes( $id, $oldtags, "" );

    # Remove matching data from the search indexes
    my $redis_search = LANraragi::Model::Config->get_redis_search;
    $redis_search->zrem( "LRR_TITLES", "$oldtitle\0$id" );
    $redis_search->srem( "LRR_NEW",         $id );
    $redis_search->srem( "LRR_UNTAGGED",    $id );
    $redis_search->srem( "LRR_TANKGROUPED", $id );
    $redis_search->quit();

    invalidate_cache();

    if ( defined $filename ) {
        # Upload replacement has already installed the new bytes at this path.
        my $status = $options->{preserve_file} || $had_file;

        my $thumbdir  = LANraragi::Model::Config->get_thumbdir;
        my $subfolder = substr( $id, 0, 2 );

        my $jpg_thumbname = "$thumbdir/$subfolder/$id.jpg";
        unlink $jpg_thumbname;

        my $jxl_thumbname = "$thumbdir/$subfolder/$id.jxl";
        unlink $jxl_thumbname;

        my $avif_thumbname = "$thumbdir/$subfolder/$id.avif";
        unlink $avif_thumbname;

        # Delete the thumbpages folder
        remove_tree("$thumbdir/$subfolder/$id/");

        return $status ? $filename : "0";
    }

    return "0";
}

1;

package LANraragi::Controller::Api::Archive;
use Mojo::Base 'Mojolicious::Controller';

use Digest::SHA;
use Redis;
use Config;
use Encode;
use Storable;
use Scalar::Util qw(looks_like_number);
use Mojo::JSON qw(decode_json);

use File::Temp qw(tempdir tmpnam);
use File::Basename;

use LANraragi::Utils::Generic  qw(render_api_response is_archive get_bytelength exec_with_lock exec_with_lock_pure);
use LANraragi::Utils::Database qw(get_archive_json set_isnew);
use LANraragi::Utils::Logging  qw(get_logger);
use LANraragi::Utils::PageSide qw(store_user_first_spread_start);
use LANraragi::Utils::AdaptiveOffsetState;
use LANraragi::Utils::UploadValidation ();
use LANraragi::Model::UploadOperation ();
use LANraragi::Utils::RedisScript qw(evalsha_cached);
use LANraragi::Utils::Redis    qw(redis_encode);
use LANraragi::Utils::Path     qw(compat_path get_archive_path move_path);

use LANraragi::Utils::Login     qw(is_logged_in_api);
use LANraragi::Utils::Tachiyomi qw(
  enqueue_tachiyomi_filelist_warm get_tachiyomi_metadata_cache
  is_tachiyomi_client set_tachiyomi_metadata_cache
);

use LANraragi::Model::Archive;
use LANraragi::Model::Category;
use LANraragi::Model::Config;
use LANraragi::Model::Dedup::CoverIndex;
use LANraragi::Model::Dedup::ReviewLog;
use LANraragi::Model::Reader;

use constant IS_UNIX => ( $Config{osname} ne 'MSWin32' );

# Archive API.


sub serve_archivelist {
    my $self   = shift->openapi->valid_input or return;
    my @idlist = LANraragi::Model::Archive::generate_archive_list;
    $self->render( openapi => \@idlist );
}

sub serve_untagged_archivelist {
    my $self  = shift->openapi->valid_input or return;
    my $redis = $self->LRR_CONF->get_redis_search;

    my @untagged = $redis->smembers("LRR_UNTAGGED");
    $redis->quit;

    $self->render( openapi => \@untagged );
}

sub _attach_upload_validation {
    my ($arcdata, $redis, $id) = @_;
    delete $arcdata->{upload_validation};
    my $validation = eval {
        my ($stored, $stamp, $file) = @{$redis->hmget($id, qw(upload_validation upload_validation_stamp file))};
        defined($stored) && defined($stamp)
            && LANraragi::Model::Dedup::ContentVerification::file_stamp($file) eq $stamp
            ? decode_json($stored) : undef;
    };
    $arcdata->{upload_validation} = $validation if ref($validation) eq 'HASH';
}

sub serve_metadata {
    my $self  = shift->openapi->valid_input or return;
    my $id    = $self->stash('id');
    my $redis = $self->LRR_CONF->get_redis;

    my $tachiyomi = is_tachiyomi_client($self);
    if ($tachiyomi) {
        if ( my $cached = get_tachiyomi_metadata_cache($id) ) {
            _attach_upload_validation($cached, $redis, $id);
            $redis->quit;
            return $self->render( openapi => $cached );
        }
    }

    my $arcdata = get_archive_json( $redis, $id );
    _attach_upload_validation($arcdata, $redis, $id) if $arcdata;
    $redis->quit;

    if ($arcdata) {
        $arcdata->{adaptiveoffset_enabled} = LANraragi::Utils::AdaptiveOffsetState::enabled() ? 1 : 0;
        if ($tachiyomi) {
            set_tachiyomi_metadata_cache( $id, $arcdata );
            enqueue_tachiyomi_filelist_warm( $self, $id );
        }
        # Metadata includes editable title/tags/summary fields. Keep the
        # response private but require revalidation so post-edit readers do not
        # reuse stale metadata for a fixed max-age window.
        $self->res->headers->cache_control('private, no-cache');
        $self->res->headers->vary('Accept-Encoding');
        $self->render( openapi => $arcdata );
    } else {
        render_api_response( $self, "metadata", "This ID doesn't exist on the server." );
    }
}

sub serve_adaptiveoffset {
    my $self = shift->openapi->valid_input or return;
    my $redis = $self->LRR_CONF->get_redis;
    my $result = eval { LANraragi::Utils::AdaptiveOffsetState::read_state($redis, $self->stash('id'), 1) };
    $redis->quit;
    $result //= {status => 'error'};
    my $code = $result->{status} eq 'error' ? 503 : $result->{status} eq 'pending' ? 202 : 200;
    $self->res->headers->cache_control('no-store');
    $self->res->headers->header('Retry-After' => 2) if $code != 200;
    $self->render(status => $code, openapi => $result);
}

# Find which categories this ID is saved in.
sub get_categories {

    my $self = shift->openapi->valid_input or return;
    my $id   = $self->stash('id');

    my @categories = LANraragi::Model::Category::get_categories_containing_archive($id);

    $self->render(
        openapi => {
            operation  => "find_arc_categories",
            categories => \@categories,
            success    => 1
        }
    );
}

sub serve_thumbnail {
    my $self = shift->openapi->valid_input or return;
    my $id   = $self->stash('id');
    LANraragi::Model::Archive::serve_thumbnail( $self, $id );
}

sub update_thumbnail {
    my $self = shift->openapi->valid_input or return;
    my $id   = $self->stash('id');
    LANraragi::Model::Archive::update_thumbnail( $self, $id );
}

sub generate_page_thumbnails {
    my $self = shift->openapi->valid_input or return;
    my $id   = $self->stash('id');
    LANraragi::Model::Archive::generate_page_thumbnails( $self, $id );
}

# Use RenderFile to get the file of the provided id to the client.
sub serve_file {

    my $self  = shift->openapi->valid_input or return;
    my $id    = $self->stash('id');
    my $redis = $self->LRR_CONF->get_redis;

    my $file = get_archive_path( $redis, $id );
    $redis->quit();
    $self->render_file( filepath => compat_path($file), filename => basename($file) );
}

# Create a file archive along with any metadata.
# adapted from Upload.pm
sub _upload_sha1_hex {
    my ($upload) = @_;

    my $asset = $upload->asset;
    my $sha   = Digest::SHA->new(1);
    my $offset = 0;

    while (1) {
        my $chunk = $asset->get_chunk($offset, 131072);
        die "Could not read uploaded file for checksum validation.\n" unless defined $chunk;
        last if $chunk eq "";

        $sha->add($chunk);
        $offset += length($chunk);
    }

    return $sha->hexdigest;
}

sub upload_operation_status {
    my $self = shift->openapi->valid_input or return;
    my $uuid = $self->stash('operation_id');
    $self->res->headers->cache_control('no-store');
    my $digest;
    unless (is_logged_in_api($self, 1)) {
        $digest = $self->req->headers->header('X-LRR-Upload-Archive-SHA256');
        # The general config cache can lag behind password protection being
        # enabled. Check the authoritative flag before accepting a digest.
        return $self->render(status => 401, json => {code => 'unauthorized'})
            unless defined($digest) && ($self->LRR_CONF->get_redis_config->hget('LRR_CONFIG', 'enablepass') // '1') eq '0';
    }
    my $result = LANraragi::Model::UploadOperation::valid_id($uuid)
        && LANraragi::Model::UploadOperation::status($self->LRR_CONF->get_redis, $uuid, $digest);
    return $self->render(status => 404, openapi => {code => 'upload_operation_not_found'}) unless $result;
    return $self->render(openapi => $result);
}

sub create_archive {
    my $self   = shift->openapi->valid_input or return;
    my $logger = get_logger( "Archive API ", "lanraragi" );

    # receive uploaded file
    my $upload            = $self->req->upload('file');
    my $expected_checksum = $self->req->param('file_checksum');    # optional
    # require file
    if ( !defined $upload || !$upload ) {
        return $self->render(
            openapi => {
                operation => "upload",
                success   => 0,
                error     => "No file attached"
            },
            status => 400
        );
    }

    my $validation_raw = $self->req->param('archive_validation');
    my $validation_request;
    if (defined $validation_raw) {
        $validation_request = eval {LANraragi::Utils::UploadValidation::parse_request($validation_raw)};
        unless ($validation_request) {
            my $error = $@;
            my $failure = ref($error) eq 'HASH' ? $error
                : {code => 'validation_invalid', error => 'Invalid archive_validation.'};
            return $self->render(status => 422, openapi => {operation => 'upload', success => 0, %$failure});
        }
        unless ($upload && $upload->filename =~ /\.(?:zip|cbz)\z/i) {
            return $self->render(status => 422, openapi => {operation => 'upload', success => 0,
                code => 'unsupported_container', error => 'Validation v1 supports ZIP/CBZ uploads only.'});
        }
        if ($upload->size > LANraragi::Utils::UploadValidation::MAX_BYTES()) {
            return $self->render(status => 422, openapi => {operation => 'upload', success => 0,
                code => 'validation_limit_exceeded', error => 'Compressed archive exceeds byte limit.'});
        }
    }

    my $uuid = $self->req->param('upload_operation_id');
    my $sha = $self->req->param('archive_sha256');
    my $operation;
    if (defined($uuid) || defined($sha)) {
        unless ($validation_request && LANraragi::Model::UploadOperation::valid_id($uuid)
            && defined($sha) && $sha =~ /\A[0-9a-f]{64}\z/) {
            return $self->render(status => 422, openapi => {operation => 'upload', success => 0,
                code => 'validation_invalid', error => 'Operation tracking requires validation v1, a v4 UUID and lowercase archive SHA-256.'});
        }
        $operation = LANraragi::Model::UploadOperation::request($uuid, $sha, $upload->filename,
            $validation_request->{manifest_sha256}, lc($expected_checksum // ''),
            map {scalar $self->req->param($_) // ''} qw(category_id tags title summary));
    }

    # checksum verification stage.
    if ($expected_checksum) {
        my $actual_checksum = _upload_sha1_hex($upload);
        if ( lc($expected_checksum) ne $actual_checksum ) {
            return $self->render(
                openapi => {
                    operation => "upload",
                    success   => 0,
                    code      => 'checksum_mismatch',
                    error     => "Checksum mismatch: expected $expected_checksum, got $actual_checksum."
                },
                status => 417
            );
        }
    }

    my $filename   = $upload->filename;
    my $uploadMime = $upload->headers->content_type;

    my $upload_handler = sub {

            # metadata extraction
            my $catid   = $self->req->param('category_id');
            my $tags    = $self->req->param('tags');
            my $title   = $self->req->param('title');
            my $summary = $self->req->param('summary');

            # return error if archive is not supported.
            if ( !is_archive($filename) ) {
                return $self->render(
                    openapi => {
                        operation => "upload",
                        success   => 0,
                        error     => "Unsupported file extension ($filename)"
                    },
                    status => 415
                );
            }

            # Move file to a temp folder (not the default LRR one)
            my $tempdir = tempdir();

            my ( $fn, $path, $ext ) = fileparse( $filename, qr/\.[^.]*/ );
            my $byte_limit = LANraragi::Model::Config->enable_cryptofs ? 143 : 255;

            $filename = $fn;
            while ( get_bytelength( $filename . $ext . ".upload" ) > $byte_limit ) {
                $filename = substr( $filename, 0, -1 );
            }
            $filename = $filename . $ext;

            my $tempfile = $tempdir . '/' . $filename;

            # On Windows Mojo will hold an open handle to the upload file preventing us from using the long-path compatible
            # methods to move it.
            # Workaround it by using another temp file as a target for Mojo's move_to so that the original handle can be closed.
            my $mojo_temp = tmpnam();
            if ( !$upload->move_to($mojo_temp) ) {
                $logger->error("Could not move uploaded file $filename to $mojo_temp");
                return $self->render(
                    openapi => {
                        operation => "upload",
                        success   => 0,
                        error     => "Couldn't move uploaded file to temporary location."
                    },
                    status => 500
                );
            }

            if ( !move_path( $mojo_temp, $tempfile ) ) {    # Move the file for real this time
                $logger->error("Could not move uploaded file $mojo_temp to $tempfile");
                return $self->render(
                    openapi => {
                        operation => "upload",
                        success   => 0,
                        error     => "Couldn't move uploaded file to temporary location."
                    },
                    status => 500
                );
            }

            my ( $status_code, $id, $response_title, $message, $receipt ) =
              LANraragi::Model::Upload::handle_incoming_file( $tempfile, $catid, $tags, $title, $summary, $validation_request, $operation );

            unless ( $status_code == 200 ) {
                return $self->render(
                    openapi => {
                        operation => "upload",
                        success   => 0,
                        error     => $message,
                        id        => $id,
                        %{$receipt // {}},
                    },
                    status => $status_code
                );
            }

            return $self->render(
                openapi => {
                    operation => "upload",
                    success   => 1,
                    id        => $id,
                    %{$receipt // {}},
                },
                status => 200
            );
        };
    my $validated_upload = sub {
        my ($acquired) = exec_with_lock_pure(["upload:$filename"], $upload_handler, undef, 300);
        return $self->render(status => 503, openapi => {operation => 'upload', success => 0,
            code => 'archive_busy', error => 'An upload with this filename is being processed.'}) unless $acquired;
    };
    if ($operation) {
        my $redis = $self->LRR_CONF->get_redis;
        my $conflict = sub {
            return $self->render(status => 409, openapi => {operation => 'upload', success => 0,
                code => 'upload_operation_conflict', error => 'This operation ID belongs to another request.'});
        };
        my ($locked) = exec_with_lock_pure(["upload-operation:" . lc($uuid)], sub {
            return $conflict->() unless LANraragi::Model::UploadOperation::begin_attempt($redis, $operation);
            $validated_upload->();
            LANraragi::Model::UploadOperation::failed_attempt($redis, $operation)
                if ($self->res->code // 200) >= 400;
        }, undef, 600);
        unless ($locked) {
            my $bound = $redis->hget($operation->{key}, 'fingerprint');
            return $conflict->() if defined($bound) && $bound ne $operation->{fingerprint};
            return $self->render(status => 503, openapi => {operation => 'upload', success => 0,
                code => 'archive_busy', error => 'This upload operation is in progress.'});
        }
    } elsif ($validation_request) {
        $validated_upload->();
    } else {
        exec_with_lock($self, "upload:$filename", 'upload', $filename, $upload_handler);
    }
}

# Serve an archive page from the temporary folder, using RenderFile.
sub serve_page {
    my $self = shift->openapi->valid_input or return;
    my $id   = $self->stash('id');
    my $path = $self->req->param('path')                 || "404.xyz";

    LANraragi::Model::Archive::serve_page( $self, $id, $path );
}

sub get_file_list {
    my $self = shift->openapi->valid_input or return;
    my $id   = $self->stash('id');

    my $force = ($self->req->param('force') // '') eq "true" || "0";
    my $reader_json;

    eval { $reader_json = LANraragi::Model::Reader::build_reader_JSON( $self, $id, $force ); };
    my $err = $@;

    if ($err) {
        render_api_response( $self, "get_file_list", $err );
    } else {
        # Page order and display revisions can change without changing the ID.
        # Revalidate the manifest before reusing browser image URLs.
        unless ($force) {
            $self->res->headers->cache_control('private, no-cache');
            $self->res->headers->vary('Accept-Encoding');
        }
        $self->render( openapi => $reader_json );
    }
}

sub add_new {
    my $self = shift->openapi->valid_input or return;
    my $id   = $self->stash('id');

    return unless exec_with_lock(
        $self,
        "archive-write:$id",
        "add_new",
        $id,
        sub {
            set_isnew( $id, "true" );
            render_api_response( $self, "add_new" );
        }
    );
}

sub clear_new {
    my $self = shift->openapi->valid_input or return;
    my $id   = $self->stash('id');

    return unless exec_with_lock(
        $self,
        "archive-write:$id",
        "clear_new",
        $id,
        sub {
            set_isnew( $id, "false" );

            $self->render(
                openapi => {
                    operation => "clear_new",
                    id        => $id,
                    success   => 1
                }
            );
        }
    );
}

sub delete_archive {
    my $self = shift->openapi->valid_input or return;
    my $id   = $self->stash('id');
    my $pair = $self->req->param('cover_pair');
    my $generation = $self->req->param('cover_generation');
    my $conditional = defined $pair || defined $generation;
    if ($conditional) {
        $pair = LANraragi::Model::Dedup::ReviewLog::canonical_pair($pair);
        return $self->render(status => 400, json => { error => 'Provide cover_pair containing this archive and cover_generation together' })
            unless defined $pair && grep({ $_ eq $id } split /\|/, $pair)
                && defined $generation && length($generation) && length($generation) <= 128;
    }

    return unless exec_with_lock(
        $self,
        "archive-write:$id",
        "delete_archive",
        $id,
        sub {
            # Upload replacement uses the same archive-write lock. Recheck the
            # displayed pair after acquiring it, before any file/metadata delete.
            if ($conditional) {
                my $redis_cfg = LANraragi::Model::Config->get_redis_config;
                my $exists = defined $redis_cfg->zscore(LANraragi::Model::Dedup::CoverIndex::PAIR_KEY(), $pair);
                my $raw = $redis_cfg->hget(LANraragi::Model::Dedup::CoverIndex::PAIR_META_KEY(), $pair);
                $redis_cfg->quit;
                return $self->render(status => 404, json => { error => 'Pair is no longer available' }) unless $exists;
                my $meta = eval { decode_json($raw // '{}') };
                return $self->render(status => 409, json => { error => 'Pair changed; reload the review queue' })
                    unless ref $meta eq 'HASH' && ($meta->{generation} // '') eq $generation;
            }
            my $delStatus = LANraragi::Model::Archive::delete_archive($id);

            $self->render(
                openapi => {
                    operation => "delete_archive",
                    id        => $id,
                    filename  => decode_utf8($delStatus),
                    success   => $delStatus eq "0" ? 0 : 1
                }
            );
        }
    );
}

sub update_metadata {
    my $self = shift->openapi->valid_input or return;
    my $id   = $self->stash('id');

    my $title   = $self->req->param('title');
    my $tags    = $self->req->param('tags');
    my $summary = $self->req->param('summary');

    return unless exec_with_lock(
        $self,
        "archive-write:$id",
        "update_metadata",
        $id,
        sub {
            my $err = LANraragi::Model::Archive::update_metadata( $id, $title, $tags, $summary );

            if ( $err eq "" ) {
                my $title          = LANraragi::Model::Archive::get_title($id);
                my $successMessage = "Updated metadata for \"$title\"!";

                render_api_response( $self, "update_metadata", undef, $successMessage );
            } else {
                render_api_response( $self, "update_metadata", $err );
            }
        }
    );
}

sub add_toc {
    my $self = shift->openapi->valid_input or return;
    my $id   = $self->stash('id');

    my $page  = $self->req->param('page');
    my $title = $self->req->param('title');

    unless ( defined $page && defined $title ) {
        return render_api_response( $self, "add_toc", "Missing page and/or title." );
    }

    return unless exec_with_lock(
        $self,
        "archive-write:$id",
        "add_toc",
        $id,
        sub {
            my $res = LANraragi::Model::Archive::add_toc_entry( $id, $page, $title );

            if ( $res eq "" ) {
                render_api_response( $self, "add_toc", undef, "Added ToC entry for page $page." );
            } else {
                render_api_response( $self, "add_toc", $res );
            }
        }
    );

}

sub remove_toc {
    my $self = shift->openapi->valid_input or return;
    my $id   = $self->stash('id');

    my $page = $self->req->param('page');

    unless ( defined $page ) {
        return render_api_response( $self, "remove_toc", "Please specify a page to remove" );
    }

    return unless exec_with_lock(
        $self,
        "archive-write:$id",
        "remove_toc",
        $id,
        sub {
            my $res = LANraragi::Model::Archive::remove_toc_entry( $id, $page );

            if ( $res eq "" ) {
                render_api_response( $self, "remove_toc", undef, "Removed ToC entry for page $page." );
            } else {
                render_api_response( $self, "remove_toc", $res );
            }
        }
    );
}

sub update_progress {
    my $self = shift->openapi->valid_input or return;
    my $id   = $self->stash('id');

    # Enforce authentication if authprogress is enabled
    if ( LANraragi::Model::Config->enable_authprogress ) {
        unless ( is_logged_in_api($self) ) {
            return $self->render(
                openapi => {
                    operation => "update_progress",
                    error     => "This operation requires authentication.",
                    success   => 0
                },
                status => 401
            );
        }
    }

    my $page = $self->stash('page') || 0;
    # Undocumented parameter to force progress update.
    my $force = $self->req->param('force') || 0;

    if ( LANraragi::Model::Config->enable_localprogress && !LANraragi::Model::Config->enable_authprogress ) {
        return render_api_response( $self, "update_progress", "Server-side Progress Tracking is disabled on this instance." );
    }

    return unless exec_with_lock(
        $self,
        "archive-write:$id",
        "update_progress",
        $id,
        sub {
            my $redis = $self->LRR_CONF->get_redis;
            my $pagecount = $redis->hget( $id, "pagecount" );
            if ( $redis->sismember('LRR_DELETING', $id) || !$redis->exists($id) || (!$pagecount && !$force) ) {
                $redis->quit();
                return render_api_response( $self, "update_progress", "Archive doesn't have a total page count recorded yet." );
            }
            unless ( $force || ( looks_like_number($page) && $page >= 0 && $page <= $pagecount ) ) {
                $redis->quit();
                return render_api_response( $self, "update_progress", "Invalid progress value." );
            }

            my $time = time();
            # The archive may also be retired by a model caller outside this API lock.
            my $committed = evalsha_cached( $redis, 'archive_progress_commit', <<'LUA', $id, $pagecount // '', $force ? 1 : 0, $page, $time );
if redis.call('EXISTS', ARGV[1]) == 0 or redis.call('SISMEMBER', 'LRR_DELETING', ARGV[1]) == 1 then return 0 end
if ARGV[3] == '0' and redis.call('HGET', ARGV[1], 'pagecount') ~= ARGV[2] then return 0 end
redis.call('HSET', ARGV[1], 'progress', ARGV[4], 'lastreadtime', ARGV[5])
return 1
LUA
            $redis->quit();
            if (!$committed) {
                return render_api_response( $self, "update_progress", "Archive changed while saving progress." );
            }

            my $redis_cfg = $self->LRR_CONF->get_redis_config;
            # Update total pages read statistic
            $redis_cfg->incr("LRR_TOTALPAGESTAT");
            $redis_cfg->quit();

            $self->render(
                openapi => {
                    operation    => "update_progress",
                    id           => $id,
                    page         => $page,
                    lastreadtime => $time,
                    success      => 1
                }
            );
        }
    );
}

sub update_spreadstart {
    my $self  = shift->openapi->valid_input or return;
    my $id    = $self->stash('id');
    my $value = $self->req->param('value') || "";

    $value = "pair2" if $value eq "none" || $value eq "always";
    $value = "auto" if $value eq "pair3";

    unless ( $value eq "auto" || $value eq "pair2" ) {
        render_api_response( $self, "update_spreadstart", "Invalid spreadstart value." );
        return;
    }

    return unless exec_with_lock(
        $self,
        "archive-write:$id",
        "update_spreadstart",
        $id,
        sub {
            my $redis = $self->LRR_CONF->get_redis;
            $redis->hset( $id, "spreadstart", $value );
            $redis->quit();

            $self->render(
                openapi => {
                    operation   => "update_spreadstart",
                    id          => $id,
                    spreadstart => $value,
                    success     => 1
                }
            );
        }
    );
}

sub update_firstspreadstart {
    my $self  = shift->openapi->valid_input or return;
    my $id    = $self->stash('id');
    my $value = $self->req->param('value') // "";

    unless ( $value eq "2" || $value eq "4" ) {
        render_api_response( $self, "update_firstspreadstart", "Invalid firstspreadstart value." );
        return;
    }

    return unless exec_with_lock(
        $self,
        "archive-write:$id",
        "update_firstspreadstart",
        $id,
        sub {
            my $redis  = $self->LRR_CONF->get_redis;
            my $stored = store_user_first_spread_start( $redis, $id, $value );
            $redis->quit();

            $self->render(
                openapi => {
                    operation        => "update_firstspreadstart",
                    id               => $id,
                    firstspreadstart => $stored,
                    reason           => "user_slide",
                    success          => 1
                }
            );
        }
    );
}

1;

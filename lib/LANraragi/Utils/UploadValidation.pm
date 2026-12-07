package LANraragi::Utils::UploadValidation;

use v5.36;
use strict;
use warnings;
use Archive::Zip qw(AZ_OK);
use Digest::SHA qw(sha256_hex);
use Encode qw(encode decode FB_CROAK LEAVE_SRC);
use File::Temp;
use File::Spec;
use Mojo::JSON qw(encode_json decode_json);
use POSIX qw(WNOHANG);
use Storable qw(nstore retrieve);
use Time::HiRes qw(time sleep);
use LANraragi::Model::Dedup::ContentVerification ();
use LANraragi::Utils::Archive ();
use LANraragi::Utils::Generic qw(is_image);
use LANraragi::Utils::Path qw(open_path_or_die);
use LANraragi::Utils::Vips ();

use constant MAX_BYTES => 2_000_000_000;
use constant MAX_ENTRIES => 10_000;
use constant MAX_IMAGE_BYTES => 50_000_000;
use constant MAX_PIXELS => 24_000_000;
use constant MAX_SECONDS => 120;
use constant MAX_JSON_BYTES => 2_000_000;

sub reject ($code, $error) { die {code => $code, error => $error}; }

sub path_bytes ($name) {
    reject('validation_invalid', 'Page paths must be non-empty relative UTF-8 paths using slash separators.')
        if ref($name) || !defined($name) || !length($name) || $name =~ /[\\\x00-\x1f\x7f]/
        || $name =~ m{\A/|(?:\A|/)(?:\.|\.\.)(?:/|\z)|//|/\z|\A[A-Za-z]:};
    my $bytes = eval { encode('UTF-8', $name, FB_CROAK | LEAVE_SRC) };
    reject('validation_invalid', 'Page path is not valid UTF-8 or is too long.')
        if $@ || !defined($bytes) || length($bytes) > 4096;
    return $bytes;
}

sub parse_request ($raw) {
    reject('validation_limit_exceeded', 'Validation JSON exceeds its byte limit.')
        if length(encode('UTF-8', $raw)) > MAX_JSON_BYTES;
    my $request = eval { decode_json(encode('UTF-8', $raw, FB_CROAK | LEAVE_SRC)) };
    reject('validation_invalid', 'archive_validation must be a versioned JSON object.')
        if $@ || ref($request) ne 'HASH';
    reject('unsupported_validation_version', 'Only archive_validation version 1 is supported.')
        unless defined($request->{version}) && !ref($request->{version}) && $request->{version} eq '1';
    my $count = $request->{expected_pagecount};
    reject('validation_invalid', 'expected_pagecount must be an integer between 1 and 10000 matching pages.')
        unless defined($count) && !ref($count) && $count =~ /\A[1-9][0-9]*\z/
        && $count <= MAX_ENTRIES && ref($request->{pages}) eq 'ARRAY' && @{$request->{pages}} == $count;
    my (%names, $total);
    my @pages;
    for my $page (@{$request->{pages}}) {
        reject('validation_invalid', 'Every page requires path, positive size and lowercase SHA-256.')
            unless ref($page) eq 'HASH' && defined($page->{size}) && !ref($page->{size})
            && $page->{size} =~ /\A[1-9][0-9]*\z/ && $page->{size} <= MAX_IMAGE_BYTES
            && defined($page->{sha256}) && !ref($page->{sha256}) && $page->{sha256} =~ /\A[0-9a-f]{64}\z/;
        my $name = path_bytes($page->{path});
        reject('validation_invalid', 'Manifest page paths must be unique image filenames.')
            if $names{$name}++ || !is_image($page->{path});
        $total += $page->{size};
        reject('validation_limit_exceeded', 'Manifest exceeds total uncompressed byte limit.') if $total > MAX_BYTES;
        push @pages, {path => $name, size => 0 + $page->{size}, sha256 => $page->{sha256}};
    }
    @pages = sort {$a->{path} cmp $b->{path}} @pages;
    my $canonical = "lrr-upload-manifest-v1\n$count\n" . join('', map {
        unpack('H*', $_->{path}) . "\t$_->{size}\t$_->{sha256}\n"
    } @pages);
    return {expected_pagecount => 0 + $count, pages => \@pages, manifest_sha256 => sha256_hex($canonical)};
}

sub full_sha256 ($path) {
    open_path_or_die(my $handle, '<:raw', $path);
    my $sha = Digest::SHA->new(256);
    $sha->addfile($handle);
    close $handle;
    return $sha->hexdigest;
}

sub _verify ($path, $request) {
    reject('validation_limit_exceeded', 'Compressed archive exceeds byte limit.') if -s $path > MAX_BYTES;
    # Require a complete classic single-disk ZIP directory before libarchive's
    # streaming scan. This v1 profile deliberately excludes ZIP64/multipart ZIP.
    open_path_or_die(my $handle, '<:raw', $path);
    my $size = -s $handle;
    my $tail_size = $size < 65557 ? $size : 65557;
    seek($handle, -$tail_size, 2) or reject('archive_invalid', 'Cannot read ZIP directory.');
    read($handle, my $tail, $tail_size) == $tail_size or reject('archive_invalid', 'Cannot read ZIP directory.');
    close $handle;
    my $end = rindex($tail, "PK\x05\x06");
    # Comments can themselves contain the EOCD signature. Find an actual
    # record whose declared comment consumes the remainder of the file.
    while ($end >= 0) {
        last if length($tail) - $end >= 22
            && length($tail) - $end == 22 + unpack('v', substr($tail, $end + 20, 2));
        $end = $end > 0 ? rindex($tail, "PK\x05\x06", $end - 1) : -1;
    }
    reject('archive_invalid', 'ZIP end directory is missing or truncated.') if $end < 0 || length($tail) - $end < 22;
    my ($disk, $dir_disk, $disk_count, $count, $dir_size, $dir_offset, $comment) =
        unpack('vvvvVVv', substr($tail, $end + 4, 18));
    reject('archive_invalid', 'ZIP directory length or offset is inconsistent.')
        unless length($tail) - $end == 22 + $comment && $dir_offset + $dir_size == $size - $tail_size + $end;
    reject('unsupported_container', 'Validation v1 requires a classic single-disk ZIP/CBZ.')
        if $disk || $dir_disk || $count != $disk_count || $count == 65535 || $dir_offset == 0xffffffff;
    reject('validation_limit_exceeded', 'Archive has too many entries.') if $count > MAX_ENTRIES;
    my $zip = Archive::Zip->new;
    reject('archive_invalid', 'ZIP directory cannot be read.') unless $zip->read($path) == AZ_OK;
    my @members = $zip->members;
    reject('archive_invalid', 'ZIP directory entry count differs.') unless @members == $count;
    my (%central, $total);
    for my $member (@members) {
        my $raw_name = $member->fileName;
        my $name = utf8::is_utf8($raw_name) ? $raw_name : eval {decode('UTF-8', $raw_name, FB_CROAK | LEAVE_SRC)};
        reject('archive_invalid', 'ZIP entry names must be valid UTF-8.') if $@ || !defined($name);
        if ($member->isDirectory) {
            reject('archive_invalid', 'ZIP directories must be empty.') if $member->uncompressedSize;
            next;
        }
        my $bytes = path_bytes($name);
        reject('archive_invalid', 'Duplicate or encrypted ZIP entry.') if exists($central{$bytes}) || $member->isEncrypted;
        $total += $member->uncompressedSize;
        reject('validation_limit_exceeded', 'ZIP exceeds uncompressed byte limit.') if $total > MAX_BYTES;
        $central{$bytes} = {size => $member->uncompressedSize, crc32 => $member->crc32};
    }
    my $manifest = LANraragi::Model::Dedup::ContentVerification::image_manifest($path, {
        consume_all => 1, bytes => MAX_BYTES, entries => MAX_ENTRIES, seconds => MAX_SECONDS,
        image_bytes => MAX_IMAGE_BYTES, validate_image => sub ($body) {
            my $info = eval { LANraragi::Utils::Archive::detect_cbw_image($body) };
            reject('image_invalid', 'An image entry does not contain supported raster bytes.') if $@ || !$info;
            reject('validation_limit_exceeded', 'An image exceeds decoded pixel limit.')
                if $info->{width} * $info->{height} > MAX_PIXELS;
            eval { LANraragi::Utils::Vips::validate_raster_buffer($body); 1 }
                or reject('image_invalid', 'An image entry could not be fully decoded.');
        }
    });
    my %expected = map {$_->{path} => $_} @{$request->{pages}};
    for my $entry (@{$manifest->{entries}}) {
        my $name = $entry->{path};
        $name = encode('UTF-8', $name, FB_CROAK | LEAVE_SRC) if utf8::is_utf8($name);
        my $directory = delete $central{$name};
        reject('archive_invalid', 'ZIP entry size or CRC differs from its directory.')
            unless $directory && $directory->{size} == $entry->{size} && $directory->{crc32} == $entry->{crc32};
        next unless is_image($name);
        my $page = delete $expected{$name};
        reject('manifest_mismatch', 'Image names, sizes or SHA-256 differ from the requested manifest.')
            unless $page && $page->{size} == $entry->{size} && $page->{sha256} eq $entry->{sha256};
    }
    reject('archive_invalid', 'ZIP directory contains unread entries.') if keys %central;
    reject('manifest_mismatch', 'Image page count or manifest entries differ.')
        if keys(%expected) || $manifest->{pages} != $request->{expected_pagecount};
    my $full_hash = full_sha256($path);
    reject('archive_invalid', 'Staged archive changed during validation.')
        unless LANraragi::Model::Dedup::ContentVerification::file_stamp($path) eq $manifest->{stamp};
    return {pagecount => $manifest->{pages}, validation => {
        version => 1, status => 'passed', manifest_sha256 => $request->{manifest_sha256}
    }, _full_sha256 => $full_hash, _stamp => $manifest->{stamp}};
}

# Decoder/decompressor calls run in a disposable process with a hard deadline;
# an alarm in the web worker cannot reliably interrupt a blocked native loader.
sub verify_staged ($path, $request) {
    my $result_file = File::Temp->new(UNLINK => 1);
    my $request_file = File::Temp->new(UNLINK => 1);
    nstore($request, "$request_file");
    my $pid = fork;
    reject('validation_unavailable', 'Cannot start upload validation worker.') unless defined $pid;
    if (!$pid) {
        open STDERR, '>', File::Spec->devnull;
        # Start a fresh interpreter: libvips thread pools inherited across fork
        # can deadlock after the web worker has already generated thumbnails.
        exec {$^X} $^X, (map {('-I', $_)} grep {!ref($_)} @INC),
            '-MLANraragi::Utils::UploadValidation', '-e',
            'LANraragi::Utils::UploadValidation::worker(@ARGV)', $path, "$request_file", "$result_file"
                or POSIX::_exit(1);
    }
    my $deadline = time() + MAX_SECONDS;
    while (waitpid($pid, WNOHANG) == 0) {
        if (time() > $deadline) {
            kill 9, $pid;
            waitpid($pid, 0);
            reject('validation_limit_exceeded', 'Upload validation exceeded its time limit.');
        }
        sleep 0.05;
    }
    seek($result_file, 0, 0);
    my $json = do {local $/; <$result_file>};
    my $result = eval {decode_json($json // '')};
    reject('validation_unavailable', 'Upload validation worker failed.') if $@ || ref($result) ne 'HASH';
    reject($result->{code}, $result->{error}) if $result->{code};
    return $result;
}

sub worker ($path, $request_path, $result_path) {
    my $result = eval {_verify($path, retrieve($request_path))};
    if (!$result) {
        my $error = $@;
        $result = ref($error) eq 'HASH' ? $error : {code => 'archive_invalid', error => 'Archive contents could not be validated.'};
    }
    open_path_or_die(my $handle, '>:raw', $result_path);
    print {$handle} encode_json($result);
    close $handle;
}

1;

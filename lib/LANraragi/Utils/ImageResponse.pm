package LANraragi::Utils::ImageResponse;

use strict;
use warnings;
use utf8;
use Digest::SHA qw(sha256_hex);

use Exporter 'import';
our @EXPORT_OK = qw(render_thumbnail_placeholder render_thumbnail_file);

sub render_thumbnail_file {
    my ($controller, $path, $mime) = @_;
    open my $fh, '<:raw', $path or die "Cannot read thumbnail: $!\n";
    local $/;
    my $data = <$fh>;
    close $fh or die "Cannot close thumbnail: $!\n";
    die "Thumbnail is empty.\n" unless defined($data) && length($data);
    my $etag = '"' . sha256_hex($data) . '"';
    $controller->res->headers->cache_control('private, no-cache');
    $controller->res->headers->etag($etag);
    $controller->res->headers->header('Vary', 'Accept');
    return $controller->rendered(304) if ($controller->req->headers->if_none_match // '') eq $etag;
    return $controller->render_file(data => $data, content_disposition => 'inline', content_type => $mime);
}

sub render_thumbnail_placeholder {
    my ($controller) = @_;

    $controller->res->headers->cache_control('no-store');
    $controller->render_file(
        filepath            => "./public/img/noThumb.png",
        content_disposition => "inline",
        content_type        => "image/png"
    );
}

1;

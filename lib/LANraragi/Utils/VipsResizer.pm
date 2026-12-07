package LANraragi::Utils::VipsResizer;

use v5.36;

use strict;
use warnings;
use utf8;

use LANraragi::Utils::Vips;
use LANraragi::Utils::Logging qw(get_logger);

sub new {
    my $class = shift;

    my $self = { logger => get_logger( "VIPS", "lanraragi" ), };
    LANraragi::Utils::Vips::init("LANraragi");

    return bless $self, $class;
}

sub resize_page ( $self, $content, $quality, $format ) {
    $self->{logger}->trace("Resizing page");
    my $img = LANraragi::Utils::Vips::resize_to_width( $content, 1064 );

    # Set format to jpeg and quality
    my $buffer = LANraragi::Utils::Vips::write_to_buffer( $img, ".$format", $quality );
    LANraragi::Utils::Vips::unref_image($img);
    return $buffer;
}

# Display widths are bounded API buckets; limit pixels as well as width for
# exceptionally tall pages. Never enlarge a small source.
sub resize_display ($self, $content, $quality, $size) {
    my $probe = LANraragi::Utils::Vips::new_from_buffer($content);
    my $width = LANraragi::Utils::Vips::width($probe);
    my $height = LANraragi::Utils::Vips::height($probe);
    LANraragi::Utils::Vips::unref_image($probe);
    return $content if $width <= $size && $width * $height <= 16_000_000;
    my $ratio = $size / $width;
    $ratio = 1 if $ratio > 1;
    my $pixel_ratio = sqrt(16_000_000 / ($width * $height));
    $ratio = $pixel_ratio if $pixel_ratio < $ratio;
    my $img = LANraragi::Utils::Vips::fit_resize($content, int($width * $ratio) || 1, int($height * $ratio) || 1);
    my $buffer = eval { LANraragi::Utils::Vips::write_to_buffer($img, '.jpg', $quality) };
    my $error = $@;
    LANraragi::Utils::Vips::unref_image($img);
    die $error if $error;
    return $buffer;
}

sub resize_thumbnail ( $self, $content, $quality, $use_hq, $format ) {
    $self->{logger}->trace("VIPS: Resizing page");
    my $img = LANraragi::Utils::Vips::fit_resize( $content, 500, 1000 );

    my $buffer = LANraragi::Utils::Vips::write_to_buffer( $img, ".$format", $quality );
    LANraragi::Utils::Vips::unref_image($img);
    return $buffer;
}

1;

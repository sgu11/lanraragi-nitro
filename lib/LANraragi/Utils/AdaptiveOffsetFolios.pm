package LANraragi::Utils::AdaptiveOffsetFolios;

use v5.36;
use strict;
use warnings;
use FFI::CheckLib qw(find_lib_or_die);
use FFI::Platypus;
use FFI::Platypus::Buffer qw(scalar_to_buffer);
use LANraragi::Utils::Vips;

sub new ($class) {
    my $ffi = FFI::Platypus->new(api => 2, lib => find_lib_or_die(lib => 'tesseract'));
    my $api = $ffi->function('TessBaseAPICreate', [] => 'opaque')->call;
    my $self = bless {ffi => $ffi, api => $api}, $class;
    die "folio_ocr_init\n" unless $api &&
      $ffi->function('TessBaseAPIInit3', [qw(opaque string string)] => 'int')->call($api, undef, 'eng') == 0;
    $ffi->function('TessBaseAPISetPageSegMode', [qw(opaque int)] => 'void')->call($api, 11);
    return $self;
}

sub DESTROY ($self) {
    $self->{ffi}->function('TessBaseAPIDelete', ['opaque'] => 'void')->call($self->{api}) if $self->{api};
}

sub read_page ($self, $source, $width, $height) {
    my $band_width = int($width * .25);
    my $band_height = int($height * .10);
    return [] if $width > $height || $band_width < 32 || $band_height < 30 || $band_width * $band_height > 1_200_000;
    my $top = $height - $band_height;
    my @numbers;
    for my $left (0, $width - $band_width) {
        my ($crop, $gray, $uchar, $pixels, $bands);
        my $ok = eval {
            $crop = LANraragi::Utils::Vips::extract_area($source, $left, $top, $band_width, $band_height);
            die "folio_ocr_colourspace\n" if LANraragi::Utils::Vips::vips_colourspace(
                $crop, \$gray, LANraragi::Utils::Vips::VIPS_INTERPRETATION_B_W(), undef);
            die "folio_ocr_cast\n" if LANraragi::Utils::Vips::vips_cast(
                $gray, \$uchar, LANraragi::Utils::Vips::VIPS_FORMAT_UCHAR(), undef);
            $bands = LANraragi::Utils::Vips::bands($uchar);
            ($pixels) = LANraragi::Utils::Vips::read_pixels($uchar);
            1;
        };
        LANraragi::Utils::Vips::unref_image($crop);
        LANraragi::Utils::Vips::unref_image($gray);
        LANraragi::Utils::Vips::unref_image($uchar);
        die "folio_ocr_decode\n" unless $ok;
        next unless $bands == 1 || $bands == 2;
        # Grayscale plus alpha. Composite transparent pixels onto paper.
        if ($bands == 2) {
            my @bytes = unpack('C*', $pixels);
            $pixels = pack('C*', map { int(255 - (255 - $bytes[$_ * 2]) * $bytes[$_ * 2 + 1] / 255) } 0 .. $band_width * $band_height - 1);
        }
        my $text = $self->_tsv($pixels, $band_width, $band_height);
        for my $row (split /\n/, $text) {
            my ($level, undef, undef, undef, undef, undef, $x, $y, $w, $h, $confidence, $text) = split /\t/, $row, 12;
            next unless defined $text && $level eq '5' && $text =~ /\A[0-9]{1,4}\z/ && $confidence >= 65;
            next unless $w > 0 && $h >= 6 && $x >= 0 && $y >= 0 && $x + $w <= $band_width && $y + $h <= $band_height;
            push @numbers, {value => 0 + $text, x => ($left + $x + $w / 2) / $width,
                y => ($top + $y + $h / 2) / $height, height => $h / $height};
        }
    }
    return @numbers <= 8 ? \@numbers : [];
}

sub _tsv ($self, $pixels, $width, $height) {
    my ($ffi, $api) = @{$self}{qw(ffi api)};
    my ($pointer, $length) = scalar_to_buffer($pixels);
    die "folio_ocr_pixels\n" unless $length == $width * $height;
    $ffi->function('TessBaseAPISetImage', [qw(opaque opaque int int int int)] => 'void')->call($api, $pointer, $width, $height, 1, $width);
    my $text_pointer = $ffi->function('TessBaseAPIGetTsvText', [qw(opaque int)] => 'opaque')->call($api, 0);
    my $text = $text_pointer ? $ffi->cast('opaque' => 'string', $text_pointer) : '';
    $ffi->function('TessDeleteText', ['opaque'] => 'void')->call($text_pointer) if $text_pointer;
    $ffi->function('TessBaseAPIClear', ['opaque'] => 'void')->call($api);
    return $text;
}

1;

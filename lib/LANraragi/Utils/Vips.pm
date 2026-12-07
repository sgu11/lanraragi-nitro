package LANraragi::Utils::Vips;


use v5.36;

use strict;
use warnings;

use Config;

use FFI::Platypus;
use FFI::Platypus::Buffer qw( buffer_to_scalar );
use FFI::CheckLib qw( find_lib );

use constant IS_UNIX => ( $Config{osname} ne 'MSWin32' );

our $VIPS_LOADED = 0;
my $vips_ffi = undef;
my $glib_ffi = undef;
my $gobject_ffi = undef;

if (IS_UNIX) {
    my @vips_libs = find_lib(lib => [ 'vips', 'vips-42' ]);
    my $lib_path;

    if (@vips_libs) {
        $VIPS_LOADED = 1;
        $lib_path = $vips_libs[0];
    }
    else {
        warn "Could not find libvips. Some functions will not be available.\n";
        $lib_path = undef;
    }

    # The required glib/gobject stuff seems to be bundled with libvips
    $vips_ffi = FFI::Platypus->new(
        api => 2,
        lib => $lib_path,
    );
    $glib_ffi = $vips_ffi;
    $gobject_ffi = $vips_ffi;
} else {
    $vips_ffi = FFI::Platypus->new(
        api => 2,
        lib => find_lib( lib => [ 'vips', 'vips-42' ] ),
    );

    $gobject_ffi = FFI::Platypus->new(
        api => 2,
        lib => find_lib( lib => [ 'gobject' ] ),
    );

    $glib_ffi = FFI::Platypus->new(
        api => 2,
        lib => find_lib( lib => [ 'glib' ] ),
    );
    $VIPS_LOADED = 1;
}

if ($VIPS_LOADED) {
    # Define custom types
    $vips_ffi->type('opaque' => 'VipsImage');
    $gobject_ffi->type('opaque' => 'GObject');

    # Attach libvips functions
    $vips_ffi->attach( vips_init => ['string'] => 'int' );
    $vips_ffi->attach( vips_error_buffer => [] => 'string' );
    $vips_ffi->attach( vips_error_clear => [] => 'void' );
    $vips_ffi->attach( vips_cache_set_max => ['int'] => 'void' );;
    $vips_ffi->attach( vips_image_new_from_file => ['string'] => ['opaque'] => 'VipsImage' );
    $vips_ffi->attach( vips_resize => ['VipsImage', 'VipsImage*', 'double'] => ['opaque'] => 'int' );
    $vips_ffi->attach( vips_jpegsave => ['VipsImage', 'string'] => ['opaque'] => 'int' );
    $vips_ffi->attach( vips_image_write_to_buffer => ['VipsImage', 'string', 'opaque*', 'size_t*'] => ['string', 'int', 'opaque'] => 'int' );
    $gobject_ffi->attach( g_object_unref => ['GObject'] => 'void' );
    $glib_ffi->attach( g_free => ['opaque'] => 'void' );
    $vips_ffi->attach( vips_image_new_from_buffer => ['string', 'size_t', 'string'] => ['opaque'] => 'VipsImage' );
    $vips_ffi->attach( vips_image_get_width => ['VipsImage'] => 'int' );
    $vips_ffi->attach( vips_image_get_height => ['VipsImage'] => 'int' );
    $vips_ffi->attach( vips_image_get_bands => ['VipsImage'] => 'int' );
    $vips_ffi->attach( vips_image_get_n_pages => ['VipsImage'] => 'int' );
    $vips_ffi->attach( vips_black => ['VipsImage*', 'int', 'int'] => ['opaque'] => 'int' );
    $vips_ffi->attach( vips_crop => ['VipsImage', 'VipsImage*', 'int', 'int', 'int', 'int'] => ['opaque'] => 'int' );
    $vips_ffi->attach( vips_colourspace => ['VipsImage', 'VipsImage*', 'int'] => ['opaque'] => 'int' );
    $vips_ffi->attach( vips_pngsave => ['VipsImage', 'string'] => ['opaque'] => 'int' );
    $vips_ffi->attach( vips_thumbnail_buffer => ['string', 'size_t', 'VipsImage*', 'int'] => ['string', 'int', 'string', 'int', 'opaque'] => 'int' );
    $vips_ffi->attach( vips_image_write_to_memory => ['VipsImage', 'size_t*'] => 'opaque' );
    $vips_ffi->attach( vips_cast => ['VipsImage', 'VipsImage*', 'int'] => ['opaque'] => 'int' );
    $vips_ffi->attach( vips_embed => ['VipsImage', 'VipsImage*', 'int', 'int', 'int', 'int'] => ['opaque'] => 'int' );
    $vips_ffi->attach( vips_extract_area => ['VipsImage', 'VipsImage*', 'int', 'int', 'int', 'int'] => ['opaque'] => 'int' );
    $vips_ffi->attach( vips_find_trim => ['VipsImage', 'int*', 'int*', 'int*', 'int*'] => ['string', 'double', 'opaque'] => 'int' );
} else {
    # Dummy functions if libvips is not loaded
    *vips_init = sub { die "libvips is not loaded. Cannot call vips_init." };
    *vips_error_buffer = sub { die "libvips is not loaded. Cannot call vips_error_buffer." };
    *vips_error_clear = sub { die "libvips is not loaded. Cannot call vips_error_clear." };
    *vips_cache_set_max = sub { die "libvips is not loaded. Cannot call vips_cache_set_max." };
    *vips_image_new_from_file = sub { die "libvips is not loaded. Cannot call vips_image_new_from_file." };
    *vips_jpegsave = sub { die "libvips is not loaded. Cannot call vips_jpegsave." };
    *vips_image_write_to_buffer = sub { die "libvips is not loaded. Cannot call vips_image_write_to_buffer." };
    *g_object_unref = sub { die "libvips is not loaded. Cannot call g_object_unref." };
    *g_free = sub { die "libvips is not loaded. Cannot call g_free." };
    *vips_image_new_from_buffer = sub { die "libvips is not loaded. Cannot call vips_image_new_from_buffer." };
    *vips_image_get_width = sub { die "libvips is not loaded. Cannot call vips_image_get_width." };
    *vips_image_get_height = sub { die "libvips is not loaded. Cannot call vips_image_get_height." };
    *vips_image_get_bands = sub { die "libvips is not loaded. Cannot call vips_image_get_bands." };
    *vips_image_get_n_pages = sub { die "libvips is not loaded. Cannot call vips_image_get_n_pages." };
    *vips_black = sub { die "libvips is not loaded. Cannot call vips_black." };
    *vips_crop = sub { die "libvips is not loaded. Cannot call vips_crop." };
    *vips_colourspace = sub { die "libvips is not loaded. Cannot call vips_colourspace." };
    *vips_pngsave = sub { die "libvips is not loaded. Cannot call vips_pngsave." };
    *vips_thumbnail_buffer = sub { die "libvips is not loaded. Cannot call vips_thumbnail_buffer." };
    *vips_image_write_to_memory = sub { die "libvips is not loaded. Cannot call vips_image_write_to_memory." };
    *vips_cast = sub { die "libvips is not loaded. Cannot call vips_cast." };
    *vips_embed = sub { die "libvips is not loaded. Cannot call vips_embed." };
    *vips_extract_area = sub { die "libvips is not loaded. Cannot call vips_extract_area." };
    *vips_find_trim = sub { die "libvips is not loaded. Cannot call vips_find_trim." };
    *vips_resize = sub { die "libvips is not loaded. Cannot call vips_resize." };
}

# Define VipsInterpretation enum values.
# Keep these in sync with vips/image.h; the values are ABI constants.
use constant VIPS_INTERPRETATION_B_W => 1;  # VIPS_INTERPRETATION_B_W
use constant VIPS_INTERPRETATION_RGB => 17; # VIPS_INTERPRETATION_RGB
use constant VIPS_INTERPRETATION_sRGB => 22; # VIPS_INTERPRETATION_sRGB
use constant VIPS_INTERPRETATION_GREY16 => 26; # VIPS_INTERPRETATION_GREY16
use constant VIPS_SIZE_FORCE => 3; # VIPS_SIZE_FORCE
use constant VIPS_FORMAT_UCHAR => 0; # VIPS_FORMAT_UCHAR
use constant VIPS_ALIGN_CENTRE => 0; # VIPS_ALIGN_CENTRE
use constant VIPS_INTERESTING_CENTRE => 1;

my $initialized = 0;

sub init ($program_name) {
    if (!$VIPS_LOADED) {
        warn "libvips is not loaded. Cannot initialize Vips.\n";
        return 0; # Indicate failure
    }
    if (!$initialized) {
        my $ret = vips_init($program_name);
        die "Error initializing libvips: ".fetch_and_clear_error() if $ret != 0;
        $initialized = 1;
        vips_cache_set_max(0); # Disable cache
    }
    return 1;
}

sub fetch_and_clear_error() {
    my $error = error_buffer();
    clear_error();
    return $error;
}

sub error_buffer () {
    return vips_error_buffer();
}

sub clear_error () {
    vips_error_clear();
}

sub new_from_file ($filename) {
    my $image = vips_image_new_from_file($filename, undef);
    die "Error creating image from file: ".fetch_and_clear_error() if !$image;
    return $image;
}

sub pdfload_page_dpi ($filename, $page, $dpi) {
    my $func = $vips_ffi->function( vips_pdfload => ['string', 'VipsImage*'] => ['string', 'int', 'string', 'double', 'opaque'] => 'int' );
    my $image;
    my $ret = $func->call($filename, \$image, "page", $page, "dpi", $dpi, undef);
    die "Error creating image from file, page, dpi: ".fetch_and_clear_error() if $ret != 0;
    return $image;
}

sub new_from_buffer ($buffer) {
    my $image = vips_image_new_from_buffer($buffer, length($buffer), "", undef);
    die "Error creating image from buffer: ".fetch_and_clear_error() if !$image;
    return $image;
}

# Opt-in upload validation must fail on damaged raster bytes, including loader
# warnings. Existing reader/thumbnail decoding keeps its compatibility policy.
sub validate_raster_buffer ($buffer) {
    init('LANraragi');
    my $loader = $vips_ffi->function('vips_image_new_from_buffer',
        ['string', 'size_t', 'string'] => ['string', 'int', 'opaque'] => 'VipsImage');
    my $image;
    my $ok = eval {
        $image = $loader->call($buffer, length($buffer), '', 'fail_on', 3, undef);
        die "Raster loader failed\n" unless $image;
        # Force the entire raster, rather than accepting header-only dimensions.
        read_pixels($image);
        1;
    };
    unref_image($image) if $image;
    fetch_and_clear_error();
    die "Raster could not be decoded\n" unless $ok;
    return 1;
}

sub width ($image) {
    return vips_image_get_width($image);
}

sub height ($image) {
    return vips_image_get_height($image);
}

sub bands ($image) {
    return vips_image_get_bands($image);
}

# Returns the number of pages, useful for PDFs
sub get_n_pages ($image) {
    return vips_image_get_n_pages($image);
}

sub black ($width, $height) {
    my $out;
    my $ret = vips_black(\$out, $width, $height, undef);
    die "Error creating black image: ".fetch_and_clear_error() if $ret != 0;
    return $out;
}

# Resize the image in $buffer, ignoring aspect ratio
sub stretch_resize($buffer, $target_width, $target_height) {
    my $out;
    my $stretchRet = vips_thumbnail_buffer($buffer, length($buffer), \$out, $target_width, "height", int($target_height), "size", VIPS_SIZE_FORCE, undef);
    die "Error stretching image: ".fetch_and_clear_error if ($stretchRet != 0);
    return $out;
}

# Resize the image in $buffer, respecting aspect ratio and not cropping
sub fit_resize($buffer, $target_width, $target_height) {
    my $out;
    my $fitRet = vips_thumbnail_buffer($buffer, length($buffer), \$out, $target_width, "height", int($target_height), undef);
    die "Error resizing image for fit: ".fetch_and_clear_error() if ($fitRet != 0);
    return $out;
}

# Resize the image, respecting aspect ratio and cropping if needed (focus on center)
sub cover_resize($buffer, $target_width, $target_height) {
    my $out;
    my $func = $vips_ffi->function( 'vips_thumbnail_buffer' => ['string', 'size_t', 'VipsImage*', 'int'] => ['string', 'int', 'string', 'int', 'opaque'] => 'int' );

    my $ret = $func->call($buffer, length($buffer), \$out, $target_width, 'height', $target_height, 'crop', VIPS_INTERESTING_CENTRE, undef);
    die "Error resizing image to width: ".fetch_and_clear_error() if ($ret != 0);
    return $out;
}

# Resize the image, respecting aspect ratio
sub resize_to_width($buffer, $target_width) {
    my $out;
    my $func = $vips_ffi->function( 'vips_thumbnail_buffer' => ['string', 'size_t', 'VipsImage*', 'int'] => ['opaque'] => 'int' );

    my $ret = $func->call($buffer, length($buffer), \$out, $target_width, undef);
    die "Error resizing image to width: ".fetch_and_clear_error() if ($ret != 0);
    return $out;
}

sub crop ($image, $left, $top, $width, $height) {
    my $out;
    my $ret = vips_crop($image, \$out, $left, $top, $width, $height, undef);
    die "Error cropping image: ".fetch_and_clear_error() if ($ret != 0);
    return $out;
}

sub grayscale ($image) {
    my $out;
    my $ret = vips_colourspace($image, \$out, VIPS_INTERPRETATION_GREY16, undef);
    die "Error converting to grayscale: ".fetch_and_clear_error() if ($ret != 0);
    return $out;
}

sub jpegsave ($image, $filename) {
    my $c_filename = "$filename\0";
    my $ret = vips_jpegsave($image, $c_filename, undef);
    die "Error saving JPEG: ".fetch_and_clear_error() if ($ret != 0);
    return 1;
}

sub pngsave ($image, $filename) {
    my $c_filename = "$filename\0";
    my $ret = vips_pngsave($image, $c_filename, undef);
    die "Error saving PNG: ".fetch_and_clear_error() if ($ret != 0);
    return 1;
}

sub write_to_buffer ($image, $format, $quality) {
    my $buf;
    my $len;
    my $ret;
    $ret = vips_image_write_to_buffer($image, $format, \$buf, \$len, "Q", $quality, undef);
    if ($ret == 0) {
        my $image_data = buffer_to_scalar($buf, $len);
        g_free($buf);
        return $image_data;
    } else {
        die "Error writing to buffer: ".fetch_and_clear_error();
    }
}

sub unref_image ($image) {
    if (defined $image) {
        g_object_unref($image);
    }
}

sub is_vips_loaded () {
    return $VIPS_LOADED;
}

# Embed $image in a black canvas of $width x $height at position ($x, $y).
sub embed ($image, $x, $y, $width, $height) {
    my $out;
    my $ret = vips_embed($image, \$out, $x, $y, $width, $height,
        "background", [0,0,0], "extend", "black", undef);
    die "Error embedding image: " . fetch_and_clear_error() if $ret != 0;
    return $out;
}

# Extract a rectangular area from $image.
sub extract_area ($image, $left, $top, $width, $height) {
    my $out;
    my $ret = vips_extract_area($image, \$out, $left, $top, $width, $height, undef);
    die "Error extracting area: " . fetch_and_clear_error() if $ret != 0;
    return $out;
}

sub find_trim ($image, $threshold = 10) {
    my ( $left, $top, $width, $height ) = ( 0, 0, 0, 0 );
    my $ret = vips_find_trim($image, \$left, \$top, \$width, \$height, "threshold", $threshold, undef);
    die "Error finding trim bounds: " . fetch_and_clear_error() if $ret != 0;
    return ( $left, $top, $width, $height );
}

# Read raw pixel bytes from a VipsImage. Returns ($bytes, $len).
sub read_pixels ($image) {
    my $size = 0;
    my $ptr  = vips_image_write_to_memory($image, \$size);
    die "Error reading pixels: " . fetch_and_clear_error() . "\n" unless $ptr;
    my $bytes = buffer_to_scalar($ptr, $size);
    g_free($ptr);
    return ($bytes, $size);
}

# Aspect-preserving resize to fit in $target_width x $target_height, then
# embed in a black canvas of exactly those dimensions. Returns a VipsImage.
sub fit_resize_to_exact ($buffer, $target_width, $target_height) {
    my $fitted = fit_resize($buffer, $target_width, $target_height);
    my $w = width($fitted);
    my $h = height($fitted);
    my $x = int(($target_width  - $w) / 2);
    my $y = int(($target_height - $h) / 2);
    my $padded = embed($fitted, $x, $y, $target_width, $target_height);
    unref_image($fitted);
    return $padded;
}

# Loads $image_path, force-resizes to 32x32, converts to single-channel uchar grayscale,
# and returns an arrayref of 1024 pixel values (row-major, 0..255). Used by the pHash pipeline.
sub extract_grayscale_32x32 ($image_path) {
    return extract_grayscale_resize($image_path, 32, 32);
}

# Loads $image_path, force-resizes to $w x $h, converts to single-channel uchar grayscale,
# and returns an arrayref of $w*$h pixel values (row-major, 0..255).
# Uses the same pipeline as extract_grayscale_32x32.
sub extract_grayscale_resize ($image_path, $w, $h) {
    open(my $fh, '<:raw', $image_path) or die "Can't open $image_path: $!\n";
    my $buffer = do { local $/; <$fh> };
    close $fh;

    my $resized = stretch_resize($buffer, $w, $h);

    my $grey;
    my $cs_ret = vips_colourspace($resized, \$grey, VIPS_INTERPRETATION_B_W, undef);
    unref_image($resized);
    die "Error converting to greyscale: " . fetch_and_clear_error() . "\n" if $cs_ret != 0;

    my $gray;
    my $cast_ret = vips_cast($grey, \$gray, VIPS_FORMAT_UCHAR, undef);
    unref_image($grey);
    die "Error casting to uchar: " . fetch_and_clear_error() . "\n" if $cast_ret != 0;

    my $size = 0;
    my $ptr  = vips_image_write_to_memory($gray, \$size);
    die "Error writing image to memory: " . fetch_and_clear_error() . "\n" unless $ptr;
    my $bands = vips_image_get_bands($gray);
    unref_image($gray);
    $bands = 3 if $bands < 1;   # guard

    my $expected = $w * $h * $bands;
    if ($size < $expected) {
        g_free($ptr);
        die "Unexpected pixel buffer size: $size (expected >= $expected)\n";
    }

    my $bytes = buffer_to_scalar($ptr, $expected);
    g_free($ptr);

    # vips_colourspace + cast produces 3-band interleaved data on this
    # libvips version. Deinterleave: extract the first channel.
    my @raw = unpack("C*", $bytes);
    my @pixels;
    for (my $i = 0; $i + $bands - 1 < @raw; $i += $bands) {
        push @pixels, $raw[$i];
    }
    return \@pixels;
}

1;

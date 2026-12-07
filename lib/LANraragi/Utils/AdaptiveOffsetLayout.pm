package LANraragi::Utils::AdaptiveOffsetLayout;

use v5.36;
use strict;
use warnings;
use List::Util qw(max min sum);
use MIME::Base64 qw(encode_base64);

# Only bounded features from the decoded page leave the worker. The caller
# owns adjacency, page exclusions, slot projection and the chapter policy.
sub page_features ($decoded) {
    my ($width, $height, $pixel) = @{$decoded}{qw(width height pixel_at)};
    my $background = _neutral_background($width, $height, $pixel);
    my @margins;
    my @edges;
    my @headers;
    for my $right (0, 1) {
        push @margins, _margin($width, $height, $pixel, $right, $background) if defined $background;
        my @profile;
        for my $depth (0, max(1, int($width * .01)), max(2, int($width * .02))) {
            my $x = min($width - 1, $depth);
            $x = $width - 1 - $x if $right;
            push @profile, map {
                my $y = $_ * ($height - 1) / 191;
                my $row = int($y);
                my $frac = $y - $row;
                _byte($pixel->($x, $row) * (1 - $frac) + $pixel->($x, min($height - 1, $row + 1)) * $frac);
            } 0 .. 191;
        }
        push @edges, encode_base64(pack('C*', @profile), '');
        push @headers, _header($width, $height, $pixel, $right);
    }
    return {
        edges => \@edges,
        headers => \@headers,
        neutral_margin => defined $background ? {level => _byte($background), left => $margins[0], right => $margins[1]} : undef,
    };
}

sub _byte ($value) { return min(255, max(0, int($value * 255 + .5))) }

sub _neutral_background ($width, $height, $pixel) {
    my ($w, $h) = (max(1, int($width / 30)), max(1, int($height / 30)));
    my @quiet;
    for my $x (0, $width - $w) {
        for my $y (0, $height - $h) {
            my ($sum, $squares) = (0, 0);
            for my $i ($x .. $x + $w - 1) {
                for my $j ($y .. $y + $h - 1) {
                    my $v = $pixel->($i, $j);
                    $sum += $v;
                    $squares += $v * $v;
                }
            }
            my $count = $w * $h;
            my $mean = $sum / $count;
            push @quiet, $mean if $mean >= 170 / 255 && $squares / $count - $mean * $mean <= (6 / 255)**2;
        }
    }
    return unless @quiet >= 3 && max(@quiet) - min(@quiet) <= 12 / 255;
    my $level = sum(@quiet) / @quiet;
    return $level < .90 ? $level : undef;
}

sub _margin ($width, $height, $pixel, $right, $background) {
    my ($blank, $first, $end) = (0, int($height * .10), int($height * .90));
    my $step = max(1, int($height / 128));
    for my $column (0 .. $width - 1) {
        my $x = $right ? $width - 1 - $column : $column;
        my ($ink, $count) = (0, 0);
        for (my $y = $first; $y < $end; $y += $step) {
            $ink++ if abs($pixel->($x, $y) - $background) > 14 / 255;
            $count++;
        }
        last if !$count || $ink / $count >= .015;
        $blank++;
    }
    # A featureless page is still eligible for the legacy policy.
    return $blank / $width;
}

sub _header ($width, $height, $pixel, $right) {
    my @patch;
    for my $row (0 .. 9) {
        for my $column (0 .. 27) {
            my $x = int($width * (.025 + ($column + .5) * .25 / 28));
            $x = $width - 1 - $x if $right;
            my $y = int($height * (.008 + ($row + .5) * .066 / 10));
            push @patch, _byte($pixel->($x, $y));
        }
    }
    return encode_base64(pack('C*', @patch), '');
}

1;

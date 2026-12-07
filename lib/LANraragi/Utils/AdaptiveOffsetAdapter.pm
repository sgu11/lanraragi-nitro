package LANraragi::Utils::AdaptiveOffsetAdapter;

use v5.36;
use strict;
use warnings;
use List::Util qw(min);
use LANraragi::Utils::AdaptiveOffsetVote;

# Archive policy only. This adapter has no chapter relationships, persistence,
# manual corrections or image acquisition. The caller owns content identity.
#
# Latest port tracks Suwayomi's reviewed margin1 policy: for portrait-only
# prefixes the worker's blank-margin evidence votes alongside the native
# edge-complexity evidence on the same decoded raster, and a decided margin
# vote takes precedence. Prefixes containing any wide page retain the native
# policy because margin evidence alone does not establish the reader reset
# phase. Thresholds (.02 delta, .04 total, .55 + |delta| * 2.5 capped at .95)
# and the shared vote engine (2 votes, .25 gap) are unchanged.
use constant MARGIN_ALGORITHM_VERSION => LANraragi::Utils::AdaptiveOffsetVote::MARGIN_ALGORITHM_VERSION;

sub vote_inputs ($evidence, $page_count) {
    die "invalid_archive_page_count\n" unless defined $page_count && "$page_count" =~ /\A[1-9][0-9]*\z/ && $page_count <= 1_000_000;
    my %byindex = map { $_->{page_index} => $_ } @$evidence;
    die "invalid_archive_prefix\n" unless keys(%byindex) == min(12, $page_count)
      && !grep { !exists $byindex{$_} } 0 .. min(11, $page_count - 1);
    my @wide = sort {$a <=> $b} grep { $byindex{$_}{source_width} > $byindex{$_}{source_height} } keys %byindex;
    my $stop = (grep { $_ >= 1 } @wide)[0] // $page_count;
    my $observations = sub ($start, $end, $origin) {
        return [map {
            my $e = $byindex{$_};
            {index => 0 + $_, slot => $_ - $origin, side => $e->{side}, strength => $e->{confidence}, sha256 => $e->{sha256}}
        } grep { exists $byindex{$_} } $start .. $end - 1];
    };
    my @groups = ({id => 'global', observations => $observations->(2, min(10, $stop), 1)});
    my @segments;
    for my $wide (grep { $_ >= 1 && $_ + 1 < $page_count } @wide) {
        my $start = $wide + 1;
        next unless exists $byindex{$start};
        next if grep { $_ == $start } @wide;
        my $end = (grep { $_ > $start } @wide)[0] // $page_count;
        my $id = "segment_$start";
        push @groups, {id => $id, observations => $observations->($start, min($start + 8, $end), $start)};
        push @segments, {id => $id, segmentStart => $start, segmentEnd => $end, boundary => 'until_next_wide'};
    }
    return (\@groups, \@segments);
}

# Physical blank-margin observation on the same logical slot as the native
# observation. More blank on the right supports physical LEFT and vice versa.
sub _margin_observation ($index, $slot, $sha256, $margin) {
    my ($left, $right) = @{$margin}{qw(left right)};
    my $delta = $right - $left;
    my $usable = abs($delta) >= 0.02 && $left + $right >= 0.04;
    return {
        index => 0 + $index, slot => 0 + $slot,
        side => !$usable ? 'UNKNOWN' : $delta > 0 ? 'LEFT' : 'RIGHT',
        strength => $usable ? min(0.95, 0.55 + abs($delta) * 2.5) : 0.0,
        sha256 => $sha256,
    };
}

sub margin_groups ($evidence, $page_count) {
    my ($groups, undef) = vote_inputs($evidence, $page_count);
    my %byindex = map { $_->{page_index} => $_ } @$evidence;
    # Any wide page in the acquired prefix keeps the native policy.
    return if grep { $byindex{$_}{source_width} > $byindex{$_}{source_height} } keys %byindex;
    my @margin;
    for my $group (@$groups) {
        next if $group->{id} ne 'global';
        my @observations;
        for my $observation (@{$group->{observations}}) {
            my $entry = $byindex{$observation->{index}} // return;
            my $margin = $entry->{blank_margin};
            return unless ref($margin) eq 'HASH';
            push @observations, _margin_observation($observation->{index}, $observation->{slot}, $observation->{sha256}, $margin);
        }
        push @margin, {id => 'margin', observations => \@observations};
    }
    return \@margin;
}

sub vote_archive ($client, $evidence, $revision, $page_count) {
    my ($groups, $segments) = vote_inputs($evidence, $page_count);
    my $margin = margin_groups($evidence, $page_count);
    my @ballot = @$groups;
    push @ballot, @$margin if $margin;
    my $votes = $client->vote_groups(\@ballot, $revision);
    my %byid = map { $_->{id} => $_ } @$votes;
    my $global = $byid{global};
    my $vote_source = 'native';
    if ($margin && $byid{margin} && ($byid{margin}{side} // 'UNKNOWN') ne 'UNKNOWN') {
        $global = $byid{margin};
        $vote_source = 'margin';
    }
    my %wire = (LEFT => '4', RIGHT => '2', UNKNOWN => 'UNKNOWN');
    return {
        first_spread_start => $wire{$global->{side}},
        global => $global,
        voteSource => $vote_source,
        algorithmVersion => MARGIN_ALGORITHM_VERSION,
        ($margin && $byid{margin} ? (margin => $byid{margin}) : ()),
        segments => [map {
            my $vote = $byid{$_->{id}};
            +{%$_, contentRevision => $revision, provenance => 'detector', vote => $vote,
                firstPairStart => $vote->{side} eq 'UNKNOWN' ? undef : $_->{segmentStart} + ($vote->{side} eq 'LEFT' ? 1 : 0)}
        } @$segments]
    };
}

1;

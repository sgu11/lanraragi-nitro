use v5.36;
use strict;
use warnings;
use utf8;
use Cwd qw(getcwd);
use File::Temp qw(tempdir tempfile);
use Test::More;

my $cwd = getcwd();
require "$cwd/tests/mocks.pl";
setup_redis_mock();

use LANraragi;
use LANraragi::Controller::Login;
use LANraragi::Model::Config;
use LANraragi::Model::Dedup::CoverIndex;
use LANraragi::Plugin::Metadata::HitomiDownloader;
use LANraragi::Utils::Archive ();
use LANraragi::Utils::Generic qw(is_image get_tag_with_namespace);
use LANraragi::Utils::Tags qw(rewrite_tags build_tag_replace_hash tags_rules_to_array);

note("DB 0 LRR_* migration exclusion preserves fork operational keys");
{
    for my $keep (
        'LRR_ALL_ARCHIVES',
        'LRR_ALL_ARCHIVES:initialized',
        'LRR_CATEGORIES',
        'LRR_CATEGORIES:initialized',
        'LRR_TANKS',
        'LRR_TANKS:initialized',
        'LRR_DELETING',
        'LRR_UPLOAD_OPERATION:550e8400-e29b-41d4-a716-446655440000',
        'LRR_ADAPTIVE_OFFSET:' . ('a' x 40) . ':' . ('b' x 64),
        'LRR_TANK_THUMBJOB:TANK_1234567890:jpg',
        'LRR_INGEST_PENDING:' . ('c' x 64),
    ) {
        ok( LANraragi::_is_archive_db_lrr_key($keep), "keeps $keep in archive DB 0" );
    }

    for my $migrate ( 'LRR_CONFIG', 'LRR_FILEMAP', 'LRR_TOTALPAGESTAT' ) {
        ok( !LANraragi::_is_archive_db_lrr_key($migrate), "still migrates legacy $migrate" );
    }
}

note("Session secret generation uses 256-bit hex entropy");
{
    my $s1 = LANraragi::_generate_session_secret();
    my $s2 = LANraragi::_generate_session_secret();
    like( $s1, qr/\A[0-9a-f]{64}\z/, 'session secret is 64 lowercase hex chars (256 bits)' );
    isnt( $s1, $s2, 'successive session secrets are distinct' );
}

note("Login open-redirect guard");
{
    is( LANraragi::Controller::Login::_safe_redirect_target('/reader?id=abc'), '/reader?id=abc', 'allows relative path with query' );
    is( LANraragi::Controller::Login::_safe_redirect_target('index'),           'index',          'allows index' );
    is( LANraragi::Controller::Login::_safe_redirect_target('https://evil.example/x'), 'index',   'blocks external URL' );
    is( LANraragi::Controller::Login::_safe_redirect_target('//evil.example/x'),       'index',   'blocks protocol-relative URL' );
    is( LANraragi::Controller::Login::_safe_redirect_target("/ok\r\nSet-Cookie: x=1"), 'index',   'blocks CRLF injection' );
    is( LANraragi::Controller::Login::_safe_redirect_target(''),                       'index',   'defaults empty to index' );
}

note("Archive extraction rejects Zip Slip paths and handles uppercase PDF");
{
    my $dir = tempdir( CLEANUP => 1 );
    for my $bad ( '../escape.txt', '/etc/passwd', 'a/../../b.txt', "a\\b.txt", "a\0b.txt" ) {
        eval { LANraragi::Utils::Archive::extract_single_file_to_file( 'dummy.zip', $bad, $dir ) };
        like( $@, qr/Invalid archive member path/, "rejects traversal path: $bad" );
    }
    ok( LANraragi::Utils::Archive::is_pdf('book.pdf'), 'is_pdf accepts .pdf' );
    ok( LANraragi::Utils::Archive::is_pdf('BOOK.PDF'), 'is_pdf accepts uppercase .PDF' );
    ok( !LANraragi::Utils::Archive::is_pdf('book.zip'), 'is_pdf rejects .zip' );
}

note("Generic is_image and get_tag_with_namespace fixes");
{
    ok( is_image('page.jxl'),  'is_image accepts .jxl' );
    ok( !is_image('trailing.'), 'is_image rejects empty extension after dot' );
    is(
        get_tag_with_namespace( 'source', 'artist:foo, source:https://exhentai.org/g/123/abc', '' ),
        'https://exhentai.org/g/123/abc',
        'get_tag_with_namespace preserves colons inside value'
    );
}

note("Tag rules handle hash_replace-only sets and regex metacharacters");
{
    my @parsed = tags_rules_to_array("old:tag => new:tag\n-c++:*");
    my ( $other, $hash_map ) = build_tag_replace_hash( \@parsed );
    my @rewritten = rewrite_tags( [ 'old:tag', 'c++:book', 'keep:me' ], $other, $hash_map );
    is_deeply( \@rewritten, [ 'new:tag', 'keep:me' ], 'escapes regex metacharacters in remove_ns and applies hash_replace' );

    my @hash_only_parsed = tags_rules_to_array("foo:bar => baz:qux");
    my ( $empty_other, $only_hash ) = build_tag_replace_hash( \@hash_only_parsed );
    my @hash_only = rewrite_tags( ['foo:bar'], $empty_other, $only_hash );
    is_deeply( \@hash_only, ['baz:qux'], 'applies hash_replace even when non-hash rule list is empty' );
}

note("HitomiDownloader splits multi-value artist/group/series/character fields");
{
    my ( $fh, $path ) = tempfile( SUFFIX => '.txt', UNLINK => 1 );
    binmode $fh, ':encoding(UTF-8)';
    print {$fh} "갤러리 넘버: 123456\n제목: Test\n작가: alpha, beta\n그룹: circle1, circle2\n타입: doujinshi\n시리즈: orig1, original\n캐릭터: char1, char2\n태그: female:glasses, sole_female\n언어: korean, japanese\n";
    close $fh;

    my %parsed = LANraragi::Plugin::Metadata::HitomiDownloader::read_file($path);
    my %tag_set = map { $_ => 1 } split /,\s*/, $parsed{tags};
    ok( $tag_set{'artist:alpha'} && $tag_set{'artist:beta'},       'splits multiple artists with namespace' );
    ok( $tag_set{'group:circle1'} && $tag_set{'group:circle2'},    'splits multiple groups with namespace' );
    ok( $tag_set{'parody:orig1'} && !$tag_set{'parody:original'},  'splits series and skips original' );
    ok( $tag_set{'character:char1'} && $tag_set{'character:char2'}, 'splits multiple characters with namespace' );
    ok( $tag_set{'language:korean'} && $tag_set{'language:japanese'}, 'splits multiple languages with namespace' );
}

note("RedisHandle recovers automatically from a wedged MULTI transaction");
{
    my $discarded = 0;
    my $fake = bless {
        discarded => \$discarded,
    }, 'FakeMultiRedis';
    {
        package FakeMultiRedis;
        sub multi   { 1 }
        sub exec    { 1 }
        sub discard { my $s = shift; ${ $s->{discarded} }++; 1 }
        sub quit    { 1 }
    }
    my $handle = LANraragi::Model::Config::RedisHandle->new( $fake, 0, $$ );
    $handle->multi;
    ok( $handle->_lrr_in_multi, 'tracks active MULTI state' );
    ok( $handle->_lrr_recover_if_wedged, 'recovers wedged MULTI via DISCARD' );
    is( $discarded, 1, 'called DISCARD once' );
    ok( !$handle->_lrr_in_multi, 'clears MULTI flag after recovery' );
}

note("CoverIndex refresh_cover_pairs cleans orphaned pairs beyond rank 200");
{
    my %zset;
    my %meta;
    my %dismissed;
    my %exists;
    for my $i ( 1 .. 210 ) {
        my $a = sprintf( '%040x', $i * 2 );
        my $b = sprintf( '%040x', $i * 2 + 1 );
        my $pair = "$a|$b";
        $zset{$pair} = $i;
        $meta{$pair} = '{}';
        if ( $i <= 205 ) {
            $exists{$a} = 1;
            $exists{$b} = 1;
        }
    }
    $dismissed{ sprintf('%040x|%040x', 410, 411) } = 1; # rank 205, dismissed

    {
        package FakeCoverRedis;
        sub new { my ($c, %h) = @_; bless \%h, $c }
        sub zrange {
            my ($s, $k, $start, $stop) = @_;
            my @sorted = sort { $s->{zset}{$a} <=> $s->{zset}{$b} } keys %{ $s->{zset} };
            $stop = $#sorted if $stop < 0 || $stop > $#sorted;
            return @sorted[ $start .. $stop ];
        }
        sub sismember {
            my ($s, $k, $m, $cb) = @_;
            my $val = $s->{dismissed}{$m} ? 1 : 0;
            $cb->($val, undef) if $cb;
            return $val;
        }
        sub exists {
            my ($s, $id, $cb) = @_;
            my $val = $s->{exists}{$id} ? 1 : 0;
            $cb->($val, undef) if $cb;
            return $val;
        }
        sub zrem { my ($s, $k, @m) = @_; delete $s->{zset}{$_} for @m; scalar @m }
        sub hdel { my ($s, $k, @m) = @_; delete $s->{meta}{$_} for @m; scalar @m }
        sub wait_all_responses { 1 }
    }

    my $cfg_r = FakeCoverRedis->new( zset => \%zset, meta => \%meta, dismissed => \%dismissed );
    my $arc_r = FakeCoverRedis->new( exists => \%exists );
    my $res   = LANraragi::Model::Dedup::CoverIndex::refresh_cover_pairs( $cfg_r, $arc_r );
    is( $res->{dismissed_removed}, 1, 'removed dismissed pair at rank 205' );
    is( $res->{orphans_removed},   5, 'removed 5 orphaned pairs beyond rank 205' );
    is( scalar keys %zset,       204, 'kept remaining valid pairs' );
}

done_testing();

use strict;
use warnings;
use utf8;
use Cwd;

use Mojo::Base 'Mojolicious';

use Test::More;
use Test::Mojo;
use Test::MockObject;
use Mojo::JSON qw (decode_json);
use Data::Dumper;

use LANraragi::Model::Stamp;
use LANraragi::Model::Config;
use LANraragi::Model::Stats;

# Seed disposable Redis from the shared library fixture
my $cwd = getcwd;
require $cwd . "/tests/mocks.pl";
require './tests/redis_test_server.pl';
my ($fixture_db, $fixture_guard) = start_test_redis();
my $fixture_search = Redis->new(sock => "$fixture_guard->{dir}/redis.sock");
$fixture_search->select(3);
my $fixture_config = Redis->new(sock => "$fixture_guard->{dir}/redis.sock");
$fixture_config->select(2);
no warnings 'redefine';
local *Redis::quit = sub {};
local *LANraragi::Model::Config::get_redis = sub { $fixture_db };
local *LANraragi::Model::Config::get_redis_search = sub { $fixture_search };
local *LANraragi::Model::Config::get_redis_config = sub { $fixture_config };
my $library = library_fixture();
for my $key (keys %$library) {
    my $value = $library->{$key};
    if ($key =~ /^TANK_/) {
        $fixture_db->zadd($key, map { ($value->{$_}, $_) } keys %$value);
    } elsif ($key eq 'LRR_CONFIG') {
        $fixture_config->hset($key, %$value);
    } elsif (ref $value eq 'HASH') {
        $fixture_db->hset($key, map { ($_, LANraragi::Utils::Redis::redis_encode($value->{$_})) } keys %$value);
    }
}

my $redis = LANraragi::Model::Config->get_redis;

# Build search hashes
LANraragi::Model::Stats::build_stat_hashes();

# Get stamped pages
my ( $indexes, $indexes_err ) = LANraragi::Model::Stamp::get_stamped_pages( "be447b58ea66137c415ee306ee2ac44b308ee484" );
is ( scalar @$indexes, 4, "Page test" );

my ( $page_zero_stamps, $page_zero_err ) = LANraragi::Model::Stamp::get_stamps_by_page("be447b58ea66137c415ee306ee2ac44b308ee484", 0);
is ( scalar @$page_zero_stamps, 2, "Stamps by page length test" );

my ( $page_one_stamps, $page_one_err ) = LANraragi::Model::Stamp::get_stamps_by_page("be447b58ea66137c415ee306ee2ac44b308ee484", 1);
is ( $page_one_stamps->[0]{"id"}, "STAMPS_1_1777224824662", "Stamps by page value test" );

my ( $stamp, $stamp_err ) = LANraragi::Model::Stamp::get_stamp("STAMPS_0_1777224824660");
is ( %$stamp{"id"}, "STAMPS_0_1777224824660", "Get stamp id test" );
is ( %$stamp{"content"}, "Lorem", "Get stamp content test" );
is ( %$stamp{"position"}, "0,0", "Get stamp position test" );

done_testing();

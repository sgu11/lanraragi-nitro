package LANraragi::Utils::Login;

use strict;
use warnings;

use Exporter 'import';
use Mojo::Util qw(secure_compare);
our @EXPORT_OK = qw(is_logged_in_api);

# Check if an API is logged in.
sub is_logged_in_api {
    my ($c, $require_credentials) = @_;

    # The API key and its precomputed Bearer header are cached together (30s TTL per worker).
    my ( $expected_key, $expected_header ) = $c->LRR_CONF->get_apikey_and_bearer;

    my $auth_header = $c->req->headers->authorization || "";

    # It can also be passed as a parameter. (Undocumented, mostly just meant for OPDS)
    my $param_key = $c->req->param('key') || '';

    return 1
        if ( $expected_key ne "" && secure_compare( $auth_header, $expected_header ) )
        || ( $expected_key ne "" && $param_key ne "" && secure_compare( $param_key, $expected_key ) )
        || $c->session('is_logged')
        || (!$require_credentials && $c->LRR_CONF->enable_pass == 0);
    return 0;
}

1;

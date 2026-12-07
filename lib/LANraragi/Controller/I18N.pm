package LANraragi::Controller::I18N;
use Mojo::Base 'Mojolicious::Controller';
use Digest::SHA qw(sha1_hex);
use Encode qw(encode_utf8);

# This action will render a template.. as a JS file.
# This allows us to use the i18n system in frontend without additional libraries!
sub index {
    my $self = shift;

    my $asset_version = eval { $self->LRR_ASSET_VERSION } // $self->LRR_VERSION // '0';
    my $forced        = $self->stash('forced_language') // 'auto';
    my $lang_key      = ( $forced && $forced ne 'auto' ) ? "forced:$forced" : ( $self->req->headers->accept_language // 'en' );
    my $etag          = '"' . substr( sha1_hex( encode_utf8("$asset_version|$lang_key") ), 0, 16 ) . '"';

    my $headers = $self->res->headers;
    $headers->content_type('application/javascript; charset=UTF-8');
    $headers->cache_control('private, max-age=86400');
    $headers->etag($etag);
    $headers->append( 'Vary' => 'Accept-Language' );

    my $inm = $self->req->headers->if_none_match // '';
    if ( $inm eq $etag ) {
        return $self->rendered(304);
    }

    $self->render( template => "i18n" );
}

1;

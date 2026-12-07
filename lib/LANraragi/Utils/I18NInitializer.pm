package LANraragi::Utils::I18NInitializer;

use strict;
use warnings;
use utf8;
use Encode;
use LANraragi::Utils::I18N;

sub _resolve_request_langs {
    my ($c) = @_;

    my @langs;
    my $forced_language = $c->stash('forced_language');

    if ( $forced_language && $forced_language ne 'auto' ) {
        push @langs, $forced_language;
    } else {
        my $accept_language = $c->req->headers->accept_language;
        if ($accept_language) {
            @langs = split /,/, $accept_language;
            foreach my $lang (@langs) {
                $lang =~ s/;.*//;
                $lang =~ s/^\s+|\s+$//g;
            }
            @langs = grep { length $_ } @langs;
        }
    }

    unless ( grep { $_ eq 'en' } @langs ) {
        push @langs, 'en';
    }

    return @langs;
}

sub _request_i18n_handle {
    my ($c) = @_;
    my $cached = $c->stash->{'lrr.i18n_handle'};
    return $cached if defined $cached;

    my @langs  = _resolve_request_langs($c);
    my $handle = LANraragi::Utils::I18N->get_handle(@langs);
    $c->stash->{'lrr.i18n_handle'} = $handle;
    return $handle;
}

sub initialize {
    my ($app) = @_;

    # Load forced language setting at startup to avoid querying Redis on every request
    my $forced_language = $app->LRR_CONF->get_language;
    $app->defaults( forced_language => $forced_language );

    $app->LRR_LOGGER->debug("Forced language setting: $forced_language");

    my $en_handle;

    $app->helper(
        lh => sub {
            my ( $c, $key, @args ) = @_;
            my $handle = _request_i18n_handle($c);

            # make sure all args are encoded in UTF-8
            my @encoded_args = map { Encode::encode( 'UTF-8', $_ ) } @args;

            my $translated;
            my $error;
            eval { $translated = $handle->maketext( $key, @encoded_args ); };
            $error = $@;
            if ($error) {
                $en_handle //= LANraragi::Utils::I18N->get_handle('en');
                eval { $translated = $en_handle->maketext( $key, @encoded_args ); };
                if ($@) {
                    $c->LRR_LOGGER->error("Maketext error: [$error]");
                    return $key;    # Last-ditch fallback
                }
                $c->LRR_LOGGER->debug("Missing translation for key '$key' in selected locale; using English fallback");
            }

            # make sure the result is decoded in UTF-8
            if ( !Encode::is_utf8($translated) ) {
                $translated = Encode::decode_utf8($translated);
            }

            return $translated;
        }
    );

    $app->helper(
        language_tag => sub {
            my ($c) = @_;
            my $language = $c->stash('forced_language');
            if ( !$language || $language eq 'auto' ) {
                ($language) = split /,/, ( $c->req->headers->accept_language // 'en' );
                $language =~ s/;.*//;
            }
            $language =~ s/_/-/g;
            $language =~ s/^\s+|\s+$//g;
            return $language =~ /^[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})*$/ ? $language : 'en';
        }
    );

    $app->LRR_LOGGER->debug("I18N system initialized.");
}

1;

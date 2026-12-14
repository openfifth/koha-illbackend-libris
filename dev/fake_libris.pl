#!/usr/bin/env perl

use Modern::Perl;
use Mojolicious::Lite -signatures;
use File::Basename qw( dirname );
use File::Spec;
use Mojo::File qw( path );
use Mojo::JSON qw( decode_json );

=head1 NAME

fake_libris.pl - a fake Libris ILL API for end-to-end runs

=head1 SYNOPSIS

  perl dev/fake_libris.pl daemon -l http://127.0.0.1:3999

Then set C<libris_api_url> in the plugin configuration to C<http://127.0.0.1:3999>, with a
key for the sigil C<Tst>, and run C<misc/cronjobs/ill_supply_poll.pl --driver Libris -v>.

=head1 DESCRIPTION

Serves the synthetic fixtures in F<t/fixtures/libris/> (never real data):

=over

=item C<GET /illrequests/:sigil/:mode>

C<recent>, C<incoming>, C<may_reserve>, C<notfullfilled> or C<delivered>: the fixture of that name.
C<outgoing> answers an empty list.

=item C<GET /illrequests/:sigil/:orderid>

A numeric order id: the request with that C<lf_number> from the fixtures. When several fixtures
hold it, the entry with the newest C<last_modified> wins. Used by C<Client::update> to read
C<last_modified>. Answers C<count 0> for an unknown order.

=item C<GET /libraries/:sigil/:code>

F<library_Zzz.json> for C<Zzz>, otherwise C<count 0>.

=item C<POST /illrequests/:sigil/:orderid>

Answers F<update_response_neg.json> when the C<action> form field is C<response>, otherwise
F<update_read.json>. Nothing is stored: the fake keeps no state.

=back

Every request without an C<api-key> header gets a 401. The key is not checked further.

=cut

my $fixtures = path( dirname( File::Spec->rel2abs(__FILE__) ) )->sibling( 't', 'fixtures', 'libris' );
my @MODES    = qw( recent incoming may_reserve notfullfilled delivered );

sub fixture ($name) { return decode_json( $fixtures->child("$name.json")->slurp ) }

under sub ($c) {
    return 1 if length( $c->req->headers->header('api-key') // '' );
    $c->render( json => { error => 'missing api-key' }, status => 401 );
    return undef;
};

get '/illrequests/:sigil/:mode' => [ mode => qr/[A-Za-z_]+/ ] => sub ($c) {
    my $mode = $c->param('mode');
    return $c->render( json => { count => 0, ill_requests => [] } ) if $mode eq 'outgoing';
    return $c->render( json => { error => 'unknown mode' }, status => 404 ) unless grep { $_ eq $mode } @MODES;
    $c->render( json => fixture($mode) );
};

get '/illrequests/:sigil/:orderid' => [ orderid => qr/\d+/ ] => sub ($c) {
    my $best;
    for my $mode (@MODES) {
        for my $r ( @{ fixture($mode)->{ill_requests} } ) {
            next unless $r->{lf_number} eq $c->param('orderid');
            $best = $r if !$best || ( $r->{last_modified} // '' ) gt ( $best->{last_modified} // '' );
        }
    }
    $c->render( json => { count => $best ? 1 : 0, ill_requests => $best ? [$best] : [] } );
};

get '/libraries/:sigil/:code' => sub ($c) {
    return $c->render( json => fixture('library_Zzz') ) if $c->param('code') eq 'Zzz';
    $c->render( json => { count => 0, libraries => [] } );
};

post '/illrequests/:sigil/:orderid' => sub ($c) {
    my $action = $c->param('action') // '';
    $c->render( json => fixture( $action eq 'response' ? 'update_response_neg' : 'update_read' ) );
};

app->start;

package Koha::Plugin::Com::OpenFifth::Libris::Supply::Client;

# Copyright OpenFifth 2026
#
# This file is part of Koha.
#
# Koha is free software; you can redistribute it and/or modify it under the
# terms of the GNU General Public License as published by the Free Software
# Foundation; either version 3 of the License, or (at your option) any later
# version.
#
# Koha is distributed in the hope that it will be useful, but WITHOUT ANY
# WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR
# A PARTICULAR PURPOSE.  See the GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License along with
# Koha; if not, see <https://www.gnu.org/licenses>.

use Modern::Perl;

use JSON qw( decode_json );
use LWP::UserAgent;
use HTTP::Request;
use URI::Escape qw( uri_escape_utf8 );

=head1 NAME

Koha::Plugin::Com::OpenFifth::Libris::Supply::Client - All HTTP calls to the Libris ILL API

=head1 SYNOPSIS

  my $client = Koha::Plugin::Com::OpenFifth::Libris::Supply::Client->new( { config => $config } );
  my $order  = $client->request( 'Tst', '9001' );
  $client->update( 'Tst', '9001', 'read' );

=head1 DESCRIPTION

The one place that talks to Libris. The API key of a library is looked up from the
plugin configuration by sigil. Errors never contain the API key.

=head1 METHODS

=head2 new

  my $client = Client->new( { config => $config } );

C<$config> is the decrypted plugin configuration (a hashref).

=cut

sub new {
    my ( $class, $args ) = @_;
    return bless { config => $args->{config} || {}, last_response => undef }, $class;
}

=head2 get

  my $data = $client->get( $sigil, 'illrequests/__sigil__/incoming' );

GETs the fragment below the API base URL as the library with the given sigil
(C<__sigil__> in the fragment is replaced). Returns the decoded JSON hashref. Dies if
there is no key for the sigil, if Libris can not be reached or answers with an error,
or if the answer is not a JSON object.

=cut

sub get {
    my ( $self, $sigil, $fragment ) = @_;

    my $key = $self->_key($sigil);
    $fragment =~ s/__sigil__/$sigil/g;

    my $url = $self->_base_url . "/$fragment";
    warn "Requesting $url\n" if $ENV{LIBRIS_DEBUG};
    my $request = HTTP::Request->new( GET => $url );
    $request->header( 'api-key' => $key );

    my $res = $self->_ua->request($request);
    $self->{last_response} = $res;
    die "Libris GET $url failed: " . $res->status_line . "\n" unless $res->is_success;

    my $data = eval { decode_json( $res->content ) };
    die "Libris GET $url: the answer is not valid JSON" . ( $@ ? ": $@" : "\n" ) if $@ || ref $data ne 'HASH';

    return $data;
}

=head2 requests

  my $data = $client->requests( $sigil, 'recent', 'start_date=2026-01-01' );

GETs the list of requests of a mode (C<incoming>, C<recent>, ...), with an optional
query string. Returns the decoded answer.

=cut

sub requests {
    my ( $self, $sigil, $mode, $query ) = @_;
    return $self->get( $sigil, "illrequests/__sigil__/$mode" . ( $query ? "?$query" : '' ) );
}

=head2 request

  my $request = $client->request( $sigil, $orderid );

Returns the request (the first C<ill_requests> element) or undef if Libris has none.

=cut

sub request {
    my ( $self, $sigil, $orderid ) = @_;
    my $data = $self->get( $sigil, "illrequests/__sigil__/$orderid" );
    return unless $data->{count};
    return $data->{ill_requests}->[0];
}

=head2 library

  my $library = $client->library( $sigil, $library_code );

Returns the description of a library (the first C<libraries> element) or undef.

=cut

sub library {
    my ( $self, $sigil, $library_code ) = @_;
    my $data = $self->get( $sigil, "libraries/__sigil__/$library_code" );
    return $data->{libraries}->[0];
}

=head2 update

  my $new = $client->update( $sigil, $orderid, 'response', { response_id => 4, may_reserve => 0 } );

Changes a request: reads its current C<last_modified>, then POSTs the action with that
timestamp and the parameters (URI-escaped, keys sorted). C<$params> may also be a
ready-made string of the form C<&a=b&c=d>, which is appended as it is.

Dies on an HTTP error, an answer that is not JSON, an order Libris does not know, or
when Libris answers with C<update_success> empty, 0 or false (the message is Libris's
C<update_message>). Returns the first C<ill_requests> element of the answer, or an empty
hashref if there is none.

=cut

sub update {
    my ( $self, $sigil, $orderid, $action, $params ) = @_;

    my $orig      = $self->get( $sigil, "illrequests/__sigil__/$orderid" );
    my $timestamp = $orig->{ill_requests}->[0]->{last_modified};
    die "Libris does not know order $orderid for sigil $sigil\n" unless defined $timestamp;

    my $extra = '';
    if ( ref $params eq 'HASH' ) {
        $extra = join '', map { "&$_=" . uri_escape_utf8( $params->{$_} // '' ) } sort keys %$params;
    } elsif ( defined $params ) {
        $extra = $params;
    }

    my $url = $self->_base_url . "/illrequests/$sigil/$orderid";
    warn "POSTing to $url\n" if $ENV{LIBRIS_DEBUG};
    my $req = HTTP::Request->new( 'POST', $url );
    $req->header( 'api-key'      => $self->_key($sigil) );
    $req->header( 'Content-Type' => 'application/x-www-form-urlencoded' );
    $req->content("action=$action&timestamp=$timestamp$extra");

    my $res = $self->_ua->request($req);
    $self->{last_response} = $res;
    die "Libris POST $url failed: " . $res->status_line . "\n" unless $res->is_success;

    my $answer = eval { decode_json( $res->content ) };
    die "Libris POST $url: the answer is not valid JSON" . ( $@ ? ": $@" : "\n" ) if $@ || ref $answer ne 'HASH';

    # An HTTP 200 does not mean Libris did it, e.g. when the timestamp was out of date
    my $success = $answer->{update_success};
    if ( defined $success && $success =~ m/^(?:|0|false)$/i ) {
        die "Libris did not accept '$action' for order $orderid: "
            . ( $answer->{update_message} // 'no reason given' ) . "\n";
    }
    warn "*** Update message: " . ( $answer->{update_message} // '' ) . "\n" if $ENV{LIBRIS_DEBUG};

    return $answer->{ill_requests}->[0] || {};
}

=head2 last_response

The L<HTTP::Response> of the last call, or undef before any call.

=cut

sub last_response { return $_[0]->{last_response} }

# Libris gets 30 seconds to answer (LWP waits 180 by default): the poll, and under the cron
# script its transaction, must not hang on it.
sub _ua {
    my $ua = LWP::UserAgent->new;
    $ua->agent('Koha ILL');
    $ua->timeout(30);
    return $ua;
}

sub _base_url {
    my ($self) = @_;
    require Koha::Plugin::Com::OpenFifth::Libris;
    return Koha::Plugin::Com::OpenFifth::Libris::api_base_url( $self->{config} );
}

sub _key {
    my ( $self, $sigil ) = @_;
    die "No Libris sigil is configured\n" unless defined $sigil && length $sigil;
    my $config = $self->{config};
    my $key    = $config->{libraries}{$sigil}{libris_key};
    $key ||= $config->{libris_key} if ( $config->{libris_sigil} // '' ) eq $sigil;
    die "No Libris API key is configured for sigil $sigil\n" unless $key;
    return $key;
}

1;

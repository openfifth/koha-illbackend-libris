#!/usr/bin/perl

=pod

=head1 supply_client

Koha::Plugin::Com::OpenFifth::Libris::Supply::Client: URLs, the key per sigil, the
update POST and what happens when Libris answers badly. No network is used.

=cut

use Modern::Perl;
use Test::More;
use Test::MockModule;
use Test::Exception;
use HTTP::Response;
use JSON qw( encode_json );

use lib 't/lib';
use LibrisTestHelper qw( sample_request );

my $class = 'Koha::Plugin::Com::OpenFifth::Libris::Supply::Client';
require_ok($class);

my $config = {
    libraries      => { Tst => { libris_key => 'testkey' } },
    libris_api_url => 'http://libris.test/api',
};
my $client = $class->new( { config => $config } );

my ( @sent, @answers );
my $ua = Test::MockModule->new('LWP::UserAgent');
$ua->redefine( request => sub { my ( $self, $req ) = @_; push @sent, $req; return shift @answers } );

sub json_response {
    my ( $code, $data ) = @_;
    return HTTP::Response->new( $code, 'x', undef, defined $data ? encode_json($data) : '' );
}

# --- get
@answers = ( json_response( 200, { count => 1, ill_requests => [ sample_request() ] } ) );
my $data = $client->get( 'Tst', 'illrequests/__sigil__/incoming' );
is( $sent[-1]->uri,                'http://libris.test/api/illrequests/Tst/incoming', 'get: __sigil__ replaced' );
is( $sent[-1]->header('api-key'),  'testkey',                                         '... key of the sigil sent' );
is( $data->{count},                1,                                                 '... decoded JSON returned' );
is( $client->last_response->code,  200,                                               'last_response is the HTTP::Response' );

# --- requests / request / library
@answers = ( json_response( 200, { count => 0, ill_requests => [] } ) );
$client->requests( 'Tst', 'recent', 'start_date=2026-01-01' );
is( $sent[-1]->uri, 'http://libris.test/api/illrequests/Tst/recent?start_date=2026-01-01', 'requests: mode and query' );
@answers = ( json_response( 200, { count => 0, ill_requests => [] } ) );
$client->requests( 'Tst', 'recent' );
is( $sent[-1]->uri, 'http://libris.test/api/illrequests/Tst/recent', '... no query, no question mark' );

@answers = ( json_response( 200, { count => 1, ill_requests => [ sample_request() ] } ) );
is( $client->request( 'Tst', '9001' )->{lf_number}, '9001', 'request: first element' );
is( $sent[-1]->uri, 'http://libris.test/api/illrequests/Tst/9001', '... of the order URL' );
@answers = ( json_response( 200, { count => 0, ill_requests => [] } ) );
is( $client->request( 'Tst', '9002' ), undef, '... undef when count is 0' );

@answers = ( json_response( 200, { count => 1, libraries => [ { library_code => 'Zzz' } ] } ) );
is( $client->library( 'Tst', 'Zzz' )->{library_code}, 'Zzz', 'library: first element' );
like( $sent[-1]->uri, qr{/libraries/Tst/Zzz$}, '... asked as the sigil, for the library code' );
@answers = ( json_response( 200, { count => 0, libraries => [] } ) );
is( $client->library( 'Tst', 'Nope' ), undef, '... undef when absent' );

# --- update
@sent    = ();
@answers = (
    json_response( 200, { count => 1, ill_requests => [ sample_request() ] } ),
    HTTP::Response->new( 202, 'Accepted', undef, encode_json( { update_success => 1, update_message => 'ok', ill_requests => [ sample_request( { status => 'Negativt svar' } ) ] } ) ),
);
my $new = $client->update( 'Tst', '9001', 'response', { response_id => 4, added_response => 'a&b=c', may_reserve => 0 } );
is( scalar(@sent),          2,      'update: one GET then one POST' );
is( $sent[0]->method,       'GET',  '... GET first' );
is( $sent[1]->method,       'POST', '... then POST' );
is( $sent[1]->uri,          'http://libris.test/api/illrequests/Tst/9001', '... to the order' );
is( $sent[1]->header('api-key'), 'testkey', '... with the key' );
like( $sent[1]->content, qr/^action=response&timestamp=2026-11-30 10:00:00&/, '... action and timestamp' );
like( $sent[1]->content, qr/added_response=a%26b%3Dc/,                       '... free text escaped' );
like( $sent[1]->content, qr/&added_response=.*&may_reserve=0&response_id=4$/, '... keys sorted' );
is( $new->{status}, 'Negativt svar', 'returns the first ill_requests element' );
is( $client->last_response->code, 202, 'last_response is the POST response, not the GET' );

@answers = (
    json_response( 200, { count => 1, ill_requests => [ sample_request() ] } ),
    json_response( 200, { update_success => 1 } ),
);
is_deeply( $client->update( 'Tst', '9001', 'read' ), {}, 'returns {} when the answer has no request' );

# --- update failures, none may leak the key
my @failures = (
    [
        qr/did not accept 'read'/,
        [ json_response( 200, { count => 1, ill_requests => [ sample_request() ] } ), json_response( 200, { update_success => 0, update_message => 'stale' } ) ]
    ],
    [
        qr/failed: 500/,
        [ json_response( 200, { count => 1, ill_requests => [ sample_request() ] } ), json_response( 500, undef ) ]
    ],
    [
        qr/not valid JSON/,
        [ json_response( 200, { count => 1, ill_requests => [ sample_request() ] } ), HTTP::Response->new( 200, 'OK', undef, '<html>' ) ]
    ],
    [ qr/does not know order/, [ json_response( 200, { count => 0, ill_requests => [] } ) ] ],
);
for my $f (@failures) {
    my ( $re, $a ) = @$f;
    @answers = @$a;
    throws_ok { $client->update( 'Tst', '9001', 'read' ) } $re, "update dies: $re";
    unlike( $@, qr/testkey/, '... without the key in the message' );
}

throws_ok { $client->get( 'Nope', 'x' ) } qr/No Libris API key is configured for sigil Nope/, 'unknown sigil';
unlike( $@, qr/testkey/, '... without the key in the message' );

# --- get failures
for my $answer ( json_response( 500, undef ), HTTP::Response->new( 200, 'OK', undef, '<html>' ) ) {
    @answers = ($answer);
    throws_ok { $client->get( 'Tst', 'x' ) } qr/Libris GET .* (?:failed: 500|not valid JSON)/, 'get dies on a bad answer';
    unlike( $@, qr/testkey/, '... without the key in the message' );
}

# --- no sigil: dies before any request, cleanly
{
    my $before = @sent;
    my $nosigil = $class->new( { config => { libris_key => 'testkey', libris_api_url => 'http://libris.test/api' } } );
    my $warned = 0;
    local $SIG{__WARN__} = sub { $warned++ };
    throws_ok { $nosigil->get( undef, 'illrequests/__sigil__/x' ) } qr/^No Libris sigil is configured$/, 'get without a sigil dies';
    throws_ok { $nosigil->get( '', 'x' ) } qr/No Libris sigil is configured/, '... also for an empty sigil';
    is( $warned, 0, '... with no warnings' );
    is( scalar(@sent), $before, '... and sends nothing' );
    unlike( $@, qr/testkey/, '... without the key in the message' );
}

# --- single-sigil legacy config
my $legacy = $class->new( { config => { libris_sigil => 'Old', libris_key => 'oldkey', libris_api_url => 'http://libris.test/api' } } );
@answers = ( json_response( 200, {} ) );
$legacy->get( 'Old', 'x' );
is( $sent[-1]->header('api-key'), 'oldkey', 'libris_key is used when libris_sigil matches' );

# --- a hanging Libris must not hold the poll (and its transaction) for LWP's 180 seconds
{
    my @timeouts;
    @answers = ( json_response( 200, {} ), json_response( 200, { ill_requests => [ { last_modified => 'x' } ] } ), json_response( 200, {} ) );
    $ua->redefine( request => sub { my ( $self, $req ) = @_; push @timeouts, $self->timeout; push @sent, $req; return shift @answers } );
    $client->get( 'Tst', 'x' );
    $client->update( 'Tst', '9001', 'read', {} );
    is_deeply( [ sort { $a <=> $b } keys %{ { map { $_ => 1 } @timeouts } } ], [30], 'every call to Libris has a timeout of 30 seconds' ) or diag explain \@timeouts;
}

done_testing;

#!/usr/bin/perl

=pod

=head1 libris_api

The calls to the Libris API: URLs, the API key header, the update POST, and what
happens when Libris answers badly. No network is used.

=cut

use Modern::Perl;
use Test::More;
use Test::MockModule;
use HTTP::Response;
use JSON qw( encode_json );
use Test::Exception;

use Koha::Database;
use Koha::ILL::Request::Attribute;
use t::lib::TestBuilder;
use lib 't/lib';
use LibrisTestHelper qw( libris_config sample_request reset_plugin_state );

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;
reset_plugin_state();

my $ns     = 'Koha::Plugin::Com::OpenFifth::Libris';
my $config = libris_config( { libris_api_url => 'http://libris.test/api' } );

my ( @sent, $response );
my $ua = Test::MockModule->new('LWP::UserAgent');
$ua->redefine( request => sub { my ( $self, $req ) = @_; push @sent, $req; return $response } );

sub json_response {
    my ( $code, $data ) = @_;
    return HTTP::Response->new( $code, 'x', undef, defined $data ? encode_json($data) : '' );
}

# --- get_data
$response = json_response( 200, { count => 1, ill_requests => [ sample_request() ] } );
my %c    = ( %$config, libris_sigil => 'Tst', libris_key => 'secret' );
my $data = $ns->can('get_data')->( \%c, 'illrequests/__sigil__/outgoing?start_date=2026-01-01' );
is(
    $sent[-1]->uri, 'http://libris.test/api/illrequests/Tst/outgoing?start_date=2026-01-01',
    '__sigil__ is replaced and the configured API URL is used'
);
is( $sent[-1]->header('api-key'), 'secret', 'The API key is sent in the api-key header' );
is( $sent[-1]->method,            'GET',    'It is a GET' );
is( $data->{count},               1,        'The decoded JSON is returned' );

# --- get_data failures
$response = json_response( 503, undef );
throws_ok { $ns->can('get_data')->( \%c, 'illrequests/__sigil__/outgoing' ) } qr/failed: 503/,
    'An HTTP error is an error, with the status';
$response = HTTP::Response->new( 200, 'OK', undef, '<html>maintenance</html>' );
throws_ok { $ns->can('get_data')->( \%c, 'x' ) } qr/not valid JSON/, 'An answer that is not JSON is an error';
$response = HTTP::Response->new( 200, 'OK', undef, '[1,2]' );
throws_ok { $ns->can('get_data')->( \%c, 'x' ) } qr/not valid JSON/, '... and so is JSON that is not an object';
$response = json_response( 200, { count => 0, ill_requests => [] } );
lives_ok { $ns->can('get_data')->( \%c, 'x' ) } 'An empty answer (count 0) is not an error';
$response = json_response( 200, { count => 1, ill_requests => [ sample_request() ] } );

# --- fetch_request
my $req = $ns->can('fetch_request')->( $config, 'Tst', '9001' );
is( $req->{lf_number}, '9001',                                        'fetch_request returns the request' );
is( $sent[-1]->uri,    'http://libris.test/api/illrequests/Tst/9001', '... asking for the order as that sigil' );
is( $sent[-1]->header('api-key'), 'testkey',                          '... with the key of that sigil' );

$response = json_response( 200, { count => 0, ill_requests => [] } );
is( $ns->can('fetch_request')->( $config, 'Tst', '1' ), undef, 'A request Libris does not have is undef' );
$response = json_response( 500, undef );
throws_ok { $ns->can('fetch_request')->( $config, 'Tst', '1' ) }
qr/Libris GET http:\/\/libris\.test\/api\/illrequests\/Tst\/1 failed: 500/,
    'A server error dies with the URL and status, so it is not mistaken for "no such request"';
@sent = ();
is( $ns->can('fetch_request')->( $config, 'Nope', '1' ), undef, 'A sigil without a key is undef' );
is( scalar(@sent),                                       0,     '... without calling Libris' );

# --- _update_libris
my $request = $builder->build_object(
    { class => 'Koha::ILL::Requests', value => { backend => 'Libris', orderid => '9001', status => 'IN_UTEL' } } );
Koha::ILL::Request::Attribute->new( { illrequest_id => $request->id, type => 'requesting_library', value => 'Tst' } )
    ->store;
@sent = ();
my @answers = (
    json_response(
        200, { count => 1, ill_requests => [ sample_request( { last_modified => '2026-11-30 10:00:00' } ) ] }
    ),
    json_response(
        200,
        { update_action => 'read', update_success => 1, update_message => 'ok', ill_requests => [ sample_request() ] }
    )
);
$ua->redefine( request => sub { my ( $self, $r ) = @_; push @sent, $r; return shift @answers } );
my $res = $ns->can('_update_libris')->( $request, 'read' );
is( scalar(@sent), 2, 'An update first fetches the request (for its timestamp), then posts' );
my $post = $sent[1];
is( $post->method, 'POST',                                        'The update is a POST' );
is( $post->uri,    'http://libris.test/api/illrequests/Tst/9001', '... to the request, as the sigil stored on it' );
is( $post->header('api-key'), 'testkey',                          '... with that sigil\'s key' );
like(
    $post->content, qr/^action=read&timestamp=2026-11-30 10:00:00$/,
    '... with the action and the timestamp from Libris'
);
ok( $res->is_success, 'The response is returned' );
is(
    $request->extended_attributes->find( { type => 'last_modified' } )->value, '2026-11-30 10:00:00',
    'The request gets the last_modified Libris reports (the attribute is created if missing)'
);

# Libris can refuse with an HTTP 200
sub answers {
    my @a = @_;
    $ua->redefine( request => sub { my ( $self, $r ) = @_; push @sent, $r; return shift @a } );
}
answers(
    json_response( 200, { count => 1, ill_requests => [ sample_request() ] } ),
    json_response( 200, { update_success => 0, update_message => 'Timestamp is out of date', ill_requests => [] } )
);
throws_ok { $ns->can('_update_libris')->( $request, 'read' ) }
qr/did not accept 'read' for order 9001: Timestamp is out of date/,
    'update_success false is an error, with the reason Libris gives';
answers( json_response( 200, { count => 1, ill_requests => [ sample_request() ] } ), json_response( 500, undef ) );
throws_ok { $ns->can('_update_libris')->( $request, 'read' ) } qr/POST .* failed: 500/,
    'An HTTP error on the update is an error';
answers(
    json_response( 200, { count => 1, ill_requests => [ sample_request() ] } ),
    HTTP::Response->new( 200, 'OK', undef, 'not json' )
);
throws_ok { $ns->can('_update_libris')->( $request, 'read' ) } qr/not valid JSON/,
    'A non-JSON answer to the update is an error';
answers( json_response( 200, { count => 0, ill_requests => [] } ) );
throws_ok { $ns->can('_update_libris')->( $request, 'read' ) } qr/Libris does not know order 9001/,
    'An order Libris does not know is an error (and does not exit)';
my $no_sigil = $builder->build_object(
    { class => 'Koha::ILL::Requests', value => { backend => 'Libris', orderid => '9002', status => 'IN_UTEL' } } );
throws_ok { $ns->can('_update_libris')->( $no_sigil, 'read' ) } qr/no requesting_library attribute/,
    'A request without requesting_library says so';
my $other_sigil = $builder->build_object(
    { class => 'Koha::ILL::Requests', value => { backend => 'Libris', orderid => '9003', status => 'IN_UTEL' } } );
Koha::ILL::Request::Attribute->new(
    { illrequest_id => $other_sigil->id, type => 'requesting_library', value => 'NoSuchSigil' } )->store;
throws_ok { $ns->can('_update_libris')->( $other_sigil, 'read' ) }
qr/No Libris API key is configured for sigil NoSuchSigil/, 'A sigil without a key says so';
{
    my @w;
    local $SIG{__WARN__} = sub { push @w, @_ };
    answers(
        json_response( 200, { count => 1, ill_requests => [ sample_request() ] } ),
        json_response(
            200, { update_success => 1, ill_requests => [ sample_request( { status => 'Okänd status' } ) ] }
        )
    );
    my $status_before = $request->status;
    $ns->can('_update_libris')->( $request, 'read' );
    is( $request->status, $status_before, 'A status Koha does not know leaves the status alone' );
    like( "@w", qr/status Koha does not know/, '... and says so' );
}

# The key must not end up in the error log
my @warnings;
{
    local $SIG{__WARN__}     = sub { push @warnings, @_ };
    local $ENV{LIBRIS_DEBUG} = 1;
    answers(
        json_response( 200, { count => 1, ill_requests => [ sample_request() ] } ),
        json_response(
            200,
            {
                update_action => 'read', update_success => 1, update_message => 'ok',
                ill_requests  => [ sample_request() ]
            }
        )
    );
    $ns->can('_update_libris')->( $request, 'read' );
}
unlike( "@warnings", qr/testkey/, 'The API key is not logged, even in debug mode' );

# --- get_data_by_mode, get_request_data
$ua->redefine( request => sub { my ( $self, $req ) = @_; push @sent, $req; return $response } );
$response = json_response( 200, { count => 0, ill_requests => [] } );
$ns->can('get_data_by_mode')->( \%c, 'outgoing', 'start_date=2026-01-01&end_date=2026-01-02' );
is(
    $sent[-1]->uri, 'http://libris.test/api/illrequests/Tst/outgoing?start_date=2026-01-01&end_date=2026-01-02',
    'get_data_by_mode adds the query'
);
$ns->can('get_data_by_mode')->( \%c, 'recent' );
is( $sent[-1]->uri, 'http://libris.test/api/illrequests/Tst/recent', '... or not' );
$ns->can('get_request_data')->( \%c, '9001' );
is( $sent[-1]->uri, 'http://libris.test/api/illrequests/Tst/9001', 'get_request_data asks for one order' );

# --- get_record_from_libris (the SRU service, not the ILL API)
$ua->redefine( request => sub { my ( $self, $req ) = @_; push @sent, $req; return $response } );
my $xml =
    '<searchRetrieveResponse><records><record><recordData><record xmlns="http://www.loc.gov/MARC21/slim" type="Bibliographic">'
    . '<leader>00000nam a2200000 a 4500</leader><controlfield tag="001">12345</controlfield>'
    . '<datafield tag="245" ind1=" " ind2=" "><subfield code="a">Boken</subfield></datafield>'
    . '<datafield tag="852" ind1=" " ind2=" "><subfield code="b">Tst</subfield></datafield>'
    . '<datafield tag="887" ind1=" " ind2=" "><subfield code="a">intern</subfield></datafield>'
    . '</record></recordData></record></records></searchRetrieveResponse>';
$response = HTTP::Response->new( 200, 'OK', [ 'Content-Type' => 'text/xml; charset=utf-8' ], $xml );
my $record = $ns->can('get_record_from_libris')->('12345');
is( $record->subfield( '245', 'a' ), 'Boken', 'A record from Libris is parsed' );
like( $sent[-1]->uri, qr/rec\.recordIdentifier=12345/, '... looked up by identifier' );
ok( !$record->field('852') && !$record->field('887'), 'Fields that are internal to Libris are removed' );
$response = HTTP::Response->new( 200, 'OK', [ 'Content-Type' => 'text/xml' ], '<searchRetrieveResponse/>' );
is( $ns->can('get_record_from_libris')->('1'), undef, 'No record in the answer is undef: Libris does not have it' );
$response = HTTP::Response->new( 503, 'Unavailable' );
throws_ok { $ns->can('get_record_from_libris')->('1') } qr/SRU GET .* failed: 503/,
    'Libris being unreachable is an error, not "no record"';

$schema->storage->txn_rollback;
done_testing();

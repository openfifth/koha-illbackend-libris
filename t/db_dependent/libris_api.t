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

sub json_response { my ( $code, $data ) = @_; return HTTP::Response->new( $code, 'x', undef, defined $data ? encode_json($data) : '' ) }

# --- get_data
$response = json_response( 200, { count => 1, ill_requests => [ sample_request() ] } );
my %c = ( %$config, libris_sigil => 'Tst', libris_key => 'secret' );
my $data = $ns->can('get_data')->( \%c, 'illrequests/__sigil__/outgoing?start_date=2026-01-01' );
is( $sent[-1]->uri, 'http://libris.test/api/illrequests/Tst/outgoing?start_date=2026-01-01', '__sigil__ is replaced and the configured API URL is used' );
is( $sent[-1]->header('api-key'), 'secret', 'The API key is sent in the api-key header' );
is( $sent[-1]->method, 'GET', 'It is a GET' );
is( $data->{count}, 1, 'The decoded JSON is returned' );

# --- fetch_request
my $req = $ns->can('fetch_request')->( $config, 'Tst', '9001' );
is( $req->{lf_number}, '9001', 'fetch_request returns the request' );
is( $sent[-1]->uri, 'http://libris.test/api/illrequests/Tst/9001', '... asking for the order as that sigil' );
is( $sent[-1]->header('api-key'), 'testkey', '... with the key of that sigil' );

$response = json_response( 200, { count => 0, ill_requests => [] } );
is( $ns->can('fetch_request')->( $config, 'Tst', '1' ), undef, 'A request Libris does not have is undef' );
$response = json_response( 500, undef );
{
    local $SIG{__WARN__} = sub { };
    is( $ns->can('fetch_request')->( $config, 'Tst', '1' ), undef, 'A server error is undef, not a crash' );
}
@sent = ();
is( $ns->can('fetch_request')->( $config, 'Nope', '1' ), undef, 'A sigil without a key is undef' );
is( scalar(@sent), 0, '... without calling Libris' );

# --- _update_libris
my $request = $builder->build_object( { class => 'Koha::ILL::Requests', value => { backend => 'Libris', orderid => '9001', status => 'IN_UTEL' } } );
Koha::ILL::Request::Attribute->new( { illrequest_id => $request->id, type => 'requesting_library', value => 'Tst' } )->store;
@sent = ();
my @answers = ( json_response( 200, { count => 1, ill_requests => [ sample_request( { last_modified => '2026-11-30 10:00:00' } ) ] } ), json_response( 200, { update_action => 'read', update_success => 1, update_message => 'ok', ill_requests => [ sample_request() ] } ) );
$ua->redefine( request => sub { my ( $self, $r ) = @_; push @sent, $r; return shift @answers } );
my $res = $ns->can('_update_libris')->( $request, 'read' );
is( scalar(@sent), 2, 'An update first fetches the request (for its timestamp), then posts' );
my $post = $sent[1];
is( $post->method, 'POST', 'The update is a POST' );
is( $post->uri, 'http://libris.test/api/illrequests/Tst/9001', '... to the request, as the sigil stored on it' );
is( $post->header('api-key'), 'testkey', '... with that sigil\'s key' );
like( $post->content, qr/^action=read&timestamp=2026-11-30 10:00:00$/, '... with the action and the timestamp from Libris' );
ok( $res->is_success, 'The response is returned' );
is( $request->extended_attributes->find( { type => 'last_modified' } )->value, '2026-11-30 10:00:00', 'The request gets the last_modified Libris reports (the attribute is created if missing)' );

# The key must not end up in the error log
my @warnings;
{
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    local $ENV{LIBRIS_DEBUG} = 1;
    @answers = ( json_response( 200, { count => 1, ill_requests => [ sample_request() ] } ), json_response( 200, { update_action => 'read', update_success => 1, update_message => 'ok', ill_requests => [ sample_request() ] } ) );
    $ns->can('_update_libris')->( $request, 'read' );
}
unlike( "@warnings", qr/testkey/, 'The API key is not logged, even in debug mode' );

# --- get_data_by_mode, get_request_data
$ua->redefine( request => sub { my ( $self, $req ) = @_; push @sent, $req; return $response } );
$response = json_response( 200, { count => 0, ill_requests => [] } );
$ns->can('get_data_by_mode')->( \%c, 'outgoing', 'start_date=2026-01-01&end_date=2026-01-02' );
is( $sent[-1]->uri, 'http://libris.test/api/illrequests/Tst/outgoing?start_date=2026-01-01&end_date=2026-01-02', 'get_data_by_mode adds the query' );
$ns->can('get_data_by_mode')->( \%c, 'recent' );
is( $sent[-1]->uri, 'http://libris.test/api/illrequests/Tst/recent', '... or not' );
$ns->can('get_request_data')->( \%c, '9001' );
is( $sent[-1]->uri, 'http://libris.test/api/illrequests/Tst/9001', 'get_request_data asks for one order' );

# --- get_record_from_libris (the SRU service, not the ILL API)
my $sru = Test::MockModule->new($ns);
my $url;
my $xml = '<searchRetrieveResponse><records><record><recordData><record xmlns="http://www.loc.gov/MARC21/slim" type="Bibliographic">'
    . '<leader>00000nam a2200000 a 4500</leader><controlfield tag="001">12345</controlfield>'
    . '<datafield tag="245" ind1=" " ind2=" "><subfield code="a">Boken</subfield></datafield>'
    . '<datafield tag="852" ind1=" " ind2=" "><subfield code="b">Tst</subfield></datafield>'
    . '<datafield tag="887" ind1=" " ind2=" "><subfield code="a">intern</subfield></datafield>'
    . '</record></recordData></record></records></searchRetrieveResponse>';
$sru->redefine( get => sub { $url = shift; return $xml } );
my $record = $ns->can('get_record_from_libris')->('12345');
is( $record->subfield( '245', 'a' ), 'Boken', 'A record from Libris is parsed' );
like( $url, qr/rec\.recordIdentifier=12345/, '... looked up by identifier' );
ok( !$record->field('852') && !$record->field('887'), 'Fields that are internal to Libris are removed' );
$xml = '<searchRetrieveResponse/>';
is( $ns->can('get_record_from_libris')->('1'), undef, 'No record in the answer is undef' );
$xml = undef;
is( $ns->can('get_record_from_libris')->('1'), undef, 'No answer is undef' );

$schema->storage->txn_rollback;
done_testing();

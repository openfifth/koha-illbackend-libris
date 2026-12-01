#!/usr/bin/perl

=pod

=head1 process_requests

Creating and updating Koha ILL requests from the data the Libris API returns:
requests we place (IN_) and requests we receive (OUT_).

=cut

use Modern::Perl;
use utf8;
use Test::More;
use Test::MockModule;

use t::lib::TestBuilder;
use Koha::Database;
use Koha::Holds;
use Koha::ILL::Comments;
use Koha::ILL::Requests;
use Koha::Items;
use Koha::Patrons;
use lib 't/lib';
use LibrisTestHelper qw( libris_config sample_request reset_plugin_state );

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;
reset_plugin_state();

use_ok('Koha::Plugin::Com::OpenFifth::Libris::Processor::Base');
my $processor = Koha::Plugin::Com::OpenFifth::Libris::Processor::Base->new('Test');

my $patron = $builder->build_object( { class => 'Koha::Patrons', value => { cardnumber => 'LIBTESTCARD2' } } );
libris_config( { subfields_for_942 => { n => 1 } } );
my $config = $processor->config_for_sigil('Tst');

sub process { my ( $req, $opts ) = @_; $processor->process_requests( $config, { count => 1, ill_requests => [$req] }, $opts ) }
sub request { Koha::ILL::Requests->find( { orderid => shift } ) }
sub attr    { my ( $r, $t ) = @_; my $a = $r->extended_attributes->find( { type => $t } ); $a ? $a->value : undef }

# --- A request we placed: new
process( sample_request( { user_id => 'LIBTESTCARD2' } ), { mode => 'outgoing' } );
my $request = request('9001');
ok( $request, 'A request is created' );
is( $request->status, 'IN_UTEL', 'Status is IN_ plus the translated Libris status' );
is( $request->backend, 'Libris', 'Backend is Libris' );
is( $request->borrowernumber, $patron->borrowernumber, 'The patron is found from user_id (cardnumber)' );
is( $request->medium, 'Lån', 'Medium is the media type' );

my $items = Koha::Items->search( { biblionumber => $request->biblio_id } );
is( $items->count, 1, 'An item is created' );
my $item = $items->next;
is( $item->itype, $config->{ill_itemtype}, '... with the ILL item type' );
is( $item->itemcallnumber, 'Fjärrlån', '... and the ILL call number' );
is( Koha::Holds->search( { biblionumber => $request->biblio_id, borrowernumber => $patron->borrowernumber } )->count, 1, 'A hold is placed for the patron' );
like( $request->biblio->metadata->record->subfield( '942', 'n' ), qr/^1$/, 'subfields_for_942 are added to 942' );

is( attr( $request, 'lf_number' ), '9001', 'lf_number is saved as an attribute' );
is( attr( $request, 'requesting_library' ), 'Tst', '... and requesting_library' );
is( attr( $request, 'type' ), 'Lån', 'media_type is also saved as "type"' );
is( attr( $request, 'receiving_library_name' ), 'Testbib', 'receiving_library is flattened into attributes' );
is( attr( $request, 'recipients_1_library_code' ), 'Zzz', 'recipients are flattened into attributes' );
is( attr( $request, 'author' ), 'Öberg, Ä', 'Non-ASCII attribute values are kept' );

# --- The same request again, with a new status: updated, not duplicated
process( sample_request( { user_id => 'LIBTESTCARD2', status => 'Levererad' } ), { mode => 'outgoing' } );
is( Koha::ILL::Requests->search( { orderid => '9001' } )->count, 1, 'The same order does not create a second request' );
is( request('9001')->status, 'IN_LEV', 'The status is updated' );
is( Koha::Holds->search( { biblionumber => $request->biblio_id } )->count, 1, 'No second hold is placed' );
my $comments = Koha::ILL::Comments->search( { illrequest_id => $request->illrequest_id } );
is( $comments->count, 1, 'A comment is added when the status changes' );
like( $comments->next->comment, qr/Status ändrad från .* till .*/, '... naming both statuses' );

# --- Finished requests are left alone
request('9001')->status('IN_AVSL')->store;
process( sample_request( { user_id => 'LIBTESTCARD2', status => 'Uteliggande' } ), { mode => 'outgoing' } );
is( request('9001')->status, 'IN_AVSL', 'A closed request (IN_AVSL) is not touched' );

# --- Dry run, and requests without a request_id
process( sample_request( { lf_number => '9002', request_id => 'Tst-9002', user_id => 'LIBTESTCARD2' } ), { mode => 'outgoing', dry_run => 1 } );
ok( !request('9002'), 'dry_run saves nothing' );
process( sample_request( { lf_number => '9003', request_id => '' } ), { mode => 'outgoing' } );
ok( !request('9003'), 'A request without request_id is skipped' );

# --- Direction: another library being active makes it ours (IN_) without outgoing mode
process( sample_request( { lf_number => '9004', request_id => 'Tst-9004', user_id => 'LIBTESTCARD2', active_library => 'Zzz' } ), { mode => 'recent' } );
is( request('9004')->status, 'IN_UTEL', 'Another active library means we placed the request (IN_)' );
# ... and the direction can be forced, as Refresh does
process( sample_request( { lf_number => '9005', request_id => 'Tst-9005', user_id => 'LIBTESTCARD2', active_library => 'Tst' } ), { mode => 'recent', direction => 'IN' } );
is( request('9005')->status, 'IN_UTEL', 'direction => IN overrides what the data says' );

# --- A request we received (OUT_): the receiving library becomes a patron, no hold
my $libris = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris');
$libris->redefine( get_data => sub { return { libraries => [ { name => 'Testbib', address1 => 'Gatan 1', address2 => 'Hus', city => 'Stad', zip_code => '12345' } ] } } );
my $lib_code = 'LIBTESTZ' . int( rand(100000) );    # not a library that is in the database already
my $to_us = sub { sample_request( { lf_number => '9006', request_id => 'Tst-9006', active_library => 'Tst', bib_id => '', receiving_library => { name => 'Testbib', library_code => $lib_code } } ) };
process( $to_us->(), { mode => 'recent' } );
my $out = request('9006');
is( $out->status, 'OUT_UTEL', 'A request for us to fill is OUT_ (an empty bib_id gives a minimal record)' );
my $library = Koha::Patrons->find( { cardnumber => $lib_code } );
ok( $library, 'The receiving library is added as a patron' );
is( $library->categorycode, $config->{partner_code}, '... in the partner category' );
is( $library->surname, 'Testbib', '... named after the library' );
is( Koha::Holds->search( { borrowernumber => $library->borrowernumber } )->count, 0, 'No hold is placed for a request we received' );

# The same library again: not added twice, and only changed if update_library_data is 1
$libris->redefine( get_data => sub { return { libraries => [ { name => 'Nytt namn', address1 => 'Gatan 2' } ] } } );
my $call = sub { Koha::Plugin::Com::OpenFifth::Libris::upsert_receiving_library( $config, $lib_code ) };
is( $call->()->borrowernumber, $library->borrowernumber, 'An existing library is found, not added again' );
is( $call->()->surname, 'Testbib', '... and left alone when update_library_data is not set' );
$config->{update_library_data} = 1;
is( $call->()->surname, 'Nytt namn', '... but updated when update_library_data is 1' );

$schema->storage->txn_rollback;
done_testing();

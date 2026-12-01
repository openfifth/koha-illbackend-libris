#!/usr/bin/perl

=pod

=head1 circstatus

The CircStatus processor, and closing a request (close).

=cut

use Modern::Perl;
use Test::More;

use t::lib::TestBuilder;
use t::lib::Mocks;
use DateTime;
use Koha::Biblios;
use Koha::Checkout;
use Koha::Database;
use Koha::ILL::Comments;
use Koha::ILL::Request;
use Koha::ILL::Request::Attribute;
use Koha::ILL::Requests;
use Koha::Items;
use lib 't/lib';
use LibrisTestHelper qw( libris_config reset_plugin_state );

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;
reset_plugin_state();

use_ok('Koha::Plugin::Com::OpenFifth::Libris::Processor::CircStatus');
my $processor = Koha::Plugin::Com::OpenFifth::Libris::Processor::CircStatus->new;

my $config = libris_config();
my $anon   = $builder->build_object( { class => 'Koha::Patrons' } );
t::lib::Mocks::mock_preference( 'AnonymousPatron', $anon->borrowernumber );

# A request with a record and an item, as the import creates them
sub make_request {
    my ( $status, $extra ) = @_;
    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
    my $biblio = $builder->build_sample_biblio( { itemtype => $config->{ill_itemtype} } );
    my $item   = $builder->build_sample_item( { biblionumber => $biblio->biblionumber, itype => $config->{ill_itemtype}, library => $config->{ill_branch} } );
    my $request = $builder->build_object(
        {
            class => 'Koha::ILL::Requests',
            value => { borrowernumber => $patron->borrowernumber, biblio_id => $biblio->biblionumber, backend => 'Libris', status => $status, medium => 'Lån', %{ $extra || {} } },
        }
    );
    Koha::ILL::Request::Attribute->new( { illrequest_id => $request->illrequest_id, type => 'user_id', value => 'secret-id' } )->store;
    return ( $request, $patron, $biblio, $item );
}
sub checkout {
    my ( $item, $patron ) = @_;
    return Koha::Checkout->new( { borrowernumber => $patron->borrowernumber, itemnumber => $item->itemnumber, branchcode => $config->{ill_branch}, issuedate => DateTime->now, date_due => DateTime->now->add( days => 14 ) } )->store;
}
sub status_of { Koha::ILL::Requests->find(shift)->status }

# Received, not yet checked out: nothing changes
my ( $request, $patron, $biblio, $item ) = make_request('IN_ANK');
$processor->run( undef, {} );
is( status_of( $request->id ), 'IN_ANK', 'A received request that has not been checked out stays received' );

# Checked out: on loan, with a comment (and dry run changes nothing)
my $checkout = checkout( $item, $patron );
$processor->run( undef, { dry_run => 1 } );
is( status_of( $request->id ), 'IN_ANK', 'dry_run does not change the status' );
$processor->run( undef, {} );
is( status_of( $request->id ), 'IN_UTL', 'A checked out request is on loan' );
my $comments = Koha::ILL::Comments->search( { illrequest_id => $request->id } );
is( $comments->count, 1, 'A comment records the change' );
is( $comments->next->borrowernumber, $config->{libris_borrowernumber}, '... made by the Libris patron' );

# Still on loan: stays
$processor->run( undef, {} );
is( status_of( $request->id ), 'IN_UTL', 'A request that is still checked out stays on loan' );

# Returned: closed, anonymised, record and item removed
$checkout->delete;
$processor->run( undef, { dry_run => 1 } );
is( status_of( $request->id ), 'IN_UTL', 'dry_run does not close a returned loan' );
$processor->run( undef, {} );
my $closed = Koha::ILL::Requests->find( $request->id );
is( $closed->status, 'IN_AVSL', 'A returned loan is closed' );
is( $closed->borrowernumber, $anon->borrowernumber, '... and anonymised' );
ok( !Koha::Biblios->find( $biblio->biblionumber ), '... the record is deleted' );
ok( !Koha::Items->find( $item->itemnumber ), '... and so is the item' );
my $attr = $closed->extended_attributes->find( { type => 'user_id' } );
is( $attr->value, '', '... and personal attributes are blanked' );

# close() on a copy (Kopia): the request can be deleted outright
my ( $copy, undef, $copy_biblio ) = make_request( 'IN_ANK', { medium => 'Kopia' } );
my $kopia_config = libris_config( { delete_article_request_on_close => 1 } );
my $plugin = Koha::Plugin::Com::OpenFifth::Libris->new( { enable_plugins => 1 } );
my $result = $plugin->close( { other => { stage => 'commit' }, request => $copy } );
is( $result->{next}, 'illlist', 'Closing a copy with delete_article_request_on_close goes back to the list' );
ok( !Koha::ILL::Requests->find( $copy->id ), '... after deleting the request' );

# Anonymous patron is required
t::lib::Mocks::mock_preference( 'AnonymousPatron', '' );
eval { $processor->run( undef, {} ) };
like( $@, qr/AnonymousPatron/, 'The processor refuses to run without AnonymousPatron' );

$schema->storage->txn_rollback;
done_testing();

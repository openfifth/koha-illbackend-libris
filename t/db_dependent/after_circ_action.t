#!/usr/bin/perl

=pod

=head1 after_circ_action

The hook Koha calls after a checkout or a check-in: it moves the request on at
once, the way the CircStatus processor does, and never lets a problem reach the
circulation.

=cut

use Modern::Perl;
use utf8;
use Test::More;
use Test::Warn;
use DateTime;

use t::lib::TestBuilder;
use t::lib::Mocks;
use Koha::Biblios;
use Koha::Checkout;
use Koha::Database;
use Koha::ILL::Request::Attribute;
use Koha::ILL::Requests;
use lib 't/lib';
use LibrisTestHelper qw( plugin libris_config reset_plugin_state );

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;
reset_plugin_state();

my $config = libris_config();
my $plugin = plugin();
my $anon   = $builder->build_object( { class => 'Koha::Patrons' } );
t::lib::Mocks::mock_preference( 'AnonymousPatron', $anon->borrowernumber );

sub make_request {
    my ( $status, $extra ) = @_;
    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
    my $biblio = $builder->build_sample_biblio( { itemtype => $config->{ill_itemtype} } );
    my $item   = $builder->build_sample_item(
        { biblionumber => $biblio->biblionumber, itype => $config->{ill_itemtype}, library => $config->{ill_branch} } );
    my $request = $builder->build_object(
        {
            class => 'Koha::ILL::Requests',
            value => {
                borrowernumber => $patron->borrowernumber, biblio_id => $biblio->biblionumber, backend => 'Libris',
                status         => $status,                 medium    => 'Lån',                 %{ $extra || {} }
            },
        }
    );
    return ( $request, $patron, $biblio, $item );
}

# What Koha hands the hook: the checkout concerned
sub checkout {
    my ( $item, $patron ) = @_;
    return Koha::Checkout->new(
        {
            borrowernumber => $patron->borrowernumber, itemnumber => $item->itemnumber,
            branchcode     => $config->{ill_branch},   issuedate  => DateTime->now,
            date_due       => DateTime->now->add( days => 14 )
        }
    )->store;
}
sub status_of { Koha::ILL::Requests->find(shift)->status }
sub hook      { my ( $action, $co ) = @_; $plugin->after_circ_action( { action => $action, payload => { checkout => $co } } ) }

# Checkout: received becomes on loan
my ( $request, $patron, $biblio, $item ) = make_request('IN_ANK');
my $co = checkout( $item, $patron );
hook( 'checkout', $co );
is( status_of( $request->id ), 'IN_UTL', 'A checkout moves a received request to on loan' );

# Check-in: closed at once by default
$co->delete;
hook( 'checkin', $co );
my $closed = Koha::ILL::Requests->find( $request->id );
is( $closed->status,         'IN_AVSL',             'A check-in closes the request' );
is( $closed->borrowernumber, $anon->borrowernumber, '... anonymised' );
ok( !Koha::Biblios->find( $biblio->biblionumber ), '... and the record is gone' );

# close_on_return = 0: it stops at returned
plugin()->save_config( { %$config, close_on_return => 0 } );
my ( $kept, $kept_patron, undef, $kept_item ) = make_request('IN_UTL');
hook( 'checkin', Koha::Checkout->new( { borrowernumber => $kept_patron->borrowernumber, itemnumber => $kept_item->itemnumber } ) );
is( status_of( $kept->id ), 'IN_RET', 'With close_on_return 0 a check-in leaves it at returned' );
plugin()->save_config($config);

# Things the hook leaves alone
my ( $other, $other_patron, undef, $other_item ) = make_request('IN_UTL');
hook( 'renew', Koha::Checkout->new( { borrowernumber => $other_patron->borrowernumber, itemnumber => $other_item->itemnumber } ) );
is( status_of( $other->id ), 'IN_UTL', 'Other circulation actions do nothing' );
my ( $foreign, $foreign_patron, undef, $foreign_item ) = make_request( 'IN_UTL', { backend => 'Other' } );
hook( 'checkin', Koha::Checkout->new( { borrowernumber => $foreign_patron->borrowernumber, itemnumber => $foreign_item->itemnumber } ) );
is( status_of( $foreign->id ), 'IN_UTL', 'A request of another backend is left alone' );
my $stranger = $builder->build_object( { class => 'Koha::Patrons' } );
hook( 'checkin', Koha::Checkout->new( { borrowernumber => $stranger->borrowernumber, itemnumber => $other_item->itemnumber } ) );
is( status_of( $other->id ), 'IN_UTL', 'A check-in by another patron does not touch the request' );
is( $plugin->after_circ_action( { action => 'checkin' } ), undef, 'A call without a checkout does nothing' );

# A problem is logged, not thrown, and nothing is half done
t::lib::Mocks::mock_preference( 'AnonymousPatron', '' );
warning_like { hook( 'checkin', Koha::Checkout->new( { borrowernumber => $other_patron->borrowernumber, itemnumber => $other_item->itemnumber } ) ) }
qr/illrequest_id=\d+: .*AnonymousPatron/, 'A failure is a warning, not an exception';
is( status_of( $other->id ), 'IN_UTL', '... and the request is as it was (the transaction was rolled back)' );

$schema->storage->txn_rollback;
done_testing();

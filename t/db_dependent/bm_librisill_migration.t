#!/usr/bin/perl

=pod

=head1 bm_librisill_migration

Importing the settings of the bm_librisill plugin, and adopting the items it
created as Libris ILL requests.

=cut

use Modern::Perl;
use utf8;
use Test::More;
use Test::MockModule;
use Test::Exception;

use t::lib::TestBuilder;
use Koha::Database;
use Koha::Holds;
use Koha::ILL::Requests;
use Koha::Items;
use lib 't/lib';
use LibrisTestHelper qw( plugin libris_config sample_request reset_plugin_state );

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;
reset_plugin_state();

my $class = 'Koha::Plugin::Com::OpenFifth::Libris';
my $bm    = 'Koha::Plugin::Com::BM::BM_librisill';
sub bm_setting { $schema->resultset('PluginData')->create( { plugin_class => $bm, plugin_key => $_[0], plugin_value => $_[1] } ) }

# --- Settings
throws_ok { plugin()->import_bm_config } qr/no saved configuration/, 'Importing fails when bm_librisill has no settings';

my $bm_itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );
bm_setting( apikeys    => "Tst : bmkey1\nAbc : bmkey2\n" );
bm_setting( itemtype   => $bm_itemtype->itemtype );
bm_setting( notforloan => '0' );

my $plugin = plugin();
$plugin->save_config( { libraries => { Tst => { libris_key => 'ourkey' } }, ill_notforloan => 3 } );
my $merged = $plugin->import_bm_config;
is( $merged->{libraries}{Tst}{libris_key}, 'ourkey', 'A key that is already configured is not overwritten' );
is( $merged->{libraries}{Abc}{libris_key}, 'bmkey2', 'A sigil from bm_librisill is added with its key' );
is( $merged->{ill_itemtype}, $bm_itemtype->itemtype, 'The item type is copied' );
is( $merged->{ill_notforloan}, 3, 'An existing not for loan status is kept' );
is( $merged->{ill_callnumber}, 'FJÄRRLÅN', 'The call number bm_librisill uses is set' );
is_deeply( plugin()->get_config, $merged, '... and the result is saved' );

# --- Items
reset_plugin_state();
bm_setting( itemtype => $bm_itemtype->itemtype );
my $config = libris_config();

my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
sub bm_item {
    my ($order) = @_;
    my $biblio = $builder->build_sample_biblio;
    my $item = $builder->build_sample_item( { biblionumber => $biblio->biblionumber, itype => $bm_itemtype->itemtype, library => $config->{ill_branch}, itemnotes_nonpublic => $order } );
    return ( $biblio, $item );
}
my ( $biblio1, $item1 ) = bm_item('7001');
my ( $biblio2, $item2 ) = bm_item('7002');    # unknown to Libris
Koha::Holds->search( { biblionumber => $biblio1->biblionumber } )->delete;
$builder->build_object( { class => 'Koha::Holds', value => { borrowernumber => $patron->borrowernumber, biblionumber => $biblio1->biblionumber, itemnumber => $item1->itemnumber } } );
my $unrelated = $builder->build_sample_item( { itype => $config->{ill_itemtype}, itemnotes_nonpublic => '7003' } );    # not a bm_librisill item

my $libris = Test::MockModule->new($class);
my @asked;
$libris->redefine(
    fetch_request => sub {
        my ( $c, $sigil, $order ) = @_;
        push @asked, "$sigil/$order";
        return $order eq '7001' && $sigil eq 'Tst' ? sample_request( { lf_number => '7001', request_id => 'Tst-7001', status => 'Levererad', bib_id => 'BIB7001', active_library => 'Zzz' } ) : undef;
    }
);

my @report = $class->can('migrate_from_bm')->( $config, { dry_run => 1 } );
my %by_order = map { $_->{orderid} => $_ } @report;
is_deeply( [ sort keys %by_order ], [ '7001', '7002' ], 'Only items of the bm_librisill item type with an order number are considered' );
is( $by_order{7001}{result}, 'would_migrate', 'A dry run reports what it would do' );
is( $by_order{7002}{result}, 'not_found', 'An order Libris does not know is reported' );
ok( !Koha::ILL::Requests->find( { orderid => '7001' } ), 'A dry run creates nothing' );
is( Koha::Items->find( $item1->itemnumber )->itype, $bm_itemtype->itemtype, '... and changes no item' );

@report = $class->can('migrate_from_bm')->($config);
%by_order = map { $_->{orderid} => $_ } @report;
is( $by_order{7001}{result}, 'migrated', 'A real run migrates the order' );
my $request = Koha::ILL::Requests->find( { orderid => '7001' } );
ok( $request, 'An ILL request is created' );
is( $request->backend, 'Libris', '... for the Libris backend' );
is( $request->status, 'IN_LEV', '... with the status from Libris (IN_ since we borrowed it)' );
is( $request->biblio_id, $biblio1->biblionumber, '... attached to the existing record' );
is( $request->borrowernumber, $patron->borrowernumber, '... for the patron who has the hold' );
is( $request->extended_attributes->find( { type => 'lf_number' } )->value, '7001', '... with the Libris data as attributes' );
is( Koha::Items->find( $item1->itemnumber )->itype, $config->{ill_itemtype}, 'The item gets the ILL item type' );
is( Koha::Holds->search( { biblionumber => $biblio1->biblionumber } )->count, 1, 'The hold is kept' );
is( Koha::Items->find( $unrelated->itemnumber )->itype, $config->{ill_itemtype}, 'Other items are left alone' );

# Running again is harmless: the converted item is no longer a bm_librisill item
@report = $class->can('migrate_from_bm')->($config);
is( ( grep { $_->{result} eq 'migrated' } @report ) + 0, 0, 'A second run migrates nothing' );
is( Koha::ILL::Requests->search( { orderid => '7001' } )->count, 1, '... and does not duplicate the request' );

# An order that already has a request is skipped
my ( undef, $item3 ) = bm_item('7001');
@report = $class->can('migrate_from_bm')->($config);
my ($again) = grep { $_->{itemnumber} == $item3->itemnumber } @report;
is( $again->{result}, 'skipped', 'An order that already has a request is skipped' );

# No known item type
reset_plugin_state();
$config = libris_config( { ill_itemtype => undef } );
delete $config->{ill_itemtype};
throws_ok { $class->can('migrate_from_bm')->($config) } qr/No item type known/, 'Without a bm_librisill or configured item type it stops';

$schema->storage->txn_rollback;
done_testing();

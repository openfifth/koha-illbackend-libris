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
use DateTime;
use Koha::Checkout;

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

sub bm_setting {
    $schema->resultset('PluginData')->create( { plugin_class => $bm, plugin_key => $_[0], plugin_value => $_[1] } );
}

# --- Settings
throws_ok { plugin()->import_bm_config } qr/no saved configuration/,
    'Importing fails when bm_librisill has no settings';

my $bm_itemtype = $builder->build_object( { class => 'Koha::ItemTypes' } );
bm_setting( apikeys    => "Tst : bmkey1\nAbc : bmkey2\n" );
bm_setting( itemtype   => $bm_itemtype->itemtype );
bm_setting( notforloan => '0' );

my $plugin = plugin();
$plugin->save_config( { libraries => { Tst => { libris_key => 'ourkey' }, Mine => { libris_key => 'minekey' } }, ill_notforloan => 3, ill_branch => 'KEEP' } );
my $merged = $plugin->import_bm_config;
is( $merged->{libraries}{Tst}{libris_key}, 'bmkey1', 'A key that bm_librisill has replaces the configured one' );
is( $merged->{libraries}{Mine}{libris_key}, 'minekey', '... and a library it does not have is kept' );
is( $merged->{ill_branch}, 'KEEP', '... as is a setting it does not have' );
is( $merged->{libraries}{Abc}{libris_key}, 'bmkey2', 'A sigil from bm_librisill is added with its key' );
is( $merged->{ill_itemtype},               $bm_itemtype->itemtype, 'The item type is copied' );
is( $merged->{ill_notforloan},             0,                      'The not for loan status it has replaces the configured one' );
is( $merged->{ill_callnumber},             'FJÄRRLÅN',             'The call number bm_librisill uses is set' );
is_deeply( plugin()->get_config, $merged, '... and the result is saved' );

# --- Items
reset_plugin_state();
bm_setting( itemtype => $bm_itemtype->itemtype );
my $config = libris_config();

my $patron = $builder->build_object( { class => 'Koha::Patrons' } );

sub bm_item {
    my ($order) = @_;
    my $biblio  = $builder->build_sample_biblio;
    my $item    = $builder->build_sample_item(
        {
            biblionumber => $biblio->biblionumber, itype => $bm_itemtype->itemtype, library => $config->{ill_branch},
            itemnotes_nonpublic => $order
        }
    );
    return ( $biblio, $item );
}
my ( $biblio1, $item1 ) = bm_item('7001');
my ( $biblio2, $item2 ) = bm_item('7002');    # unknown to Libris
Koha::Holds->search( { biblionumber => $biblio1->biblionumber } )->delete;
$builder->build_object(
    {
        class => 'Koha::Holds',
        value => {
            borrowernumber => $patron->borrowernumber, biblionumber => $biblio1->biblionumber,
            itemnumber     => $item1->itemnumber
        }
    }
);
my $unrelated = $builder->build_sample_item( { itype => $config->{ill_itemtype}, itemnotes_nonpublic => '7003' } )
    ;                                         # not a bm_librisill item

my $libris = Test::MockModule->new($class);
my @asked;
my $libris_down = 0;    # switched on in the test of an outage; there is only ever one mock of fetch_request
$libris->redefine(
    fetch_request => sub {
        my ( $c, $sigil, $order ) = @_;
        push @asked, "$sigil/$order";
        die "Libris GET http://libris.test failed: 503 Unavailable\n" if $libris_down;
        return $sigil eq 'Tst' && $order =~ /^(7001|701\d)$/
            ? sample_request(
            {
                lf_number      => $order, request_id => "Tst-$order", status => 'Levererad', bib_id => "BIB$order",
                active_library => 'Zzz'
            }
            )
            : undef;
    }
);

my @report   = $class->can('migrate_from_bm')->( $config, { dry_run => 1 } );
my %by_order = map { $_->{orderid} => $_ } @report;
is_deeply(
    [ sort keys %by_order ], [ '7001', '7002' ],
    'Only items of the bm_librisill item type with an order number are considered'
);
is( $by_order{7001}{result}, 'would_migrate', 'A dry run reports what it would do' );
is( $by_order{7002}{result}, 'not_found',     'An order Libris does not know is reported' );
ok( !Koha::ILL::Requests->find( { orderid => '7001' } ), 'A dry run creates nothing' );
is( Koha::Items->find( $item1->itemnumber )->itype, $bm_itemtype->itemtype, '... and changes no item' );

@report   = $class->can('migrate_from_bm')->($config);
%by_order = map { $_->{orderid} => $_ } @report;
is( $by_order{7001}{result}, 'migrated', 'A real run migrates the order' );
my $request = Koha::ILL::Requests->find( { orderid => '7001' } );
ok( $request, 'An ILL request is created' );
is( $request->backend,        'Libris',                '... for the Libris backend' );
is( $request->status,         'IN_LEV',                '... with the status from Libris (IN_ since we borrowed it)' );
is( $request->biblio_id,      $biblio1->biblionumber,  '... attached to the existing record' );
is( $request->borrowernumber, $patron->borrowernumber, '... for the patron who has the hold' );
is(
    $request->extended_attributes->find( { type => 'lf_number' } )->value, '7001',
    '... with the Libris data as attributes'
);
is( Koha::Items->find( $item1->itemnumber )->itype, $config->{ill_itemtype},     'The item gets the ILL item type' );
is( Koha::Holds->search( { biblionumber => $biblio1->biblionumber } )->count, 1, 'The hold is kept' );
is( Koha::Items->find( $unrelated->itemnumber )->itype, $config->{ill_itemtype}, 'Other items are left alone' );

# Running again is harmless: the converted item is no longer a bm_librisill item
@report = $class->can('migrate_from_bm')->($config);
is( ( grep { $_->{result} eq 'migrated' } @report ) + 0,         0, 'A second run migrates nothing' );
is( Koha::ILL::Requests->search( { orderid => '7001' } )->count, 1, '... and does not duplicate the request' );

# An order that already has a request is skipped
my ( undef, $item3 ) = bm_item('7001');
@report = $class->can('migrate_from_bm')->($config);
my ($again) = grep { $_->{itemnumber} == $item3->itemnumber } @report;
is( $again->{result}, 'skipped', 'An order that already has a request is skipped' );

# --- The stage of the item decides the status
sub staged_item {
    my ( $order,  $note ) = @_;
    my ( $biblio, $item ) = bm_item($order);
    $item->itemnotes_nonpublic($note)->store;
    Koha::Holds->search( { biblionumber => $biblio->biblionumber } )->delete;
    return ( $biblio, $item );
}
sub request_for { Koha::ILL::Requests->find( { orderid => shift } ) }

# on loan: arrived (note starts with +) and checked out
my $reader = $builder->build_object( { class => 'Koha::Patrons' } );
my ( undef, $loan_item ) = staged_item( '7010', '+Zzz 7010' );
Koha::Checkout->new(
    {
        borrowernumber => $reader->borrowernumber, itemnumber => $loan_item->itemnumber,
        branchcode => $config->{ill_branch}, issuedate => DateTime->now, date_due => DateTime->now->add( days => 14 )
    }
)->store;

# arrived, waiting for the patron: arrived with a hold
my ( $wait_biblio, $wait_item ) = staged_item( '7011', '+Zzz 7011' );
my $waiting = $builder->build_object( { class => 'Koha::Patrons' } );
$builder->build_object(
    {
        class => 'Koha::Holds',
        value => {
            borrowernumber => $waiting->borrowernumber, biblionumber => $wait_biblio->biblionumber,
            itemnumber     => $wait_item->itemnumber
        }
    }
);

# returned: arrived, no hold and no checkout, but a checkout in the history
my ( undef, $back_item ) = staged_item( '7012', '+Zzz 7012' );
my $borrower_before = $builder->build_object( { class => 'Koha::Patrons' } );
$builder->build_object(
    {
        class => 'Koha::Old::Checkouts',
        value => {
            borrowernumber => $borrower_before->borrowernumber, itemnumber => $back_item->itemnumber,
            returndate     => '2026-11-01 10:00:00'
        }
    }
);

@report   = $class->can('migrate_from_bm')->( $config, { dry_run => 1 } );
%by_order = map { $_->{orderid} => $_ } @report;
like( $by_order{7010}{detail}, qr/on loan, status IN_UTL/,  'A checked out item is on loan' );
like( $by_order{7011}{detail}, qr/arrived, status IN_ANK/,  'An arrived item with a hold is arrived (IN_ANK)' );
like( $by_order{7012}{detail}, qr/returned, status IN_RET/, 'An arrived item that is back is returned (IN_RET)' );
like(
    $by_order{7012}{detail}, qr/closed by CircStatus unless close_on_return is 0/,
    '... with a warning that it will be closed'
);
my $keep = { %$config, close_on_return => 0 };
my @keep = $class->can('migrate_from_bm')->( $keep, { dry_run => 1 } );
unlike(
    ( grep { $_->{orderid} eq '7012' } @keep )[0]{detail}, qr/closed by CircStatus/,
    'No warning when close_on_return is 0'
);

@report = $class->can('migrate_from_bm')->($config);
is( request_for('7010')->status,         'IN_UTL',                 'The checked out item migrates as on loan' );
is( request_for('7010')->borrowernumber, $reader->borrowernumber,  '... for the patron who has it' );
is( request_for('7011')->status,         'IN_ANK',                 'The waiting item migrates as arrived' );
is( request_for('7011')->borrowernumber, $waiting->borrowernumber, '... for the patron with the hold' );
is(
    request_for('7011')->extended_attributes->find( { type => 'date_received' } )->value,
    substr( $wait_item->dateaccessioned, 0, 10 ), '... with a date received, so reminders work'
);
is( request_for('7012')->status,         'IN_RET',                         'The returned item migrates as returned' );
is( request_for('7012')->borrowernumber, $borrower_before->borrowernumber, '... for the last patron who had it' );
is(
    Koha::Items->find( $back_item->itemnumber )->itype, $config->{ill_itemtype},
    '... and gets the ILL item type, so it can be closed later'
);

# Libris being unreachable is an error, not "not found"
{
    my ( undef, $unreached ) = bm_item('7020');
    $libris_down = 1;
    my @r = $class->can('migrate_from_bm')->($config);
    $libris_down = 0;
    my ($row) = grep { $_->{orderid} eq '7020' } @r;
    is( $row->{result}, 'error', 'When Libris can not be asked the result is an error' );
    like( $row->{detail}, qr/could not ask Libris: Tst: Libris GET .* 503/, '... saying why' );
    ok( !Koha::ILL::Requests->find( { orderid => '7020' } ), '... and nothing is created' );
}

# A request that can not be created leaves the item as it was
{
    my $m = Test::MockModule->new('Koha::ILL::Request');
    $m->redefine( backend_create => sub { return { error => 1, message => 'Cannot create' } } );
    my ( undef, $stay ) = bm_item('7010');
    $stay->itemnotes_nonpublic('+Zzz 7013')->store;
    my @r = $class->can('migrate_from_bm')->($config);
    my ($row) = grep { $_->{itemnumber} == $stay->itemnumber } @r;
    is( $row->{result}, 'error', 'A request that can not be created is an error' );
    like( $row->{detail}, qr/could not create the request: Cannot create/, '... saying why' );
    is( Koha::Items->find( $stay->itemnumber )->itype, $bm_itemtype->itemtype, '... and the item is not changed' );
    ok( !Koha::ILL::Requests->find( { orderid => '7013' } ), '... and no request is left' );
}

# The order number comes out of both note formats
my $order_id = $class->can('_bm_order_id');
is( $order_id->('7001'),    '7001', 'A plain note is the order number' );
is( $order_id->('  7001 '), '7001', '... trimmed' );
is(
    $order_id->('+Tida Tida-250101-1234'), 'Tida-250101-1234',
    'After arrival it is the second word of +<library> <number>'
);
is( $order_id->(undef), '', 'No note gives nothing' );

# No known item type
reset_plugin_state();
$config = libris_config( { ill_itemtype => undef } );
delete $config->{ill_itemtype};
throws_ok { $class->can('migrate_from_bm')->($config) } qr/No item type known/,
    'Without a bm_librisill or configured item type it stops';

$schema->storage->txn_rollback;
done_testing();

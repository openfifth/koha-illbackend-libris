#!/usr/bin/perl

=pod

=head1 sigil_config

Settings that a library (sigil) can override: ILL branch, item type, closed
item type and call number.

=cut

use Modern::Perl;
use utf8;
use Test::More;
use Test::MockModule;

use t::lib::TestBuilder;
use t::lib::Mocks;
use Koha::Database;
use Koha::ILL::Requests;
use Koha::Items;
use Koha::Item;
use lib 't/lib';
use LibrisTestHelper qw( plugin libris_config sample_request reset_plugin_state );

use Koha::Plugin::Com::OpenFifth::Libris;
use Koha::Plugin::Com::OpenFifth::Libris::Processor::Base;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;
reset_plugin_state();

my $class  = 'Koha::Plugin::Com::OpenFifth::Libris';
my $branch = $builder->build_object( { class => 'Koha::Libraries' } )->branchcode;
my $type   = $builder->build_object( { class => 'Koha::ItemTypes' } )->itemtype;
my $closed = $builder->build_object( { class => 'Koha::ItemTypes' } )->itemtype;
my $config = libris_config(
    {
        libraries => {
            Tst => {
                libris_key          => 'k1',     ill_branch     => $branch, ill_itemtype => $type,
                ill_closed_itemtype => $closed,  ill_callnumber => 'Fjärrlån, Tst'
            },
            Oth => { libris_key => 'k2', ill_itemtype => '' },
        }
    }
);

# --- The overlay
my $tst = $class->can('config_for_sigil')->( $config, 'Tst' );
is( $tst->{ill_branch},          $branch,                'A sigil can override the ILL branch' );
is( $tst->{ill_itemtype},        $type,                  '... the item type' );
is( $tst->{ill_closed_itemtype}, $closed,                '... the closed item type' );
is( $tst->{ill_callnumber},      'Fjärrlån, Tst',        '... and the call number' );
is( $tst->{libris_sigil},        'Tst',                  'The sigil is set' );
is( $tst->{libris_key},          'k1',                   '... and its key' );
my $oth = $class->can('config_for_sigil')->( $config, 'Oth' );
is( $oth->{ill_branch},   $config->{ill_branch},   'A setting a sigil does not have comes from the general one' );
is( $oth->{ill_itemtype}, $config->{ill_itemtype}, '... as does an empty one' );
is( $config->{ill_branch} ne $branch, 1, 'The configuration passed in is not changed' );

# --- Import
my $processor = Koha::Plugin::Com::OpenFifth::Libris::Processor::Base->new('Test');
my $patron = $builder->build_object( { class => 'Koha::Patrons', value => { cardnumber => 'SIGILCARD1' } } );

sub import_order {
    my ( $sigil, $order, %extra ) = @_;
    my $c = $processor->config_for_sigil($sigil);
    $processor->process_requests(
        $c,
        {
            ill_requests => [
                sample_request(
                    { lf_number => $order, request_id => "$sigil-$order", requesting_library => $sigil, user_id => 'SIGILCARD1', %extra }
                )
            ]
        },
        { mode => 'outgoing' }
    );
    return Koha::ILL::Requests->find( { orderid => $order } );
}
sub item_of { Koha::Items->search( { biblionumber => shift->biblio_id } )->next }
sub attr { my $a = $_[0]->extended_attributes->find( { type => $_[1] } ); $a ? $a->value : undef }

my $request = import_order( 'Tst', '7001' );
my $item    = item_of($request);
is( $item->itype,          $type,            'An import uses the item type of the sigil' );
is( $item->homebranch,     $patron->branchcode, 'The home branch is still the patron library unless configured' );
is( $item->itemcallnumber, 'Fjärrlån, Tst',  '... and its call number' );
is( attr( $request, 'libris_sigil' ), 'Tst', 'The sigil is recorded on the request' );
$request = import_order( 'Tst', '7001', status => 'Levererad' );
is( attr( $request, 'libris_sigil' ), 'Tst', '... and kept when the request is updated' );

my $other_item = item_of( import_order( 'Oth', '7002' ) );
is( $other_item->itype, $config->{ill_itemtype}, 'A sigil without its own item type uses the general one' );

# --- Closing
my $anon = $builder->build_object( { class => 'Koha::Patrons' } );
t::lib::Mocks::mock_preference( 'AnonymousPatron', $anon->borrowernumber );

# The item is deleted, so note what it had become when that happened
my %type_when_deleted;
my $item_module = Test::MockModule->new('Koha::Item');
my $delete      = Koha::Item->can('delete');
$item_module->mock( 'delete', sub { $type_when_deleted{ $_[0]->itemnumber } = $_[0]->itype; return $delete->(@_) } );

sub closed_type_after_close {
    my ( $r, $i ) = @_;
    my $result = plugin()->close( { other => { stage => 'commit' }, request => $r } );
    return "error: $result->{message}" if $result->{error};
    return $type_when_deleted{ $i->itemnumber } // 'not deleted';
}

is( closed_type_after_close( $request, $item ), $closed, 'Closing uses the closed item type of the sigil' );

# Requests made before this was recorded only have requesting_library
$request = import_order( 'Tst', '7003' );
$item    = item_of($request);
$request->extended_attributes->search( { type => 'libris_sigil' } )->delete;
is( closed_type_after_close( $request, $item ), $closed, '... also found from requesting_library' );

# No sigil on the request at all: an item of any configured ILL item type is still cleaned up
$request = import_order( 'Tst', '7004' );
$item    = item_of($request);
$request->extended_attributes->search( { type => [ 'libris_sigil', 'requesting_library' ] } )->delete;
is( closed_type_after_close( $request, $item ), $closed, '... and recognised from the item type without one' );

$schema->storage->txn_rollback;
done_testing;

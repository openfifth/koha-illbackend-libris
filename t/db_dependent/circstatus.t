#!/usr/bin/perl

=pod

=head1 circstatus

The CircStatus processor, and closing a request (close).

=cut

use Modern::Perl;
use utf8;
use Test::More;

use t::lib::TestBuilder;
use t::lib::Mocks;
use Test::MockModule;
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
use LibrisTestHelper qw( plugin libris_config reset_plugin_state );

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
    Koha::ILL::Request::Attribute->new(
        { illrequest_id => $request->illrequest_id, type => 'user_id', value => 'secret-id' } )->store;
    return ( $request, $patron, $biblio, $item );
}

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
is( $comments->count,                1,                                'A comment records the change' );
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
is( $closed->status,         'IN_AVSL',             'A returned loan is closed' );
is( $closed->borrowernumber, $anon->borrowernumber, '... and anonymised' );
ok( !Koha::Biblios->find( $biblio->biblionumber ), '... the record is deleted' );
ok( !Koha::Items->find( $item->itemnumber ),       '... and so is the item' );
my $attr = $closed->extended_attributes->find( { type => 'user_id' } );
is( $attr->value, '', '... and personal attributes are blanked' );

# close() on a copy (Kopia): the request can be deleted outright
my ( $copy, undef, $copy_biblio ) = make_request( 'IN_ANK', { medium => 'Kopia' } );
my $kopia_config = libris_config( { delete_article_request_on_close => 1 } );
my $plugin       = Koha::Plugin::Com::OpenFifth::Libris->new( { enable_plugins => 1 } );
my $result       = $plugin->close( { other => { stage => 'commit' }, request => $copy } );
is( $result->{next}, 'illlist', 'Closing a copy with delete_article_request_on_close goes back to the list' );
ok( !Koha::ILL::Requests->find( $copy->id ), '... after deleting the request' );

# close_on_return = 0: a returned loan stops at "returned" until staff close it
plugin()->save_config( { %$config, close_on_return => 0 } );
my ( $kept, $kept_patron, $kept_biblio, $kept_item ) = make_request('IN_UTL');   # not checked out: it has been returned
$processor->run( undef, {} );
my $returned = Koha::ILL::Requests->find( $kept->id );
is( $returned->status,         'IN_RET', 'With close_on_return 0 a returned loan stops at returned (IN_RET)' );
is( $returned->borrowernumber, $kept_patron->borrowernumber, '... still with the patron' );
ok(
    Koha::Biblios->find( $kept_biblio->biblionumber ) && Koha::Items->find( $kept_item->itemnumber ),
    '... and the record and item are kept'
);
is(
    $returned->extended_attributes->find( { type => 'user_id' } )->value, 'secret-id',
    '... and nothing is anonymised'
);
$processor->run( undef, {} );
is( status_of( $kept->id ), 'IN_RET', 'A request at returned stays there while close_on_return is 0' );

# ... and is closed once it is turned on (also those left there earlier)
plugin()->save_config( { %$config, close_on_return => 1 } );
$processor->run( undef, { dry_run => 1 } );
is( status_of( $kept->id ), 'IN_RET', 'dry_run does not close it' );
$processor->run( undef, {} );
is( status_of( $kept->id ), 'IN_AVSL', 'It is closed when close_on_return is switched on' );
ok( !Koha::Biblios->find( $kept_biblio->biblionumber ), '... and its record is deleted' );

# A returned request whose item is checked out again is left alone
plugin()->save_config( { %$config, close_on_return => 0 } );
my ( $again, $again_patron, undef, $again_item ) = make_request('IN_RET');
my $again_checkout = checkout( $again_item, $again_patron );
plugin()->save_config( { %$config, close_on_return => 1 } );
$processor->run( undef, {} );
is( status_of( $again->id ), 'IN_RET', 'A returned request that is on loan again is not closed' );
$again_checkout->delete;

# A request that can not be closed is rolled back and reported, and the others are still done
{
    plugin()->save_config( { %$config, close_on_return => 1 } );
    my ( $stuck, undef, $stuck_biblio ) = make_request('IN_UTL');
    my ($fine) = make_request('IN_UTL');
    my $close  = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris');
    my $real   = Koha::Plugin::Com::OpenFifth::Libris->can('close');
    $close->redefine(
        close => sub {
            my ( $self, $params ) = @_;
            return { error => 1, message => 'Record is in use' } if $params->{request}->id == $stuck->id;
            return $real->(@_);
        }
    );
    local $SIG{__WARN__} = sub { };
    eval { $processor->run( undef, {} ) };
    like(
        $@, qr/1 request\(s\) could not be updated:\nillrequest_id=\d+: Record is in use/,
        'A request that can not be closed is reported'
    );
    is( status_of( $stuck->id ), 'IN_UTL', '... and its change is rolled back, so it is tried again next time' );
    ok( Koha::Biblios->find( $stuck_biblio->biblionumber ), '... and its record is kept' );
    is( status_of( $fine->id ), 'IN_AVSL', 'The other request is still closed' );
}

# Requests of other ILL backends are not touched
{
    my ( $foreign, undef, $foreign_biblio ) = make_request( 'IN_UTL', { backend => 'SomeOtherBackend' } );
    $processor->run( undef, {} );
    is( status_of( $foreign->id ), 'IN_UTL', 'A request of another backend with the same status is left alone' );
    ok( Koha::Biblios->find( $foreign_biblio->biblionumber ), '... and so is its record' );
}

# Received, then lent and returned between two runs: the old checkout shows it
{
    my ( $unseen, undef, $unseen_biblio, $unseen_item ) = make_request('IN_ANK');
    $builder->build_object(
        { class => 'Koha::Old::Checkouts', value => { itemnumber => $unseen_item->itemnumber, borrowernumber => $anon->borrowernumber } } );
    $processor->run( undef, { dry_run => 1 } );
    is( status_of( $unseen->id ), 'IN_ANK', 'dry_run leaves it' );
    $processor->run( undef, {} );
    is( status_of( $unseen->id ), 'IN_AVSL', 'A request lent and returned unseen goes on loan, returned, closed' );
    ok( !Koha::Biblios->find( $unseen_biblio->biblionumber ), '... and is cleaned up' );
    my @comments = map { $_->comment } Koha::ILL::Comments->search( { illrequest_id => $unseen->id } )->as_list;
    ok( ( grep { /Inlån Ankommen till Inlån Utlånad/ } @comments ) && ( grep { /Inlån Utlånad till Inlån Återlämnad/ } @comments ),
        '... with a comment for each step' );
}

# Anonymous patron is required
t::lib::Mocks::mock_preference( 'AnonymousPatron', '' );
eval { $processor->run( undef, {} ) };
like( $@, qr/AnonymousPatron/, 'The processor refuses to run without AnonymousPatron' );

$schema->storage->txn_rollback;
done_testing();

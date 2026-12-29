#!/usr/bin/perl

=pod

=head1 close

Closing a request (what staff do with "Avsluta"): what is removed, what is
anonymised, and what happens when the record can not be removed.

=cut

use Modern::Perl;
use utf8;
use Test::More;
use Test::MockModule;

use t::lib::TestBuilder;
use t::lib::Mocks;
use Koha::Biblios;
use Koha::Database;
use Koha::Holds;
use Koha::ILL::Comments;
use Koha::ILL::Request::Attribute;
use Koha::ILL::Requests;
use Koha::Items;
use lib 't/lib';
use LibrisTestHelper qw( plugin libris_config reset_plugin_state );

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;
reset_plugin_state();

my $plugin = plugin();
my $config = libris_config();
my $anon   = $builder->build_object( { class => 'Koha::Patrons' } );
t::lib::Mocks::mock_preference( 'AnonymousPatron', $anon->borrowernumber );

my @anon_fields =
    qw( end_user_library_card end_user_address end_user_approved_by end_user_city end_user_email end_user_first_name end_user_institution end_user_institution_delivery end_user_institution_phone end_user_last_name end_user_mobile end_user_phone end_user_user_id end_user_zip_code enduser_id libris_enduser_request_id user user_id );

sub make_request {
    my ( $extra, $itemtype ) = @_;
    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
    my $biblio = $builder->build_sample_biblio;
    my $item   = $builder->build_sample_item(
        {
            biblionumber => $biblio->biblionumber, itype => $itemtype // $config->{ill_itemtype},
            library      => $config->{ill_branch}
        }
    );
    my $request = $builder->build_object(
        {
            class => 'Koha::ILL::Requests',
            value => {
                backend   => 'Libris', status => 'IN_RET', medium => 'Lån', borrowernumber => $patron->borrowernumber,
                biblio_id => $biblio->biblionumber, %{ $extra || {} }
            }
        }
    );
    Koha::ILL::Request::Attribute->new( { illrequest_id => $request->id, type => $_, value => "private $_" } )->store
        for @anon_fields;
    Koha::ILL::Request::Attribute->new( { illrequest_id => $request->id, type => 'title', value => 'Kvar' } )->store;
    return ( $request, $patron, $biblio, $item );
}
sub close_it { my $r = shift; return $plugin->close( { other => { stage => 'commit' }, request => $r } ) }

# --- A loan
my ( $request, $patron, $biblio, $item ) = make_request();
$builder->build_object(
    {
        class => 'Koha::Holds',
        value => { borrowernumber => $patron->borrowernumber, biblionumber => $biblio->biblionumber }
    }
);
my $result = close_it($request);
is( $result->{error}, 0,         'Closing succeeds' );
is( $result->{next},  'illview', '... and goes back to the request' );
my $closed = Koha::ILL::Requests->find( $request->id );
is( $closed->status,         'IN_AVSL',                                         'The request is closed (IN_AVSL)' );
is( $closed->borrowernumber, $anon->borrowernumber,                             '... and anonymised' );
is( Koha::Holds->search( { biblionumber => $biblio->biblionumber } )->count, 0, 'Holds on the record are removed' );
ok( !Koha::Items->find( $item->itemnumber ),       'The item is deleted' );
ok( !Koha::Biblios->find( $biblio->biblionumber ), '... and the record' );
my @left =
    grep { ( $closed->extended_attributes->find( { type => $_ } ) // { value => '' } )->value ne '' } @anon_fields;
is_deeply( \@left, [], 'Every personal attribute is blanked' );
is( $closed->extended_attributes->find( { type => 'title' } )->value, 'Kvar', '... and the others are kept' );
like(
    Koha::ILL::Comments->search( { illrequest_id => $request->id } )->next->comment,
    qr/Status ändrad från .* till .*/, 'A comment records the change'
);

# --- A legacy request to us (not migrated) is still closed as OUT_AVSL
my ($lending) = make_request( { status => 'OUT_LEV' } );
close_it($lending);
is( Koha::ILL::Requests->find( $lending->id )->status, 'OUT_AVSL', 'A request to us is closed as OUT_AVSL' );
like(
    Koha::ILL::Comments->search( { illrequest_id => $lending->id } )->next->comment,
    qr/Utlån Levererad till Utlån Avslutad/, '... and the comment names both statuses'
);

# --- A record with an item of another type is kept
my ( $shared, undef, $shared_biblio, $shared_item ) = make_request();
my $other_type = $builder->build_object( { class => 'Koha::ItemTypes' } );
my $other_item =
    $builder->build_sample_item( { biblionumber => $shared_biblio->biblionumber, itype => $other_type->itemtype } );
close_it($shared);
ok( !Koha::Items->find( $shared_item->itemnumber ),      'The ILL item is deleted' );
ok( Koha::Items->find( $other_item->itemnumber ),        '... but an item of another type is not touched' );
ok( Koha::Biblios->find( $shared_biblio->biblionumber ), '... so the record is kept' );
is( Koha::ILL::Requests->find( $shared->id )->status, 'IN_AVSL', 'The request is still closed' );

# --- A copy: deleted or anonymised, depending on the setting
my ($copy) = make_request( { medium => 'Kopia' } );
close_it($copy);
is(
    Koha::ILL::Requests->find( $copy->id )->status, 'IN_AVSL',
    'A copy is anonymised and closed when delete_article_request_on_close is not set'
);
$config = libris_config( { delete_article_request_on_close => 1 } );
my ($copy2) = make_request( { medium => 'Kopia' } );
is( close_it($copy2)->{next}, 'illlist', 'A copy is deleted when delete_article_request_on_close is 1' );
ok( !Koha::ILL::Requests->find( $copy2->id ), '... the request is gone' );
my ($loan2) = make_request();
close_it($loan2);
ok( Koha::ILL::Requests->find( $loan2->id ), '... but a loan is not deleted by it' );

# --- When the record can not be deleted
my ( $stuck, $stuck_patron, $stuck_biblio ) = make_request();
{
    my $biblios = Test::MockModule->new('C4::Biblio');
    $biblios->redefine( DelBiblio => sub { return 'Biblio still has issues' } );
    $result = close_it($stuck);
}
is( $result->{error}, 1, 'A record that can not be deleted is an error' );
like( $result->{message}, qr/Could not delete record .*Biblio still has issues/, '... with the reason' );
is(
    Koha::ILL::Requests->find( $stuck->id )->status, 'IN_RET',
    'The request is not closed, so it is not lost track of'
);
is( Koha::ILL::Requests->find( $stuck->id )->borrowernumber, $stuck_patron->borrowernumber, '... nor anonymised' );

# --- Without AnonymousPatron the request can not be anonymised, so it is not closed
{
    t::lib::Mocks::mock_preference( 'AnonymousPatron', '' );
    my ( $unset, $unset_patron, $unset_biblio ) = make_request();
    my $res = close_it($unset);
    is( $res->{error}, 1, 'Closing without AnonymousPatron is an error' );
    like( $res->{message}, qr/AnonymousPatron/, '... that says what to set' );
    is(
        Koha::ILL::Requests->find( $unset->id )->borrowernumber, $unset_patron->borrowernumber,
        '... and nothing was changed'
    );
    ok( Koha::Biblios->find( $unset_biblio->biblionumber ), '... nor deleted' );
}

$schema->storage->txn_rollback;
done_testing();

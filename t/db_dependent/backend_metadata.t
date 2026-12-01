#!/usr/bin/perl

=pod

=head1 backend_metadata

The backend interface Koha's ILL module calls: names, capabilities and the
metadata shown for a request.

=cut

use Modern::Perl;
use utf8;
use Test::More;

use t::lib::TestBuilder;
use Koha::Database;
use Koha::ILL::Request::Attribute;
use lib 't/lib';
use LibrisTestHelper qw( plugin reset_plugin_state );

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;
reset_plugin_state();

my $plugin = plugin();
is( $plugin->name,                  'Libris', 'The backend is called Libris' );
is( $plugin->ill_backend,           'Libris', 'ill_backend names the backend that requests are stored under' );
is( $plugin->get_metadata->{name},  'Libris', 'The plugin metadata name matches, since Koha finds the plugin by it' );
is( $plugin->new_ill_backend( {} ), $plugin,  'new_ill_backend returns the plugin itself' );
is_deeply(
    [ map { $_->{name} } @{ $plugin->{backend_wide_processors} } ], [qw( Import Refresh CircStatus Reminders )],
    'The backend-wide processors are registered'
);
is( $plugin->capabilities('anything'), 0, 'No optional capabilities' );
ok( $plugin->get_metadata->{minimum_version} ge '25.11', 'Koha 25.11 is the minimum version' );

my $request = $builder->build_object( { class => 'Koha::ILL::Requests', value => { backend => 'Libris' } } );
my %attr    = (
    title         => 'Räkna med Åsa', author => 'Öberg', xstatus => 'Ny', lf_number => '4711', request_id => 'Tst-4711',
    media_type    => 'Lån',           year   => '2020',  isbn_issn => '123', message => 'Hej', active_library => 'Zzz',
    due_date_guar => '2026-12-24',    due_date_max => '2027-01-24'
);
Koha::ILL::Request::Attribute->new( { illrequest_id => $request->id, type => $_, value => $attr{$_} } )->store
    for sort keys %attr;
Koha::ILL::Request::Attribute->new( { illrequest_id => $request->id, type => 'type', value => 'Lån' } )->store;

my $meta = $plugin->backend_metadata($request);
is( $meta->{Title},              'Räkna med Åsa', 'Title' );
is( $meta->{'Libris best.nr'},   '4711',          'Libris order number' );
is( $meta->{'Aktivt bibliotek'}, 'Zzz',           'Active library' );
is( $meta->{'Lånetid, max'},     '2027-01-24',    'Loan period' );
is( $meta->{Xstatus},            'Ny',            'Xstatus' );
ok( !exists $meta->{Sidor}, 'Article fields are only shown for copies' );

my $empty = $builder->build_object( { class => 'Koha::ILL::Requests', value => { backend => 'Libris' } } );
is(
    $plugin->backend_metadata($empty)->{Xstatus}, 'Okänd status',
    'A request without data still has metadata (unknown status)'
);

# A copy shows the article
my $copy = $builder->build_object( { class => 'Koha::ILL::Requests', value => { backend => 'Libris' } } );
Koha::ILL::Request::Attribute->new( { illrequest_id => $copy->id, type => $_->[0], value => $_->[1] } )->store
    for (
    [ title => 'Tidskrift' ], [ media_type => 'Kopia' ], [ title_of_article => 'Artikeln' ], [ pages => '1-9' ],
    [ volume_designation => '12' ]
    );
my $cmeta = $plugin->backend_metadata($copy);
is( $cmeta->{Sidor}, '1-9', 'Pages are shown for a copy' );
like( $cmeta->{Title}, qr/^Tidskrift \[\s+Artikeln \]\z/, 'The article title is added to the title for a copy' )
    ;    # the source has a non-breaking space after the [

$schema->storage->txn_rollback;
done_testing();

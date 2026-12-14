#!/usr/bin/perl

=pod

=head1 supply_store

Koha::Plugin::Com::OpenFifth::Libris::Supply::Store: the libris_requests table,
the split of a Libris request into payload and end user, anonymisation, and the
plugin lifecycle that creates the table.

=cut

use Modern::Perl;
use utf8;
use Test::More;

use Koha::Database;
use t::lib::TestBuilder;
use lib 't/lib';
use LibrisTestHelper qw( plugin fixture supply_framework_or_skip ensure_supply_tables );

supply_framework_or_skip();

# CREATE TABLE commits implicitly, so it happens before the transaction starts
ensure_supply_tables();

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
my $rows_before = C4::Context->dbh->selectrow_array( 'SELECT COUNT(*) FROM ' . plugin()->get_qualified_table_name('libris_requests') );
$schema->storage->txn_begin;

my $class = 'Koha::Plugin::Com::OpenFifth::Libris::Supply::Store';
require_ok($class);

my $plugin = plugin();
my $store  = $class->new( { plugin => $plugin } );
my $dbh    = C4::Context->dbh;
my $table  = $plugin->get_qualified_table_name('libris_requests');
$dbh->do("DELETE FROM $table");

sub raw_text {
    my ($id) = @_;
    return $dbh->selectrow_array( "SELECT CONCAT_WS('|', payload, COALESCE(end_user,'')) FROM $table WHERE id = ?",
        undef, $id );
}

my $incoming = fixture('incoming')->{ill_requests}[0];

# the fixture's bibliographic author shares the end user's surname; the privacy check below must only see the end user
$incoming->{author} = 'Författare, Test';

subtest 'upsert and find' => sub {
    my $row = $store->upsert( { sigil => 'Tst', lf_number => '9101', data => $incoming } );
    ok( $row->{id}, 'upsert returns the row' );

    my $found = $store->find( { sigil => 'Tst', lf_number => '9101' } );
    is( $found->{id},            $row->{id},                 'find returns it' );
    is( $found->{last_modified}, $incoming->{last_modified}, 'last_modified from the data' );
    is( $found->{payload}{title}, $incoming->{title},        'payload has the title' );
    is( $found->{payload}{author},     'Författare, Test', 'non-ASCII round-trips (author)' );
    is( $found->{payload}{media_type}, 'Lån',              'non-ASCII round-trips (media_type)' );
    ok( !exists $found->{payload}{end_user}, 'no end_user in the payload' );
    ok( !exists $found->{payload}{user_id},  'no user_id in the payload' );
    is( $found->{end_user}{end_user}{last_name}, 'Testsson',  'personal block: end user' );
    is( $found->{end_user}{user_id},             'TESTCARD1', 'personal block: user_id' );
    is( $found->{anonymised_on},                 undef,       'not anonymised' );
    is( $store->find( { sigil => 'Tst', lf_number => '1' } ), undef, 'find: undef when there is none' );

    my $changed = { %$incoming, title => 'Ny titel' };
    $store->upsert( { sigil => 'Tst', lf_number => '9101', data => $changed, legacy_illrequest_id => 42 } );
    is( $dbh->selectrow_array("SELECT COUNT(*) FROM $table"), 1, 'still one row' );
    $found = $store->find( { sigil => 'Tst', lf_number => '9101' } );
    is( $found->{payload}{title},          'Ny titel', 'title updated' );
    is( $found->{legacy_illrequest_id},    42,         'legacy_illrequest_id stored' );
};

subtest 'upsert twice is one row' => sub {
    my $before = $dbh->selectrow_array("SELECT COUNT(*) FROM $table");
    $store->upsert( { sigil => 'Tst', lf_number => '9101', data => $incoming } );
    $store->upsert( { sigil => 'Tst', lf_number => '9101', data => $incoming } );
    is( $dbh->selectrow_array("SELECT COUNT(*) FROM $table"), $before, 'no duplicate row' );
};

subtest 'anonymise' => sub {
    my $found = $store->find( { sigil => 'Tst', lf_number => '9101' } );
    $store->anonymise( $found->{id} );

    my $anon = $store->find( { sigil => 'Tst', lf_number => '9101' } );
    is( $anon->{end_user}, undef, 'end_user is gone' );
    ok( $anon->{anonymised_on}, 'anonymised_on is set' );
    unlike( raw_text( $found->{id} ), qr/Testsson|TESTCARD1|example\.org/, 'raw row holds no end-user values' );

    $store->upsert( { sigil => 'Tst', lf_number => '9101', data => { %$incoming, title => 'Efter', last_modified => '2030-01-01 00:00:00' } } );
    my $after = $store->find( { sigil => 'Tst', lf_number => '9101' } );
    unlike( raw_text( $found->{id} ), qr/Testsson|TESTCARD1|example\.org/, 'a later upsert leaves the row clean' );
    is( $after->{last_modified}, $found->{last_modified}, 'last_modified unchanged' );
    is( $after->{payload}{title}, $found->{payload}{title}, 'payload unchanged' );

    # the guard is in the write itself: there is no read for a race to slip in behind
    my $raw = raw_text( $found->{id} );
    for ( 1 .. 2 ) {
        $store->upsert( { sigil => 'Tst', lf_number => '9101', data => $incoming, legacy_illrequest_id => 7 } );
    }
    is( raw_text( $found->{id} ), $raw, 'repeated upserts leave the anonymised row byte for byte' );
    is( $store->find( { sigil => 'Tst', lf_number => '9101' } )->{legacy_illrequest_id}, $found->{legacy_illrequest_id}, 'legacy id unchanged' );
};

subtest 'anonymise twice keeps the first timestamp' => sub {
    my $found = $store->find( { sigil => 'Tst', lf_number => '9101' } );
    my $table = plugin()->get_qualified_table_name('libris_requests');
    C4::Context->dbh->do( "UPDATE `$table` SET anonymised_on = '2020-01-02 03:04:05' WHERE id = ?", undef, $found->{id} );
    $store->anonymise( $found->{id} );
    is( $store->find( { sigil => 'Tst', lf_number => '9101' } )->{anonymised_on}, '2020-01-02 03:04:05', 're-anonymising does not reset anonymised_on' );
};

subtest 'anonymise a row without payload, and every row of a request' => sub {
    my $table = plugin()->get_qualified_table_name('libris_requests');
    my $dbh   = C4::Context->dbh;
    my $a     = $store->upsert( { sigil => 'Tst', lf_number => '9190', data => { %$incoming, lf_number => 9190 } } );
    my $b     = $store->upsert( { sigil => 'Ts2', lf_number => '9190', data => { %$incoming, lf_number => 9190, message => 'Test Testsson ringde' } } );
    $dbh->do( "UPDATE `$table` SET payload = NULL WHERE id = ?", undef, $a->{id} );
    $store->anonymise( $a->{id} );
    my $row = $store->find( { sigil => 'Tst', lf_number => '9190' } );
    is( $row->{end_user}, undef, 'NULL payload: end_user cleared' );
    ok( $row->{anonymised_on}, 'NULL payload: anonymised_on set' );

    my $request = $builder->build_object( { class => 'Koha::ILL::Supply::Requests' } );
    $dbh->do( "UPDATE `$table` SET ill_supply_request_id = ?, anonymised_on = NULL WHERE id IN (?, ?)", undef, $request->id, $a->{id}, $b->{id} );
    ok( !$store->anonymised_for_request( $request->id ), 'not anonymised yet' );
    is( $store->anonymise_for_request($request), 2, 'anonymise_for_request: both rows' );
    ok( $store->anonymised_for_request( $request->id ), 'anonymised_for_request' );
    unlike( raw_text( $_->{id} ), qr/Testsson|TESTCARD1|example\.org|ringde/, 'row clean' ) for $a, $b;
};

subtest 'link, find_for_request, set_last_modified' => sub {
    my $row = $store->upsert( { sigil => 'Tst', lf_number => '9102', data => { %$incoming, lf_number => 9102 } } );
    my $request = $builder->build_object(
        {
            class => 'Koha::ILL::Supply::Requests',
            value => { driver => 'Libris', external_id => '9102' },
        }
    );

    my $found = $store->find_for_request($request);
    is( $found->{id}, $row->{id}, 'found by external_id' );
    is( $found->{ill_supply_request_id}, $request->id, '... and linked' );

    my $again = $store->find_for_request($request);
    is( $again->{id}, $row->{id}, 'found by the link' );

    my $other = $builder->build_object(
        { class => 'Koha::ILL::Supply::Requests', value => { driver => 'Libris', external_id => '9999' } } );
    is( $store->find_for_request($other), undef, 'undef when there is no row' );

    $store->set_last_modified( $row->{id}, '2031-02-03 04:05:06' );
    is( $store->find( { sigil => 'Tst', lf_number => '9102' } )->{last_modified}, '2031-02-03 04:05:06', 'set_last_modified' );

    my $second = $store->upsert( { sigil => 'Zzz', lf_number => '9102', data => $incoming } );
    is( $store->link( $second->{id}, $other->id ), 1, 'link returns 1' );
    is( $store->link( $second->{id}, $request->id ), 0, 'an already linked row is not relinked' );
    is( $store->find( { sigil => 'Zzz', lf_number => '9102' } )->{ill_supply_request_id}, $other->id, 'link' );
};

$schema->storage->txn_rollback;
is( $dbh->selectrow_array("SELECT COUNT(*) FROM $table"), $rows_before, 'the rollback left the table as it was found' );
done_testing;

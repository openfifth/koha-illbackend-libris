#!/usr/bin/perl

=pod

=head1 supply_events

Partners and per-request events of the Libris supply driver: partner_for and
events_for_request, processed through Koha::ILL::Supply->process_event.

=cut

use Modern::Perl;
use utf8;
use Test::More;
use Test::Exception;
use Test::MockModule;

use Koha::Database;
use Koha::ILL::Supply;
use Koha::ILL::Supply::Partners;
use Koha::ILL::Supply::Requests;
use t::lib::TestBuilder;
use lib 't/lib';
use LibrisTestHelper qw(
    fixture sample_request supply_framework_or_skip ensure_supply_tables supply_driver
    unregister_supply_driver libris_config mock_client
);

supply_framework_or_skip();

# CREATE TABLE commits implicitly, so it happens before the transaction starts
ensure_supply_tables();

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;

my $NS     = 'Koha::Plugin::Com::OpenFifth::Libris';
my $config = libris_config();
my $driver = supply_driver();
my ( $client_mock, $calls ) = mock_client( { modes => [ 'incoming', 'delivered' ] } );

sub library_gets { return scalar grep { $_->[0] eq 'get' && $_->[2] =~ m{^libraries/} } @$calls }
sub partners     { my ($code) = @_; return Koha::ILL::Supply::Partners->search( { driver => 'Libris', external_id => $code } )->count }
sub request_of   { my ($lf) = @_; return Koha::ILL::Supply::Requests->search( { driver => 'Libris', external_id => "$lf" } )->next }
sub process      { Koha::ILL::Supply->process_event($_) for @{ $_[0] }; return }
sub incoming     { return fixture('incoming')->{ill_requests}[0] }                           # 9101, Uteliggande, Lån
sub events       { my ( $data, %extra ) = @_; return $driver->events_for_request( { sigil => 'Tst', data => $data, %extra } ) }

subtest 'a new request becomes a received event, with its partner' => sub {
    plan tests => 16;
    my $data   = incoming();
    my $events = events($data);

    is( scalar @$events, 1, 'one event' );
    my $e = $events->[0];
    isa_ok( $e, 'Koha::ILL::Supply::Event' );
    is( $e->type, 'received', 'received' );
    is( $e->driver, $driver, 'carries the driver' );
    my $p = $e->payload;
    is( $p->{external_id},        '9101',      'external_id' );
    is( $p->{supplier_reference}, 'Tst-9101',  'supplier_reference is the request_id' );
    is( $p->{service_type},       'Loan',      'service_type' );
    is( $p->{driver_status},      'UTEL',      'driver_status' );
    is( $p->{biblio_id},          undef,       'a BIB id is no record' );
    is( join( ',', sort keys %$p ), 'biblio_id,driver_status,external_id,service_type,supplier_reference', 'nothing else, no end-user data' );

    my $partner = $e->partner;
    isa_ok( $partner, 'Koha::ILL::Supply::Partner' );
    is( $partner->external_id, 'Zzz', 'partner external_id' );
    is( $partner->driver,      'Libris', 'partner driver' );
    my $patron = $partner->patron;
    is_deeply( [ $patron->cardnumber, $patron->categorycode ], [ 'Zzz', $config->{partner_code} ], 'partner patron is the library' );
    is( library_gets(), 1, 'one library lookup' );

    my $again = events($data);
    is_deeply( [ map { $_->type } @$again ], ['received'], 'again before processing: received again' );
};

subtest 'partner is reused, request is linked, a known request emits nothing' => sub {
    plan tests => 5;
    is( partners('Zzz'), 1, 'no second partner' );
    is( library_gets(),  1, 'no second library lookup' );

    my $data = incoming();
    process( events($data) );
    my $request = request_of(9101);
    ok( $request, 'the request exists after processing' );
    is_deeply( events($data), [], 'a processed, unchanged request emits nothing' );
    my $row = $driver->store->find( { sigil => 'Tst', lf_number => '9101' } );
    is( $row->{ill_supply_request_id}, $request->id, 'the store row is linked to the request' );
};

subtest 'an unseen delivered copy is received and then shipped' => sub {
    plan tests => 9;
    my $data   = fixture('delivered')->{ill_requests}[0];
    my $events = events($data);
    is_deeply( [ map { $_->type } @$events ], [ 'received', 'status_changed' ], 'received then status_changed' );
    is( $events->[0]->payload->{service_type},  'Copy', 'a Kopia is a Copy' );
    is( $events->[0]->payload->{driver_status}, 'UTEL', 'received as UTEL' );
    is( $events->[1]->payload->{driver_status}, 'LEV',  'status_changed carries LEV' );
    ok( !exists $events->[1]->payload->{pending_action}, 'no pending_action for LEV' );
    is( $events->[1]->partner->id, $events->[0]->partner->id, 'same partner' );
    process($events);
    my $request = request_of(9107);
    is( $request->status,        'shipped', 'shipped' );
    is( $request->driver_status, 'LEV',     'LEV' );
    is_deeply( events($data), [], 'nothing left to say' );
};

subtest 'cancellation requests and their withdrawal' => sub {
    plan tests => 11;
    my $data = incoming();
    my $e    = events( { %$data, status => 'Avbeställd' } );
    is( scalar @$e, 1, 'one event' );
    is( $e->[0]->type, 'status_changed', 'status_changed' );
    is( $e->[0]->payload->{pending_action}, 'cancel', 'pending_action cancel' );
    is( $e->[0]->payload->{driver_status},  'AVBEST', 'AVBEST' );
    process($e);
    my $request = request_of(9101);
    is( $request->status,         'requested', 'status unchanged' );
    is( $request->pending_action, 'cancel',    'pending_action set' );
    is_deeply( events( { %$data, status => 'Avbeställd' } ), [], 'replay emits nothing' );

    $e = events( { %$data, status => 'Ej avbeställd!' } );
    is( scalar @$e, 1, 'one event' );
    ok( exists $e->[0]->payload->{pending_action} && !defined $e->[0]->payload->{pending_action}, 'pending_action undef, key present' );
    process($e);
    $request = request_of(9101);
    is( $request->pending_action, undef,   'pending_action cleared' );
    is( $request->driver_status,  'EJAVB', 'EJAVB' );
};

subtest 'a stored copy of the request is linked when the request already exists' => sub {
    plan tests => 3;
    my $partner = Koha::ILL::Supply::Partners->search( { driver => 'Libris', external_id => 'Zzz' } )->next;
    my $request = $builder->build_object(
        {
            class => 'Koha::ILL::Supply::Requests',
            value => { driver => 'Libris', ill_supply_partner_id => $partner->id, external_id => '9120', driver_status => 'UTEL', status => 'requested' }
        }
    );
    my $data = sample_request( { lf_number => '9120', request_id => 'Tst-9120' } );
    is_deeply( events($data), [], 'nothing to emit' );
    my $row = $driver->store->find( { sigil => 'Tst', lf_number => '9120' } );
    is( $row->{ill_supply_request_id}, $request->id, 'linked' );
    is( events( { %$data, status => 'Läst' } )->[0]->payload->{driver_status}, 'LAST', 'a change is emitted' );
};

subtest 'the record behind a bib_id' => sub {
    plan tests => 6;
    my $biblio = $builder->build_sample_biblio;
    my $mock   = Test::MockModule->new($NS);
    my @asked;
    $mock->mock( recordid2biblionumber => sub { push @asked, $_[0]; return $biblio->biblionumber } );

    my $e = events( sample_request( { lf_number => '9130', bib_id => '12345' } ) );
    is( $e->[0]->payload->{biblio_id}, $biblio->biblionumber, 'looked up by bib_id' );
    is_deeply( \@asked, ['12345'], 'asked for that id' );

    @asked = ();
    $e = events( sample_request( { lf_number => '9131', bib_id => 'BIB9131' } ) );
    is( $e->[0]->payload->{biblio_id}, undef, 'BIB id: no lookup' );
    $e = events( sample_request( { lf_number => '9132', bib_id => '' } ) );
    is( $e->[0]->payload->{biblio_id}, undef, 'empty bib_id: no lookup' );
    $e = events( sample_request( { lf_number => '9133', bib_id => '12345' } ), biblio_id => 4242 );
    is( $e->[0]->payload->{biblio_id}, 4242, 'a passed biblio_id wins' );
    is_deeply( \@asked, [], 'and needs no lookup' );
};

subtest 'partner_for' => sub {
    plan tests => 7;
    my $patron  = $builder->build_object( { class => 'Koha::Patrons', value => { surname => 'Partnerbib' } } );
    my $partner = $driver->partner_for( { sigil => 'Tst', library_code => 'Qqq', patron => $patron } );
    is( $partner->external_id,    'Qqq',                    'external_id' );
    is( $partner->name,           'Partnerbib',             'named after the patron surname' );
    is( $partner->borrowernumber, $patron->borrowernumber, 'given patron' );
    my $before = library_gets();
    is( $driver->partner_for( { sigil => 'Tst', library_code => 'Qqq' } )->id, $partner->id, 'found again' );
    is( library_gets(), $before, 'without a lookup' );
    my $new = $driver->partner_for( { sigil => 'Tst', library_code => 'Zzz' } );
    is( $new->external_id, 'Zzz', 'resolved through Libris' );
    is( $new->patron->cardnumber, 'Zzz', 'to the library patron' );
};

subtest 'one bad request leaves nothing behind' => sub {
    plan tests => 9;
    my $all_partners = sub { Koha::ILL::Supply::Partners->search( { driver => 'Libris' } )->count };
    my $before       = $all_partners->();
    my $bad = sub { sample_request( { lf_number => '9140', receiving_library => { name => 'Testbib', library_code => 'Yyy' }, @_ } ) };

    throws_ok { events( $bad->( status => 'Okänd' ) ) } qr/unknown status/, 'unknown status dies';
    like( $@, qr/Tst.*9140/, 'naming sigil and lf_number' );
    throws_ok { events( $bad->( receiving_library => undef ) ) } qr/receiving.library/i, 'no receiving_library dies';
    throws_ok { events( $bad->( lf_number => undef ) ) } qr/lf_number/, 'no lf_number dies';
    is( $all_partners->(), $before, 'no partner created by the requests so far' );

    {
        my ( $down, $dcalls ) = mock_client( { get => sub { die "library lookup failed\n" } } );
        throws_ok { events( $bad->() ) } qr/library lookup failed/, 'a failing library lookup dies';
        unlike( $@, qr/testkey/, 'without the API key' );
    }
    is( $all_partners->(), $before, 'still no partner created' );
    is( request_of(9140), undef, 'and no request' );
};

subtest 'a failing record lookup leaves no partner or patron behind' => sub {
    plan tests => 5;
    my $mock = Test::MockModule->new($NS);
    $mock->mock( recordid2biblionumber => sub { die "record lookup failed\n" } );
    my $partners = Koha::ILL::Supply::Partners->search( { driver => 'Libris' } )->count;
    my $patrons  = Koha::Patrons->search( { cardnumber => 'Zzz2' } )->count;
    my $before   = library_gets();
    my $data     = sample_request( { lf_number => '9160', bib_id => '12345', receiving_library => { name => 'Testbib', library_code => 'Zzz2' } } );
    throws_ok { events($data) } qr/record lookup failed/, 'the exception reaches the caller';
    is( Koha::ILL::Supply::Partners->search( { driver => 'Libris' } )->count, $partners, 'no partner' );
    is( Koha::Patrons->search( { cardnumber => 'Zzz2' } )->count, $patrons, 'no patron' );
    is( library_gets(), $before, 'no library lookup either' );
    is( $driver->store->find( { sigil => 'Tst', lf_number => '9160' } ), undef, 'no store row' );
};

subtest 'partner errors name the request and hide the key' => sub {
    plan tests => 6;
    my $data = sample_request( { lf_number => '9170', receiving_library => { name => 'Testbib', library_code => 'Nnn' } } );
    {
        my ( $none, $c ) = mock_client( { get => sub { return { libraries => [] } } } );
        throws_ok { events($data) } qr{Tst/9170.*Nnn.*could not be resolved}, 'unresolved: sigil, lf_number and code';
        unlike( $@, qr/testkey/, 'no key' );
    }
    my $mock = Test::MockModule->new('Koha::ILL::Supply::Partner');
    $mock->mock( store => sub { die "store failed with testkey\n" } );
    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
    throws_ok { $driver->partner_for( { sigil => 'Tst', library_code => 'Nnn', lf_number => '9170', patron => $patron } ) }
    qr{Tst/9170.*could not be created: store failed}, 'a store failure is the reported cause';
    unlike( $@, qr/testkey/, 'with the key removed' );
    like( $@, qr/\*\*\*/, 'replaced by a mask' );
    is( partners('Nnn'), 0, 'nothing was created' );
};

subtest 'clean_error masks every configured key' => sub {
    plan tests => 2;
    my $d = Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver->new( { plugin => $driver->{plugin} } );
    $d->{config} = { libris_key => 'topkey', libraries => { Tst => { libris_key => 'testkey' } } };
    is( $d->clean_error("failed with topkey and testkey\n"), 'failed with *** and ***', 'top-level and per-sigil keys' );
    is( $d->clean_error(undef), '', 'undef' );
};

subtest 'replay leaves the core request alone' => sub {
    plan tests => 3;
    my $data = sample_request( { lf_number => '9190', request_id => 'Tst-9190' } );
    process( events($data) );
    my $request = request_of(9190);
    $schema->storage->dbh->do( 'UPDATE ill_supply_requests SET updated_on = ? WHERE ill_supply_request_id = ?', undef, '2001-02-03 04:05:06', $request->id );
    is( request_of(9190)->updated_on, '2001-02-03 04:05:06', 'stamp set' );
    process( events($data) );
    is_deeply( events($data), [], 'nothing emitted' );
    is( request_of(9190)->updated_on, '2001-02-03 04:05:06', 'updated_on unchanged' );
};

subtest 'requests that already exist' => sub {
    plan tests => 8;
    my $data = sample_request( { lf_number => '9180', request_id => 'Tst-9180' } );
    process( events($data) );
    my $e = events( { %$data, status => 'Avbeställd' } );
    process($e);
    is( request_of(9180)->pending_action, 'cancel', 'cancel pending' );

    # a cancel is already pending: Libris saying AVBEST again emits nothing
    is_deeply( events( { %$data, status => 'Avbeställd' } ), [], 'AVBEST with a cancel pending emits nothing' );

    # makulerad clears the pending action and is stored as the native status
    $e = events( { %$data, status => 'Makulerad' } );
    is( scalar @$e, 1, 'MAK: one event' );
    process($e);
    my $request = request_of(9180);
    is( $request->pending_action, undef, 'MAK clears pending_action' );
    is( $request->driver_status,  'MAK', 'driver_status MAK' );

    my $other = sample_request( { lf_number => '9181', request_id => 'Tst-9181' } );
    process( events($other) );
    process( events( { %$other, status => 'Remitterad' } ) );
    is( request_of(9181)->driver_status, 'REM', 'REM is recorded' );
    is_deeply( events( { %$other, status => 'Remitterad' } ), [], 'and then up to date' );
    is( request_of(9181)->status, 'requested', 'still requested' );
};

subtest 'a snapshot older than what is stored changes nothing' => sub {
    plan tests => 9;
    my $data = sample_request( { lf_number => '9170', request_id => 'Tst-9170', last_modified => '2026-11-30 10:00:00' } );
    process( events($data) );
    my $request = request_of(9170);
    my $row     = $driver->store->find( { sigil => 'Tst', lf_number => '9170' } );

    # staff pressed Läst after the poll had fetched its list: Libris answered LAST with a newer stamp
    $driver->store->set_last_modified( $row->{id}, '2026-11-30 10:05:00' );
    $request->transition( $request->status, { driver_status => 'LAST' } );

    is_deeply( events($data), [], 'the older snapshot (UTEL) emits nothing' );
    is( request_of(9170)->driver_status, 'LAST', 'the status of the action stays' );
    is( $driver->store->find( { sigil => 'Tst', lf_number => '9170' } )->{last_modified}, '2026-11-30 10:05:00', 'the stored stamp is not set back' );

    my $same = events( { %$data, last_modified => '2026-11-30 10:05:00' } );
    is( scalar @$same, 1, 'a snapshot of the same age is compared' );
    is( $same->[0]->payload->{driver_status}, 'UTEL', '... and wins' );
    $driver->store->set_last_modified( $row->{id}, '2026-11-30 10:05:00' );

    my $newer = events( { %$data, status => 'Negativt svar', last_modified => '2026-11-30 10:06:00' } );
    is( scalar @$newer, 1, 'a newer snapshot is compared' );
    is( $newer->[0]->payload->{driver_status}, 'NEG', '... and emits the new status' );

    $driver->store->set_last_modified( $row->{id}, '2026-11-30 10:09:00' );
    is( scalar @{ events( { %$data, last_modified => undef } ) }, 1, 'a snapshot without a stamp is compared' );

    # a lost event is still healed from an older snapshot: there is no request to protect
    $driver->store->set_last_modified( $row->{id}, '2026-11-30 10:09:00' );
    request_of(9170)->delete;
    is( events($data)->[0]->type, 'received', 'without a request the older snapshot is still received' );
};

subtest 'an anonymised request is left alone' => sub {
    plan tests => 3;
    my $data = sample_request( { lf_number => '9150' } );
    my $row  = $driver->store->upsert( { sigil => 'Tst', lf_number => '9150', data => $data } );
    $driver->store->anonymise( $row->{id} );
    is_deeply( events($data), [], 'no events' );
    is( request_of(9150), undef, 'no request' );
    my $after = $driver->store->find( { sigil => 'Tst', lf_number => '9150' } );
    is( $after->{end_user}, undef, 'row stays anonymised' );
};

unregister_supply_driver();
$schema->storage->txn_rollback;
done_testing;

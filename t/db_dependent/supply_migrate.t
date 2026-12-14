#!/usr/bin/perl

=pod

=head1 supply_migrate

Supply::Migrate: open OUT_ requests of the legacy backend become supply requests; the
legacy rows are kept, flagged OUT_MIGRATED, and nothing talks to Libris.

=cut

use Modern::Perl;
use utf8;
use Test::More;
use Test::MockModule;

use C4::Context;
use t::lib::TestBuilder;
use t::lib::Mocks;
use Koha::Cache::Memory::Lite;
use Koha::Database;
use Koha::ILL::Requests;
use Koha::ILL::Request::Attribute;
use Koha::ILL::Supply;
use Koha::ILL::Supply::Registry;
use Koha::ILL::Supply::Requests;
use lib 't/lib';
use LibrisTestHelper qw(
    supply_framework_or_skip ensure_supply_tables supply_driver libris_config mock_client plugin unregister_supply_driver
);

supply_framework_or_skip();
ensure_supply_tables();

use_ok('Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate');

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;

my @logged;
my $logger_mock = Test::MockModule->new('Koha::Logger');
{
    package TestLog;
    sub new { return bless {}, shift }
    sub AUTOLOAD { our $AUTOLOAD; my ( $self, @args ) = @_; ( my $level = $AUTOLOAD ) =~ s/.*:://; return if $level eq 'DESTROY'; push @logged, [ $level, @args ]; return 1 }
}
$logger_mock->mock( get => sub { return TestLog->new } );

my $config = libris_config();
my $driver = supply_driver();
my $store  = $driver->store;
my $anon   = $builder->build_object( { class => 'Koha::Patrons' } );
t::lib::Mocks::mock_preference( 'AnonymousPatron', $anon->borrowernumber );

my $table = plugin()->get_qualified_table_name('libris_requests');
my $dbh   = $schema->storage->dbh;
my $migrate = Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate->new( { plugin => plugin() } );

my %text = (
    UTEL => 'Uteliggande', REM => 'Remitterad', LEV => 'Levererad', AVBEST => 'Avbeställd', AVSL => 'Avslutad',
);

my $seq = 0;
sub legacy {
    my ( $status, $orderid, %o ) = @_;
    $seq++;
    my $patron = $o{patron} // $builder->build_object( { class => 'Koha::Patrons', value => { cardnumber => "Zzz$seq" } } );
    my $biblio = $builder->build_sample_biblio;
    my $req    = $builder->build_object(
        {
            class => 'Koha::ILL::Requests',
            value => {
                backend        => 'Libris',
                status         => $status,
                orderid        => $orderid,
                medium         => $o{medium},
                borrowernumber => $patron->borrowernumber,
                biblio_id      => $biblio->biblionumber,
            }
        }
    );
    my ($code) = $status =~ /^\w+?_(\w+)$/;
    my @attrs = (
        [ requesting_library              => 'Tst' ],
        [ lf_number                       => $orderid ],
        [ request_id                      => "Tst-$orderid" ],
        [ title                           => "Testtitel $orderid" ],
        [ author                          => 'Författare, A' ],
        [ bib_id                          => "BIB$orderid" ],
        [ last_modified                   => '2026-11-30 10:00:00' ],
        [ end_user_last_name              => 'Testsson' ],
        [ end_user_library_card           => 'TESTCARD1' ],
        [ end_user_email                  => 'test@example.org' ],
        [ user_id                         => 'TESTCARD1' ],
        [ receiving_library_library_code  => $patron->cardnumber ],
        [ receiving_library_name          => 'Testbib' ],
        [ recipients_1_library_code       => $patron->cardnumber ],
        [ recipients_1_location           => 'Hylla' ],
        [ type                            => $o{medium} // 'Lån' ],
        [ media_type                      => $o{medium} // 'Lån' ],
    );
    @attrs = grep { $_->[0] ne 'requesting_library' } @attrs if $o{no_sigil};
    Koha::ILL::Request::Attribute->new( { illrequest_id => $req->id, type => $_->[0], value => $_->[1] } )->store for @attrs;
    return $req;
}
sub attrs_of { my ($r) = @_; return { map { $_->type => $_->value } Koha::ILL::Request::Attributes->search( { illrequest_id => $r->id } )->as_list } }
sub request_of { my ($lf) = @_; return Koha::ILL::Supply::Requests->search( { driver => 'Libris', external_id => "$lf" } )->next }
sub supply_count { my ($re) = @_; return scalar grep { request_of($_) } @$re }
sub count_of { my ( $report, $result ) = @_; return scalar grep { $_->{result} eq $result } @$report }
# the report entries of the orders this test created (the database may hold other open requests)
sub mine { my ( $report, $re ) = @_; return [ grep { ( $_->{orderid} // '' ) =~ $re } @$report ] }
sub store_row_count { my ($lf) = @_; my ($n) = $dbh->selectrow_array( "SELECT COUNT(*) FROM `$table` WHERE lf_number = ?", undef, "$lf" ); return $n }

my $utel   = legacy( 'OUT_UTEL',   '8101' );
my $lev    = legacy( 'OUT_LEV',    '8102', medium => 'Kopia' );
my $avbest = legacy( 'OUT_AVBEST', '8103' );
my $avsl   = legacy( 'OUT_AVSL',   '8104' );
my $incoming = legacy( 'IN_UTEL',  '8105' );
my $anonymous = legacy( 'OUT_REM', '8106', patron => $anon );
my %before = map { $_->id => attrs_of($_) } $utel, $lev, $avbest, $avsl;

subtest 'request_data' => sub {
    plan tests => 10;
    {
        my $many = legacy( 'OUT_UTEL', '8190' );
        Koha::ILL::Request::Attribute->new( { illrequest_id => $many->id, type => "recipients_$_\_location", value => "L$_" } )->store for 2, 10;
        my $d = Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate::request_data($many);
        is_deeply( [ map { $_->{location} } @{ $d->{recipients} } ], [ 'Hylla', 'L2', 'L10' ], 'recipients above 9 keep their order' );
        $many->delete;
    }
    my $data = Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate::request_data($lev);
    is( $data->{lf_number},  '8102',        'lf_number is the orderid' );
    is( $data->{media_type}, 'Kopia',       'media_type is the medium' );
    is( $data->{status},     'Levererad',   'status is the Libris text' );
    is( $data->{end_user}{last_name}, 'Testsson', 'end_user is a hash' );
    is( $data->{receiving_library}{name}, 'Testbib', 'receiving_library is a hash' );
    is_deeply( $data->{recipients}, [ { library_code => $lev->patron->cardnumber, location => 'Hylla' } ], 'recipients is a list' );
    ok( !exists $data->{type}, 'alias type is dropped' );
    is( $data->{request_id}, 'Tst-8102', 'the rest is top-level' );
    is( Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate::request_data($avbest)->{status}, 'Avbeställd', 'AVBEST text' );
};

subtest 'dry run writes nothing' => sub {
    plan tests => 9;
    my ( $mock, $calls ) = mock_client();
    my $report = mine( $migrate->run( { dry_run => 1 } ), qr/^81\d\d$/ );
    is( count_of( $report, 'would_migrate' ), 3, 'three would be migrated' );
    is( count_of( $report, 'skipped' ),       1, 'one skipped' );
    like( ( grep { $_->{result} eq 'skipped' } @$report )[0]{detail}, qr/anonymised/, 'because of the anonymous patron' );
    ok( !( grep { $_->{orderid} =~ /^(8104|8105)$/ } @$report ), 'OUT_AVSL and IN_ are not in the report' );
    is( supply_count( [ 8101 .. 8106 ] ), 0, 'no supply request' );
    is( scalar( grep { store_row_count($_) } 8101 .. 8106 ), 0, 'no store row' );
    is( Koha::ILL::Requests->find( $utel->id )->status, 'OUT_UTEL', 'no status change' );
    is( scalar @$calls, 0, 'no client call' );
    my $text = join "\n", map { join ' ', map { $_ // '' } grep { !ref } @$_ } @logged;
    unlike( $text . join( "\n", map { $_->{detail} } @$report ), qr/Testsson|TESTCARD1|example\.org/, 'no personal data in log or report' );
};

subtest 'real run' => sub {
    plan tests => 20;
    @logged = ();
    my ( $mock, $calls ) = mock_client();
    my $report = mine( $migrate->run( { dry_run => 0 } ), qr/^81\d\d$/ );
    is( count_of( $report, 'migrated' ), 3, 'three migrated' );
    is( count_of( $report, 'skipped' ),  1, 'one skipped' );
    is( scalar @$calls, 0, 'no client call' );

    my $r = request_of(8101);
    is( $r->status, 'requested', 'UTEL: requested' );
    is( $r->driver_status, 'UTEL', 'UTEL' );
    is( $r->service_type, 'Loan', 'Loan' );
    is( $r->supplier_reference, 'Tst-8101', 'supplier_reference is the request_id' );
    is( $r->biblio_id, $utel->biblio_id, 'biblio_id is kept' );
    $r = request_of(8102);
    is( $r->status, 'shipped', 'LEV: shipped' );
    is( $r->service_type, 'Copy', 'Copy' );
    $r = request_of(8103);
    is( $r->status, 'requested', 'AVBEST: requested' );
    is( $r->driver_status, 'AVBEST', 'AVBEST' );
    is( $r->pending_action, 'cancel', 'pending cancel' );

    my $row = $store->find( { sigil => 'Tst', lf_number => '8101' } );
    is( $row->{legacy_illrequest_id}, $utel->id, 'legacy_illrequest_id' );
    is( $row->{last_modified}, '2026-11-30 10:00:00', 'last_modified' );
    is( $row->{end_user}{end_user}{last_name}, 'Testsson', 'end user in the store row' );

    is( Koha::ILL::Requests->find( $_->id )->status, 'OUT_MIGRATED', 'migrated row flagged' ) for $utel;
    is_deeply( { map { $_->id => attrs_of( Koha::ILL::Requests->find( $_->id ) ) } $utel, $lev, $avbest, $avsl }, \%before, 'legacy attributes untouched' );
    is( Koha::ILL::Requests->find( $avsl->id )->status, 'OUT_AVSL', 'OUT_AVSL untouched' );
    my $text = join "\n", map { join ' ', map { $_ // '' } grep { !ref } @$_ } @logged;
    unlike( $text . join( "\n", map { $_->{detail} } @$report ), qr/Testsson|TESTCARD1|example\.org/, 'no personal data in log or report' );
};

subtest 'idempotent' => sub {
    plan tests => 5;
    my ( $mock, $calls ) = mock_client();
    my $n = supply_count( [ 8101 .. 8106 ] );
    # the anonymous-patron row stays open, so it is reported as skipped each time
    is_deeply( [ grep { $_->{result} ne 'skipped' } @{ mine( $migrate->run( { dry_run => 0 } ), qr/^81\d\d$/ ) } ], [], 'second run: nothing migrated or failed' );
    is( supply_count( [ 8101 .. 8106 ] ), $n, 'nothing created' );
    Koha::ILL::Requests->find( $utel->id )->status('OUT_UTEL')->store;
    my $report = $migrate->run( { dry_run => 0 } );
    is( count_of( mine( $report, qr/^8101$/ ), 'linked' ), 1, 'the reset row is linked to the supply request it already has' );
    is( Koha::ILL::Supply::Requests->search( { driver => 'Libris', external_id => '8101' } )->count, 1, 'still one supply request' );
    is( Koha::ILL::Requests->find( $utel->id )->status, 'OUT_MIGRATED', 'flagged again' );
};

subtest 'no sigil, and a failing row' => sub {
    plan tests => 7;
    my $nosigil = legacy( 'OUT_UTEL', '8201', no_sigil => 1 );
    plugin()->save_config( { %$config, libraries => { Tst => { libris_key => 'testkey' }, Tsu => { libris_key => 'otherkey' } } } );
    my $migrate2 = Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate->new( { plugin => plugin() } );
    my ( $mock, $calls ) = mock_client();
    my $report = mine( $migrate2->run( { dry_run => 0 } ), qr/^8[12]\d\d$/ );
    my ($entry) = grep { $_->{orderid} eq '8201' } @$report;
    is( scalar( grep { $_->{result} ne 'skipped' } @$report ), 0, 'nothing else is open' );
    is( $entry->{result}, 'skipped', 'skipped' );
    like( $entry->{detail}, qr/no sigil/, 'no sigil' );
    is( Koha::ILL::Requests->find( $nosigil->id )->status, 'OUT_UTEL', 'untouched' );

    plugin()->save_config($config);
    legacy( 'OUT_UTEL', '8202' );
    legacy( 'OUT_UTEL', '8203' );
    my $migrate3 = Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate->new( { plugin => plugin() } );
    my $real = \&Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver::events_for_request;
    my $dmock = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver');
    $dmock->mock( events_for_request => sub { my ( $s, $a ) = @_; die "boom\n" if $a->{data}{lf_number} eq '8202'; return $real->(@_) } );
    $report = mine( $migrate3->run( { dry_run => 0 } ), qr/^82\d\d$/ );
    my %by = map { $_->{orderid} => $_ } @$report;
    is( $by{8202}{result}, 'error', 'the failing row is an error' );
    is( $by{8203}{result}, 'migrated', 'the others are migrated' );
    is( Koha::ILL::Requests->search( { orderid => '8202' } )->next->status, 'OUT_UTEL', 'the failing row is untouched' );
};


subtest 'a request that exists already is linked, not rewritten' => sub {
    plan tests => 13;
    # 8301 is open and has moved on (LAST) in supply; 8302 is closed
    my $open   = legacy( 'OUT_UTEL', '8301' );
    my $closed = legacy( 'OUT_UTEL', '8302' );
    for my $leg ( $open, $closed ) {
        my $o = $leg->orderid;
        my $data = Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate::request_data($leg);
        my $partner = $driver->partner_for( { sigil => 'Tst', library_code => $leg->patron->cardnumber, patron => $leg->patron, lf_number => $o } );
        my $events = $driver->events_for_request( { sigil => 'Tst', data => $data, partner => $partner, biblio_id => $leg->biblio_id } );
        Koha::ILL::Supply->process_event($_) for @$events;
    }
    request_of(8301)->transition( 'requested', { driver_status => 'LAST' } );
    my $c = request_of(8302);
    $c->transition( $c->status, { driver_status => 'AVSL' } );
    $driver->store->anonymise_for_request($c);

    my $payload_before = $dbh->selectrow_array( "SELECT payload FROM `$table` WHERE lf_number = '8301'" );
    my ( $mock, $calls ) = mock_client();

    my $dry = mine( $migrate->run( { dry_run => 1 } ), qr/^83\d\d$/ );
    is_deeply( { map { $_->{orderid} => $_->{result} } @$dry }, { 8301 => 'would_link', 8302 => 'would_link_closed' }, 'dry run tells them apart' );
    is( Koha::ILL::Requests->find( $open->id )->status, 'OUT_UTEL', 'dry run writes nothing' );

    my $report = mine( $migrate->run( { dry_run => 0 } ), qr/^83\d\d$/ );
    is_deeply( { map { $_->{orderid} => $_->{result} } @$report }, { 8301 => 'linked', 8302 => 'linked_closed' }, 'linked and linked_closed' );
    is( scalar @$calls, 0, 'no client call' );
    is( request_of(8301)->driver_status, 'LAST', 'the open request keeps its status' );
    is( $dbh->selectrow_array( "SELECT payload FROM `$table` WHERE lf_number = '8301'" ), $payload_before, 'the store payload is not rewritten' );
    is( $driver->store->find( { sigil => 'Tst', lf_number => '8301' } )->{legacy_illrequest_id}, $open->id, 'the row is linked to the legacy request' );
    is( Koha::ILL::Requests->find( $open->id )->status, 'OUT_MIGRATED', 'legacy row flagged' );
    is( attrs_of( Koha::ILL::Requests->find( $open->id ) )->{end_user_last_name}, 'Testsson', 'an open request keeps its legacy attributes' );

    my $leg = Koha::ILL::Requests->find( $closed->id );
    is( $leg->status, 'OUT_MIGRATED', 'closed: legacy row flagged' );
    my $a = attrs_of($leg);
    is_deeply( [ map { $a->{$_} } qw( end_user_last_name end_user_email user_id ) ], [ '', '', '' ], 'closed: legacy personal attributes blanked' );
    is( $leg->borrowernumber, $anon->borrowernumber, 'closed: legacy patron is the anonymous patron' );
    my ($raw) = $dbh->selectrow_array( "SELECT CONCAT_WS(' ', payload, end_user) FROM `$table` WHERE lf_number = '8302'" );
    unlike( $raw, qr/Testsson|TESTCARD1|example\.org/, 'closed: no personal data in the store' );
};

subtest 'an unconfigured sigil is skipped' => sub {
    plan tests => 3;
    my $odd = legacy( 'OUT_UTEL', '8401' );
    $odd->extended_attributes->find( { type => 'requesting_library' } )->update( { value => 'Qqq' } );
    my ( $mock, $calls ) = mock_client();
    my ($entry) = @{ mine( $migrate->run( { dry_run => 0 } ), qr/^8401$/ ) };
    is( $entry->{result}, 'skipped', 'skipped' );
    like( $entry->{detail}, qr/sigil not configured/, 'reason' );
    is( Koha::ILL::Requests->find( $odd->id )->status, 'OUT_UTEL', 'untouched' );
};

subtest 'errors are reported without values' => sub {
    plan tests => 5;
    my $bad = legacy( 'OUT_UTEL', '8501' );
    my $dmock = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver');
    my $real  = \&Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver::events_for_request;
    $dmock->mock(
        events_for_request => sub {
            die "DBD::mysql::st execute failed: Duplicate entry [for Statement \"INSERT\" with ParamValues: 0='Test Testsson', 1='TESTCARD1']\n";
        }
    );
    @logged = ();
    my ($entry) = @{ mine( $migrate->run( { dry_run => 0 } ), qr/^8501$/ ) };
    is( $entry->{result}, 'error', 'error' );
    is( $entry->{detail}, 'error', 'a fixed text for database errors' );
    $dmock->mock( events_for_request => sub { die "malformed JSON string, neither tag, array, object, number, string or atom, at character offset 3 (before \"Test Testsson TESTCARD1\") at x line 1\n" } );
    @logged = ();
    ($entry) = @{ mine( $migrate->run( { dry_run => 0 } ), qr/^8501$/ ) };
    my $text = join "\n", $entry->{detail}, map { join ' ', map { $_ // '' } grep { !ref } @$_ } @logged;
    unlike( $text, qr/Testsson|TESTCARD1/, 'no value in report or log' );
    is( $entry->{detail}, 'error', 'an unknown error is a fixed text' );
    $dmock->mock( events_for_request => sub { die "Libris Tst/8501: unknown status\n" } );
    ($entry) = @{ mine( $migrate->run( { dry_run => 0 } ), qr/^8501$/ ) };
    is( $entry->{detail}, 'Libris Tst/8501: unknown status', 'a reason of our own code is kept' );
};

subtest 'a failure after partner and store writes rolls everything back' => sub {
    plan tests => 6;
    my $leg  = legacy( 'OUT_LEV', '8601' );
    my $code = $leg->patron->cardnumber;
    my $real = \&Koha::ILL::Supply::process_event;
    my @types;
    my $pmock = Test::MockModule->new('Koha::ILL::Supply');
    $pmock->mock(
        process_event => sub {
            my ( $class, $event ) = @_;
            push @types, $event->type if ( $event->payload->{external_id} // '' ) eq '8601';
            die "late failure\n" if $event->type eq 'status_changed';
            return $real->( $class, $event );
        }
    );
    my ($entry) = @{ mine( $migrate->run( { dry_run => 0 } ), qr/^8601$/ ) };
    is( $entry->{result}, 'error', 'error' );
    is_deeply( \@types, [ 'received', 'status_changed' ], 'it failed on the second event' );
    is( store_row_count(8601), 0, 'no store row' );
    is( Koha::ILL::Supply::Partners->search( { driver => 'Libris', external_id => $code } )->count, 0, 'no new partner' );
    is( supply_count( [8601] ), 0, 'no supply request' );
    is( Koha::ILL::Requests->find( $leg->id )->status, 'OUT_LEV', 'legacy status unchanged' );
};

subtest 'store rows and requests that the lookup by partner misses' => sub {
    plan tests => 16;
    my ( $mock, $calls ) = mock_client();
    # the receiving library code is not the cardnumber of the patron, so the partner is not found
    my $mismatch = sub {
        my ($lf) = @_;
        my $leg = legacy( 'OUT_UTEL', $lf );
        $leg->extended_attributes->find( { type => $_ } )->delete for qw( receiving_library_library_code );
        $leg->patron->cardnumber( 'Other' . $lf )->store;
        return $leg;
    };

    # an anonymised store row for the orderid
    my $a = $mismatch->('8701');
    $store->upsert( { sigil => 'Tst', lf_number => '8701', data => { lf_number => '8701', status => 'Uteliggande', end_user => { last_name => 'Testsson' } } } );
    $store->anonymise( $store->find( { sigil => 'Tst', lf_number => '8701' } )->{id} );
    my ($entry) = @{ mine( $migrate->run( { dry_run => 1 } ), qr/^8701$/ ) };
    is( $entry->{result}, 'would_link_closed', 'dry run: closed' );
    ($entry) = @{ mine( $migrate->run( { dry_run => 0 } ), qr/^8701$/ ) };
    is( $entry->{result}, 'linked_closed', 'linked_closed' );
    my $leg = Koha::ILL::Requests->find( $a->id );
    is( $leg->status, 'OUT_MIGRATED', 'flagged' );
    is( attrs_of($leg)->{end_user_last_name}, '', 'legacy attributes blanked' );
    is( $leg->borrowernumber, $anon->borrowernumber, 'anonymous patron' );
    is( supply_count( [8701] ), 0, 'no supply request' );

    # a live store row
    my $b = $mismatch->('8702');
    $store->upsert( { sigil => 'Tst', lf_number => '8702', data => { lf_number => '8702', status => 'Uteliggande', title => 'Kept', end_user => { last_name => 'Fresh' } } } );
    my $before = $dbh->selectrow_array( "SELECT CONCAT_WS('|', payload, end_user) FROM `$table` WHERE lf_number = '8702'" );
    ($entry) = @{ mine( $migrate->run( { dry_run => 0 } ), qr/^8702$/ ) };
    is( $entry->{result}, 'skipped', 'a live store row without a supply request is skipped' );
    like( $entry->{detail}, qr/run the poll first/, 'with its reason' );
    ($entry) = @{ mine( $migrate->run( { dry_run => 1 } ), qr/^8702$/ ) };
    is( $entry->{result}, 'skipped', 'dry run: the same' );
    is( $dbh->selectrow_array( "SELECT CONCAT_WS('|', payload, end_user) FROM `$table` WHERE lf_number = '8702'" ), $before, 'the store row is untouched' );
    is( $store->find( { sigil => 'Tst', lf_number => '8702' } )->{legacy_illrequest_id}, undef, 'no legacy id set' );
    is( Koha::ILL::Requests->find( $b->id )->status, 'OUT_UTEL', 'legacy row not flagged' );
    is( supply_count( [8702] ), 0, 'no supply request' );

    # no events and no supply request is an error, and nothing is flagged
    my $c = legacy( 'OUT_UTEL', '8703' );
    my $dmock = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver');
    $dmock->mock( events_for_request => sub { return [] } );
    ($entry) = @{ mine( $migrate->run( { dry_run => 0 } ), qr/^8703$/ ) };
    is( $entry->{result}, 'error', 'no events: error' );
    like( $entry->{detail}, qr/no events/, 'with its reason' );
    is( Koha::ILL::Requests->find( $c->id )->status, 'OUT_UTEL', 'nothing flagged' );
};

subtest 'an open request without a store row gets one, so Close can blank the legacy copy' => sub {
    plan tests => 6;
    my ( $mock, $calls ) = mock_client();
    my $leg = legacy( 'OUT_UTEL', '8801' );
    my $partner = $driver->partner_for( { sigil => 'Tst', library_code => $leg->patron->cardnumber, patron => $leg->patron, lf_number => '8801' } );
    Koha::ILL::Supply->process_event($_) for @{ $driver->events_for_request( { sigil => 'Tst', data => Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate::request_data($leg), partner => $partner, biblio_id => $leg->biblio_id } ) };
    $dbh->do( "DELETE FROM `$table` WHERE lf_number = '8801'" );
    my ($entry) = @{ mine( $migrate->run( { dry_run => 0 } ), qr/^8801$/ ) };
    is( $entry->{result}, 'linked', 'linked' );
    my $row = $store->find( { sigil => 'Tst', lf_number => '8801' } );
    is( $row->{legacy_illrequest_id}, $leg->id, 'a store row carries the legacy id' );
    is( $row->{ill_supply_request_id}, request_of(8801)->id, 'linked to the request' );
    ok( $driver->_close( request_of(8801) ), 'Close' );
    my $l = Koha::ILL::Requests->find( $leg->id );
    is( attrs_of($l)->{end_user_last_name}, '', 'the legacy copy is blanked' );
    is( $l->borrowernumber, $anon->borrowernumber, 'anonymous patron' );
};

subtest 'conservative cases' => sub {
    plan tests => 23;
    my ( $mock, $calls ) = mock_client();
    my $supply = sub {
        my ($leg) = @_;
        my $o = $leg->orderid;
        my $partner = $driver->partner_for( { sigil => 'Tst', library_code => $leg->patron->cardnumber, patron => $leg->patron, lf_number => $o } );
        Koha::ILL::Supply->process_event($_) for @{ $driver->events_for_request( { sigil => 'Tst', data => Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate::request_data($leg), partner => $partner, biblio_id => $leg->biblio_id } ) };
    };

    # two legacy rows, one order
    my $first  = legacy( 'OUT_UTEL', '8903' );
    my $second = legacy( 'OUT_UTEL', '8903' );
    my $report = mine( $migrate->run( { dry_run => 0 } ), qr/^8903$/ );
    is_deeply( [ map { $_->{result} } @$report ], [ 'migrated', 'skipped' ], 'first migrated, second skipped' );
    is( $report->[1]{detail}, 'order already carried by legacy request ' . $first->id, 'with the id of the first' );
    is( $store->find( { sigil => 'Tst', lf_number => '8903' } )->{legacy_illrequest_id}, $first->id, 'the store row still carries the first id' );
    is_deeply( [ map { Koha::ILL::Requests->find( $_->id )->status } $first, $second ], [ 'OUT_MIGRATED', 'OUT_UTEL' ], 'statuses' );

    # closed request whose store row is still live
    my $live = legacy( 'OUT_UTEL', '8901' );
    $supply->($live);
    my $r = request_of(8901);
    $r->transition( $r->status, { driver_status => 'AVSL' } );
    ok( $store->find( { sigil => 'Tst', lf_number => '8901' } )->{end_user}, 'precondition: the row holds the end user' );
    my ($entry) = @{ mine( $migrate->run( { dry_run => 0 } ), qr/^8901$/ ) };
    is( $entry->{result}, 'linked_closed', 'linked_closed' );
    is( $store->find( { sigil => 'Tst', lf_number => '8901' } )->{end_user}, undef, 'the live row is anonymised too' );

    # no AnonymousPatron
    my $nope = legacy( 'OUT_UTEL', '8902' );
    $supply->($nope);
    $r = request_of(8902);
    $r->transition( $r->status, { driver_status => 'AVSL' } );
    t::lib::Mocks::mock_preference( 'AnonymousPatron', '' );
    ($entry) = @{ mine( $migrate->run( { dry_run => 0 } ), qr/^8902$/ ) };
    t::lib::Mocks::mock_preference( 'AnonymousPatron', $anon->borrowernumber );
    is( $entry->{result}, 'skipped', 'skipped' );
    is( $entry->{detail}, 'AnonymousPatron not set', 'reason' );
    my $l = Koha::ILL::Requests->find( $nope->id );
    is( $l->status, 'OUT_UTEL', 'legacy row untouched' );
    is( attrs_of($l)->{end_user_last_name}, 'Testsson', 'attributes untouched' );

    # odd order ids: never echoed
    @logged = ();
    my @odd = map { legacy( 'OUT_UTEL', $_ ) } "Test Testsson", "Åke", "123\n";
    my $all = $migrate->run( { dry_run => 0 } );
    for my $o (@odd) {
        ($entry) = grep { $_->{illrequest_id} == $o->id } @$all;
        is( $entry->{result}, 'skipped', 'invalid order id: skipped' );
        is( $entry->{orderid}, undef, 'the report has no orderid' );
        is( Koha::ILL::Requests->find( $o->id )->status, 'OUT_UTEL', 'untouched' );
    }
    is( $entry->{detail}, 'invalid order id', 'reason without the value' );
    my $text = join "\n", map { join ' ', map { $_ // '' } grep { !ref } @$_ } @logged;
    unlike( $text, qr/Testsson|Åke|123\n/, 'the log does not echo them' );
    # Testsson alone is a valid ASCII id
    my $ok = legacy( 'OUT_UTEL', 'Testsson' );
    ($entry) = grep { $_->{illrequest_id} == $ok->id } @{ $migrate->run( { dry_run => 1 } ) };
    is( $entry->{result}, 'would_migrate', 'a valid ASCII id passes' );
};

subtest 'ambiguous cells are skipped for an operator' => sub {
    plan tests => 8;
    my ( $mock, $calls ) = mock_client();
    my $supply = sub {
        my ($leg) = @_;
        my $partner = $driver->partner_for( { sigil => 'Tst', library_code => $leg->patron->cardnumber, patron => $leg->patron, lf_number => $leg->orderid } );
        Koha::ILL::Supply->process_event($_) for @{ $driver->events_for_request( { sigil => 'Tst', data => Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate::request_data($leg), partner => $partner, biblio_id => $leg->biblio_id } ) };
    };
    # (a) open request, the store row of the sigil is closed
    my $a = legacy( 'OUT_UTEL', '8911' );
    $supply->($a);
    $dbh->do("DELETE FROM `$table` WHERE lf_number = '8911'");
    $store->upsert( { sigil => 'Tst', lf_number => '8911', data => { lf_number => '8911', status => 'Uteliggande', end_user => { last_name => 'Testsson' } } } );
    $store->anonymise( $store->find( { sigil => 'Tst', lf_number => '8911' } )->{id} );
    # (b) open request, another sigil's row carries another legacy id
    my $b = legacy( 'OUT_UTEL', '8912' );
    $supply->($b);
    $dbh->do("DELETE FROM `$table` WHERE lf_number = '8912'");
    my $other = $store->upsert( { sigil => 'Tsx', lf_number => '8912', data => { lf_number => '8912', status => 'Uteliggande' }, legacy_illrequest_id => 999999 } );
    $store->link( $other->{id}, request_of(8912)->id );
    for my $dry ( 1, 0 ) {
        my $report = mine( $migrate->run( { dry_run => $dry } ), qr/^891[12]$/ );
        my %by = map { $_->{orderid} => $_ } @$report;
        is( $by{8911}{detail}, 'store row closed but request open: resolve manually', "dry=$dry: (a)" );
        is( $by{8912}{detail}, 'order already carried by legacy request 999999', "dry=$dry: (b)" );
    }
    is_deeply( [ map { Koha::ILL::Requests->find( $_->id )->status } $a, $b ], [ 'OUT_UTEL', 'OUT_UTEL' ], 'legacy rows untouched' );
    is( attrs_of( Koha::ILL::Requests->find( $a->id ) )->{end_user_last_name}, 'Testsson', 'attributes untouched' );
    is( store_row_count(8912), 1, 'no second store row' );
    is( request_of(8911)->driver_status, 'UTEL', 'the request is untouched' );
};

subtest 'a migrated request can be read' => sub {
    plan tests => 4;
    my $request = request_of(8101);
    my ( $mock, $calls ) = mock_client(
        { update => sub { return { status => 'Läst', last_modified => '2026-12-01 09:00:00' } } }
    );
    ok( Koha::ILL::Supply->perform_action( $request, 'Read', {} ), 'perform_action Read' );
    my @updates = grep { $_->[0] eq 'update' } @$calls;
    is( $updates[0][1], 'Tst', 'sent as the sigil' );
    is( $store->find( { sigil => 'Tst', lf_number => '8101' } )->{last_modified}, '2026-12-01 09:00:00', 'the stored last_modified follows the answer' );
    is( $request->discard_changes->driver_status, 'LAST', 'LAST' );
};

subtest 'upgrade runs the migration' => sub {
    plan tests => 17;
    my $plugin = plugin();
    my $before = $plugin->retrieve_data('last_upgraded');
    # CREATE TABLE commits implicitly: the tables exist already, and the test's rows must stay in the transaction
    my $sm = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris::Supply::Store');
    $sm->mock( install => sub { return } );
    delete local $ENV{LIBRIS_SKIP_UPGRADE_MIGRATION};
    my $row     = legacy( 'OUT_UTEL', '8401' );
    my $skipped = legacy( 'OUT_REM', '8402', patron => $anon );    # skipped: anonymised patron
    my ( $mock, $calls ) = mock_client();
    my @warnings;
    {
        local $SIG{__WARN__} = sub { push @warnings, @_ };
        is( $plugin->upgrade, 1, 'upgrade returns 1' );
    }
    is( Koha::ILL::Requests->find( $row->id )->status, 'OUT_MIGRATED', 'the open request is migrated' );
    ok( request_of(8401), '... to a supply request' );
    my @summary = grep { /migrated \d+ requests to supply requests/ } @warnings;
    is( scalar @summary, 1, 'one summary line' );
    like( $summary[0], qr/\ALibris ILL backend: migrated [1-9]\d* requests to supply requests, skipped [1-9]\d*, errors 0; run tools\/migrate_supply\.pl -v for details\n\z/, 'in the documented form, with a pointer to the tool when something was skipped' );
    unlike( $summary[0], qr/Testsson|TESTCARD1|example\.org|8401|8402/, '... without personal data' );
    like( $plugin->retrieve_data('last_supply_migration'), qr/\A\d{4}-\d\d-\d\d \d\d:\d\d:\d\d: migrated [1-9]\d*, skipped [1-9]\d*, errors 0\z/, 'a summary is kept in the plugin data' );

    my $payload = $dbh->selectrow_array( "SELECT payload FROM `$table` WHERE lf_number = '8401'" );
    my $count   = Koha::ILL::Supply::Requests->search( { driver => 'Libris' } )->count;
    @warnings = ();
    {
        local $SIG{__WARN__} = sub { push @warnings, @_ };
        is( $plugin->upgrade, 1, 'a second upgrade returns 1' );
    }
    is( Koha::ILL::Supply::Requests->search( { driver => 'Libris' } )->count, $count, '... and creates nothing' );
    is( $dbh->selectrow_array( "SELECT payload FROM `$table` WHERE lf_number = '8401'" ), $payload, '... and changes nothing' );

    # with the flag (set by the tool) the upgrade installs but does not migrate
    {
        my $called = 0;
        my $mm = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate');
        $mm->mock( run => sub { $called++; die "must not run\n" } );
        $plugin->store_data( { last_supply_migration => 'unchanged' } );
        local $ENV{LIBRIS_SKIP_UPGRADE_MIGRATION} = 1;
        @warnings = ();
        my $result;
        {
            local $SIG{__WARN__} = sub { push @warnings, @_ };
            $result = $plugin->upgrade;
        }
        is( $result, 1, 'with the flag the upgrade still returns 1' );
        is( $called, 0, '... and does not migrate' );
        unlike( join( '', @warnings ), qr/migration|supply requests/i, '... and warns nothing about a migration' );
        is( $plugin->retrieve_data('last_supply_migration'), 'unchanged', '... and keeps the last summary' );
    }

    # a failure only warns, and what is logged is safe
    my $mm = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate');
    my $reason = "Testsson TESTCARD1 test\@example.org\n";
    $mm->mock( run => sub { die $reason } );
    @warnings = @logged = ();
    my $result;
    {
        local $SIG{__WARN__} = sub { push @warnings, @_ };
        $result = $plugin->upgrade;
    }
    is( $result, 1, 'a failing migration does not fail the upgrade' );
    like( join( '', @warnings ), qr/migration/i, '... it warns' );
    my $text = join "\n", map { join ' ', map { $_ // '' } grep { !ref } @$_ } @logged;
    unlike( $text . join( '', @warnings ), qr/Testsson|TESTCARD1|example\.org/, '... without the text of the error' );
    $plugin->store_data( { last_upgraded => $before } ) if defined $before;
};

subtest 'upgrade logs a failure with its safe reason' => sub {
    plan tests => 2;
    my $sm = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris::Supply::Store');
    $sm->mock( install => sub { return } );
    delete local $ENV{LIBRIS_SKIP_UPGRADE_MIGRATION};
    my $mm = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate');
    $mm->mock( run => sub { die "Libris Tst/8402: no receiving library for Testsson\n" } );
    @logged = ();
    {
        local $SIG{__WARN__} = sub { };
        plugin()->upgrade;
    }
    my @errors = grep { $_->[0] eq 'error' } @logged;
    is( scalar @errors, 1, 'one error is logged' );
    like( $errors[0][1], qr/\ALibris migration on upgrade failed: Libris Tst\/8402: no receiving library\z/, '... with the reason our own code gives, and nothing else of the text' );
};

subtest 'an upgrade triggered by the constructor migrates once' => sub {
    plan tests => 13;
    my $installs = 0;
    my $sm = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris::Supply::Store');
    $sm->mock( install => sub { $installs++; return 1 } );    # no DDL inside the transaction
    delete local $ENV{LIBRIS_SKIP_UPGRADE_MIGRATION};

    my @rows = map { legacy( 'OUT_UTEL', $_ ) } 8551 .. 8553;
    my ( $mock, $calls ) = mock_client();

    # what a run will find: the transaction may hold open requests of earlier subtests
    my %expect;
    $expect{ $_->{result} }++ for @{ $migrate->run( { dry_run => 1 } ) };
    my $migrated = ( $expect{would_migrate} // 0 ) + ( $expect{would_link} // 0 ) + ( $expect{would_link_closed} // 0 );
    my ( $skipped, $errors ) = ( $expect{skipped} // 0, $expect{error} // 0 );
    my $counts = sprintf( 'migrated %d, skipped %d, errors %d', $migrated, $skipped, $errors );
    cmp_ok( $migrated, ">=", 3, "precondition: the three open requests would be migrated" ) or diag explain [ grep { ( $_->{orderid} // "" ) =~ /^855/ } @{ $migrate->run( { dry_run => 1 } ) } ];

    my $runs = 0;
    my $mm   = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate');
    $mm->mock( run => sub { $runs++; return $mm->original('run')->(@_) } );

    # As when Koha starts after the new version was put in place: an older version is recorded,
    # no plugin object is cached, and the driver comes from the plugin's hook.
    my $plugin = plugin();
    my @keys   = qw( __INSTALLED__ __ENABLED__ __INSTALLED_VERSION__ last_supply_migration last_upgraded );
    my %saved  = map { $_ => scalar $plugin->retrieve_data($_) } @keys;
    $plugin->store_data( { __INSTALLED__ => 1, __ENABLED__ => 1, __INSTALLED_VERSION__ => '1.9.0', last_supply_migration => 'none yet' } );
    unregister_supply_driver();
    Koha::Cache::Memory::Lite->flush;

    my @warnings;
    my $new;
    {
        local $SIG{__WARN__} = sub { push @warnings, @_ };
        $new = Koha::Plugin::Com::OpenFifth::Libris->new( { enable_plugins => 1 } );
    }
    ok( $new, 'the plugin is constructed' );
    is( $runs,     1, 'the migration ran once' );
    is( $installs, 1, '... in one upgrade' );
    my @summary = grep { /migrated \d+ requests to supply requests/ } @warnings;
    is( scalar @summary, 1, 'one summary line' ) or diag explain \@warnings;
    like( $summary[0] // '', qr/\ALibris ILL backend: migrated $migrated requests to supply requests, skipped $skipped, errors $errors\b/, '... with the final counts' );
    unlike( join( '', @warnings ), qr/failed during upgrade|migration to supply requests failed/, 'nothing reported as failed' );
    like( $new->retrieve_data('last_supply_migration'), qr/\A\d{4}-\d\d-\d\d \d\d:\d\d:\d\d: \Q$counts\E\z/, 'last_supply_migration holds the final counts' );
    is( ( scalar grep { Koha::ILL::Requests->find( $_->id )->status eq 'OUT_MIGRATED' } @rows ), 3, 'the three requests are migrated' );
    is( supply_count( [ 8551 .. 8553 ] ), 3, '... to three supply requests' );
    is( Koha::ILL::Supply::Requests->search( { driver => 'Libris', external_id => [ 8551 .. 8553 ] } )->count, 3, '... one each' );
    is( $new->retrieve_data('__INSTALLED_VERSION__'), $new->get_metadata->{version}, 'the new version is recorded' );

    # another process holds the migration lock: this one upgrades without migrating
    my $other = Koha::Database->dbh;
    my ($name) = Koha::Plugin::Com::OpenFifth::Libris::_migration_lock_name();
    $other->selectrow_array( 'SELECT GET_LOCK(?, 0)', undef, $name ) or die "could not take the lock\n";
    legacy( 'OUT_UTEL', 8554 );
    $new->store_data( { last_supply_migration => 'unchanged' } );
    ( $runs, @warnings ) = (0);
    my $result;
    {
        local $SIG{__WARN__} = sub { push @warnings, @_ };
        $result = $new->upgrade;
    }
    $other->selectrow_array( 'SELECT RELEASE_LOCK(?)', undef, $name );
    $other->disconnect;
    is_deeply(
        [ $result, $runs, scalar( grep { /supply requests|migration/i } @warnings ), $new->retrieve_data('last_supply_migration'), scalar request_of(8554) ],
        [ 1,       0,     0,                                      'unchanged',                                  undef ],
        'while another process migrates: the upgrade succeeds, migrates nothing, warns nothing and keeps the summary'
    );

    $plugin->store_data( { map { $_ => $saved{$_} } grep { defined $saved{$_} } @keys } );
    Koha::Cache::Memory::Lite->flush;
    Koha::ILL::Supply::Registry->register($driver);
};

subtest 'the migrate_supply tool' => sub {
    plan tests => 7;
    my $tool = 'Koha/Plugin/Com/OpenFifth/Libris/tools/migrate_supply.pl';
    ok( -f $tool, 'the tool exists' );
    is( system("$^X -c $tool 2>/dev/null"), 0, 'perl -c passes' );
    my $out = qx{$^X $tool --help 2>/dev/null};
    like( $out, qr/--confirm/, '--help prints the usage' );
    # Not run for real here: constructing the plugin can run its upgrade (DDL commits) on the shared database.
    open my $fh, '<', $tool or die $!;
    my $code = do { local $/; <$fh> };
    like( $code, qr/BEGIN \{ \$ENV\{LIBRIS_SKIP_UPGRADE_MIGRATION\} = 1 \}.*Libris->new/s, 'it sets the flag before the plugin is constructed' );
    like( $code, qr/no ILL supply drivers/, 'it says clearly when the supply framework is missing' );
    like( $code, qr/dry_run => \$confirm \? 0 : 1/, 'and migrates only with --confirm' );
    like( $code, qr/version is already recorded.*if grep \{ \/\^would_\/ \} keys %count/s, 'a dry run with pending work says the version is already recorded' );
};

$schema->storage->txn_rollback;
done_testing();

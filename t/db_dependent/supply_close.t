#!/usr/bin/perl

=pod

=head1 supply_close

The Close action of the Libris supply driver: it calls Libris not at all, anonymises the
plugin's copy of the request (end user and the free-text message) and, for a migrated
request, the legacy ILL request and its stub record, and completes the request.

=cut

use Modern::Perl;
use utf8;
use Test::More;
use Test::Exception;
use Test::MockModule;

use C4::Context;
use t::lib::TestBuilder;
use t::lib::Mocks;
use Koha::Biblios;
use Koha::Database;
use Koha::ILL::Requests;
use Koha::ILL::Request::Attribute;
use Koha::ILL::Supply;
use Koha::ILL::Supply::Requests;
use Koha::Items;
use lib 't/lib';
use LibrisTestHelper qw(
    fixture supply_framework_or_skip ensure_supply_tables supply_driver
    unregister_supply_driver libris_config mock_client plugin
);

supply_framework_or_skip();

# CREATE TABLE commits implicitly, so it happens before the transaction starts
ensure_supply_tables();

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;

my @logged;
my @perl_warnings;
local $SIG{__WARN__} = sub { push @perl_warnings, @_ };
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

sub request_of { my ($lf) = @_; return Koha::ILL::Supply::Requests->search( { driver => 'Libris', external_id => "$lf" } )->next }
sub raw_row    { my ($lf) = @_; return join "\n", map { $_ // '' } $dbh->selectrow_array( "SELECT payload, end_user FROM `$table` WHERE lf_number = ?", undef, "$lf" ) }

# The fixtures name the bibliographic author like the end user; the privacy checks look for
# the end user's name, so the author is changed here.
sub poll_with {
    my (%by_mode) = @_;
    my ( $mock, $calls ) = mock_client(
        {
            get => sub {
                my ( $self, @a ) = @_;
                return fixture('library_Zzz') if $a[1] =~ m{^libraries/};
                if ( $a[1] =~ m{^illrequests/__sigil__/(\w+)} && $by_mode{$1} ) {
                    return { count => scalar @{ $by_mode{$1} }, ill_requests => $by_mode{$1} };
                }
                return { count => 0, ill_requests => [] };
            }
        }
    );
    my $result = Koha::ILL::Supply->poll_all( { driver => 'Libris' } );
    return ( $result, $calls );
}

sub libris_data {
    my ( $mode, $lf, $text, $extra ) = @_;
    my $data = fixture($mode)->{ill_requests}[0];
    $data->{author}     = 'Författare, A';
    $data->{lf_number}  = $lf;
    $data->{request_id} = "Tst-$lf";
    $data->{status}     = $text if $text;
    return { %$data, %{ $extra || {} } };
}

# 9107 shipped (Levererad), 9106 unfilled (Negativt svar), 9301 a shipped request carrying a message
my @delivered = ( libris_data( 'delivered', 9107 ), libris_data( 'delivered', 9301, 'Levererad', { message => 'Test Testsson ringde' } ) );
{
    my ($result) = poll_with( delivered => \@delivered, notfullfilled => [ libris_data( 'notfullfilled', 9106 ) ] );
    is_deeply( $result->{failed}, [], 'the requests are created from the fixtures' );
}
like( raw_row(9301), qr/Test Testsson ringde/, 'precondition: the message is stored' );
like( raw_row(9107), qr/Testsson|TESTCARD1/,   'precondition: the end user is stored' );

subtest 'Close a shipped request' => sub {
    plan tests => 11;
    my $request = request_of(9107);
    is( $request->status, 'shipped', 'shipped' );
    my ( $mock, $calls ) = mock_client();
    ok( Koha::ILL::Supply->perform_action( $request, 'Close', {} ), 'Close' );
    is( scalar @$calls, 0, 'no client call' );
    $request->discard_changes;
    is( $request->status,        'completed', 'completed' );
    is( $request->driver_status, 'AVSL',      'AVSL' );
    my $row = $store->find( { sigil => 'Tst', lf_number => '9107' } );
    is( $row->{end_user}, undef, 'end_user is gone' );
    ok( $row->{anonymised_on}, 'anonymised_on is set' );
    unlike( raw_row(9107), qr/Testsson|TESTCARD1|example\.org/, 'the raw row holds no end-user values' );
    is( $row->{payload}{title}, 'Testtitel 9101' =~ s/9101/9107/r, 'the payload keeps the title' ) or diag explain $row->{payload};
    is( $request->attributes->count, 0, 'the driver writes no request attributes' );
    is_deeply( $driver->available_actions($request), [], 'nothing is offered any more' );
};

subtest 'Close removes the message of the end user' => sub {
    plan tests => 4;
    my $request = request_of(9301);
    ok( Koha::ILL::Supply->perform_action( $request, 'Close', {} ), 'Close' );
    unlike( raw_row(9301), qr/Testsson|ringde/, 'the raw row holds no message' );
    my $row = $store->find( { sigil => 'Tst', lf_number => '9301' } );
    ok( !$row->{payload}{message}, 'no message in the payload' );
    is( $row->{payload}{author}, 'Författare, A', 'the author is kept' );
};

subtest 'Close an unfilled request' => sub {
    plan tests => 4;
    my $request = request_of(9106);
    is( $request->status, 'unfilled', 'unfilled' );
    ok( Koha::ILL::Supply->perform_action( $request, 'Close', {} ), 'Close' );
    $request->discard_changes;
    is( $request->status,        'unfilled', 'the status stays' );
    is( $request->driver_status, 'AVSL',     'AVSL' );
};

subtest 'polling again leaves closed requests alone' => sub {
    plan tests => 8;
    my %core_updated = map { $_ => request_of($_)->updated_on } 9107, 9106, 9301;
    my %updated  = map { $_ => $dbh->selectrow_array( "SELECT updated_on FROM `$table` WHERE lf_number = ?", undef, $_ ) } 9107, 9106, 9301;
    my ( $result, $calls ) = poll_with( delivered => \@delivered, notfullfilled => [ libris_data( 'notfullfilled', 9106 ) ] );
    is_deeply( $result->{failed}, [], 'no failures' );
    is( $result->{processed}, 0, 'no events' );
    is( request_of($_)->driver_status, 'AVSL', "$_: stays AVSL" ) for 9107, 9106;
    is( $dbh->selectrow_array( "SELECT updated_on FROM `$table` WHERE lf_number = ?", undef, '9107' ), $updated{9107}, 'the row is not touched' );
    is_deeply( { map { $_ => request_of($_)->updated_on } 9107, 9106, 9301 }, \%core_updated, 'the core requests are not touched' );
    ok( scalar @logged, 'the log capture works' );
    unlike( join( "\n", map { raw_row($_) } 9107, 9106, 9301 ), qr/Testsson|TESTCARD1|example\.org|ringde/, 'the rows are still clean' );
};

# a migrated request: the store row points at a kept legacy ILL request
sub migrated {
    my ( $lf, $extra_item ) = @_;
    my ( $result ) = poll_with( delivered => [ libris_data( 'delivered', $lf ) ] );
    my $request = request_of($lf);
    my $patron  = $builder->build_object( { class => 'Koha::Patrons' } );
    my $biblio  = $builder->build_sample_biblio;
    my $item    = $builder->build_sample_item( { biblionumber => $biblio->biblionumber, itype => $config->{ill_itemtype}, library => $config->{ill_branch} } );
    my $other   = $extra_item ? $builder->build_sample_item( { biblionumber => $biblio->biblionumber, library => $config->{ill_branch} } ) : undef;
    my $legacy  = $builder->build_object(
        { class => 'Koha::ILL::Requests', value => { backend => 'Libris', status => 'IN_RET', borrowernumber => $patron->borrowernumber, biblio_id => $biblio->biblionumber } } );
    Koha::ILL::Request::Attribute->new( { illrequest_id => $legacy->id, type => $_->[0], value => $_->[1] } )->store
        for [ end_user_last_name => 'Testsson' ], [ user_id => 'TESTCARD1' ], [ title => 'Kvar' ],
        [ message => 'Test Testsson ringde' ], [ end_user_new_field => 'TESTCARD1' ];
    $store->upsert( { sigil => 'Tst', lf_number => "$lf", data => libris_data( 'delivered', $lf ), legacy_illrequest_id => $legacy->id } );
    $request->update( { biblio_id => $biblio->biblionumber } );
    return ( $request, $legacy, $biblio, $item, $other );
}
sub raw_row_of { my ($id) = @_; return join "\n", map { $_ // '' } $dbh->selectrow_array( "SELECT payload, end_user FROM `$table` WHERE id = ?", undef, $id ) }
sub attr { my ( $legacy, $type ) = @_; my $a = $legacy->extended_attributes->find( { type => $type } ); return $a ? $a->value : undef }

subtest 'Close a migrated request' => sub {
    plan tests => 13;
    my ( $request, $legacy, $biblio, $item ) = migrated(9401);
    my ( $mock, $calls ) = mock_client();
    ok( Koha::ILL::Supply->perform_action( $request, 'Close', {} ), 'Close' );
    is( Koha::Items->find( $item->itemnumber ),         undef, 'the stub item is gone' );
    is( Koha::Biblios->find( $biblio->biblionumber ),   undef, 'the stub record is gone' );
    $legacy = Koha::ILL::Requests->find( $legacy->id );
    is( $legacy->borrowernumber, $anon->borrowernumber, 'the legacy request belongs to the anonymous patron' );
    is( attr( $legacy, 'end_user_last_name' ), '',      'end user name blanked' );
    is( attr( $legacy, 'user_id' ),            '',      'user id blanked' );
    is( attr( $legacy, 'title' ),              'Kvar',  'the title is untouched' );
    is( attr( $legacy, 'message' ),             '',     'the free-text message is blanked' );
    is( attr( $legacy, 'end_user_new_field' ),  '',     'any end_user_* attribute is blanked' );
    $request->discard_changes;
    is( $request->status,              'completed', 'completed' );
    is( $request->attributes->count,   0,           'the driver writes no request attributes' );
    is( scalar @$calls,                0,           'no client call' );
    unlike( raw_row(9401), qr/Testsson|TESTCARD1/, 'the raw row holds no end-user values' );
};

subtest 'a migrated request whose record holds a real item keeps it' => sub {
    plan tests => 4;
    my ( $request, $legacy, $biblio, $item, $other ) = migrated( 9402, 1 );
    ok( Koha::ILL::Supply->perform_action( $request, 'Close', {} ), 'Close' );
    is( Koha::Items->find( $item->itemnumber ), undef, 'the stub item is gone' );
    ok( Koha::Items->find( $other->itemnumber ), 'the other item survives' );
    ok( Koha::Biblios->find( $biblio->biblionumber ), 'the record survives' );
};

subtest 'a request linked to a catalogue record deletes nothing' => sub {
    plan tests => 4;
    my ($result) = poll_with( delivered => [ libris_data( 'delivered', 9403 ) ] );
    my $request = request_of(9403);
    my $biblio  = $builder->build_sample_biblio;
    my $item    = $builder->build_sample_item( { biblionumber => $biblio->biblionumber, itype => $config->{ill_itemtype}, library => $config->{ill_branch} } );
    $request->update( { biblio_id => $biblio->biblionumber } );
    ok( Koha::ILL::Supply->perform_action( $request, 'Close', {} ), 'Close' );
    ok( Koha::Items->find( $item->itemnumber ),       'the item survives' );
    ok( Koha::Biblios->find( $biblio->biblionumber ), 'the record survives' );
    $request->discard_changes;
    is( $request->status, 'completed', 'completed' );
};

subtest 'two sigils listing the same request' => sub {
    plan tests => 8;
    my ($result) = poll_with( delivered => [ libris_data( 'delivered', 9501, 'Levererad', { message => 'Test Testsson ringde' } ) ] );
    my $request = request_of(9501);
    my $second  = $store->upsert( { sigil => 'Ts2', lf_number => '9501', data => libris_data( 'delivered', 9501, 'Levererad', { message => 'Test Testsson ringde' } ) } );
    $store->link( $second->{id}, $request->id );
    is( $dbh->selectrow_array( "SELECT COUNT(*) FROM `$table` WHERE lf_number = '9501'" ), 2, 'two rows, one of them still unlinked' );
    ok( Koha::ILL::Supply->perform_action( $request, 'Close', {} ), 'Close' );
    my $text = join "\n", map { raw_row_of($_) } $dbh->selectcol_arrayref( "SELECT id FROM `$table` WHERE lf_number = '9501'" )->@*;
    unlike( $text, qr/Testsson|TESTCARD1|example\.org|ringde/, 'both rows are clean' );
    is( $dbh->selectrow_array( "SELECT COUNT(*) FROM `$table` WHERE lf_number = '9501' AND anonymised_on IS NOT NULL" ), 2, 'both are marked anonymised' );

    $request->discard_changes;
    my $updated = $request->updated_on;
    my ( $result2, $calls ) = poll_with( delivered => [ libris_data( 'delivered', 9501, 'Levererad', { message => 'Test Testsson ringde' } ) ] );
    is( $result2->{processed}, 0, 'the re-poll emits nothing' );
    $request->discard_changes;
    is( $request->driver_status, 'AVSL', 'the request stays AVSL' );
    is( $request->updated_on, $updated, 'the request is not touched' );
    $text = join "\n", map { raw_row_of($_) } $dbh->selectcol_arrayref( "SELECT id FROM `$table` WHERE lf_number = '9501'" )->@*;
    unlike( $text, qr/Testsson|TESTCARD1|example\.org|ringde/, 'the rows are still clean' );
};

# Polls where each sigil lists what $by_sigil{$sigil} gives (mode 'delivered')
sub poll_by_sigil {
    my (%by_sigil) = @_;
    my ( $mock, $calls ) = mock_client(
        {
            get => sub {
                my ( $self, @a ) = @_;
                return fixture('library_Zzz') if $a[1] =~ m{^libraries/};
                my $list = $a[1] =~ m{/delivered$} ? $by_sigil{ $a[0] } : undef;
                return { count => scalar @{ $list || [] }, ill_requests => $list || [] };
            }
        }
    );
    return Koha::ILL::Supply->poll_all( { driver => 'Libris' } );
}
sub rows_of { my ($lf) = @_; return $dbh->selectcol_arrayref( "SELECT id FROM `$table` WHERE lf_number = ?", undef, "$lf" ) }
sub rows_text { my ($lf) = @_; return join "\n", map { raw_row_of($_) } @{ rows_of($lf) } }

subtest 'a request closed under one sigil is not reopened by another sigil' => sub {
    plan tests => 6;
    libris_config( { libraries => { Tst => { libris_key => 'testkey' }, Ts2 => { libris_key => 'otherkey' } } } );
    my $mk = sub { libris_data( 'delivered', 9901, 'Levererad', { message => 'Test Testsson ringde' } ) };
    poll_by_sigil( Tst => [ $mk->() ] );
    my $request = request_of(9901);
    is( scalar @{ rows_of(9901) }, 1, 'only Tst has a row' );
    ok( Koha::ILL::Supply->perform_action( $request, 'Close', {} ), 'Close' );
    my $result = poll_by_sigil( Tst => [], Ts2 => [ $mk->() ] );
    is( scalar @{ rows_of(9901) }, 1, 'Ts2 got no row' );
    is( $result->{processed}, 0, 'no event' );
    is( request_of(9901)->driver_status, 'AVSL', 'still AVSL' );
    unlike( rows_text(9901), qr/Testsson|TESTCARD1|example\.org|ringde/, 'no personal data in any row' );
    libris_config();
};

subtest 'a request that is AVSL gets no personal data back' => sub {
    plan tests => 7;
    my $mk = sub { libris_data( 'delivered', 9902, 'Levererad', { message => 'Test Testsson ringde' } ) };
    poll_with( delivered => [ $mk->() ] );
    my $request = request_of(9902);
    ok( Koha::ILL::Supply->perform_action( $request, 'Close', {} ), 'Close' );

    $dbh->do( "DELETE FROM `$table` WHERE lf_number = '9902'" );
    my ($result) = poll_with( delivered => [ $mk->() ] );
    is( $result->{processed}, 0, 'no rows at all: no event' );
    is( scalar @{ rows_of(9902) }, 0, 'and no row is created' );

    # a row that came back (a racing poll, a reinstalled table)
    $store->upsert( { sigil => 'Tst', lf_number => '9902', data => $mk->() } );
    like( rows_text(9902), qr/Testsson/, 'precondition: personal data is stored' );
    ($result) = poll_with( delivered => [ $mk->() ] );
    is( $result->{processed}, 0, 'a leftover row: no event' );
    unlike( rows_text(9902), qr/Testsson|TESTCARD1|example\.org|ringde/, 'the leftover row is anonymised' );
    is( request_of(9902)->driver_status, 'AVSL', 'still AVSL' );
};

subtest 'Close from accepted and conditional ends cancelled' => sub {
    plan tests => 8;
    my ($result) = poll_with( delivered => [ libris_data( 'delivered', 9601, 'Reserverad' ) ], may_reserve => [ libris_data( 'may_reserve', 9602 ) ] );
    for my $lf ( 9601, 9602 ) {
        my $request = request_of($lf);
        ok( Koha::ILL::Supply->perform_action( $request, 'Close', {} ), "$lf: Close" );
        $request->discard_changes;
        is( $request->status,        'cancelled', "$lf: cancelled" );
        is( $request->driver_status, 'AVSL',      "$lf: AVSL" );
        is_deeply( $driver->available_actions($request), [], "$lf: nothing is offered" );
    }
};

subtest 'Close from every Libris status' => sub {
    my %by_code = (
        UTEL   => [ 'Uteliggande',    'requested',   'cancelled' ],
        REM    => [ 'Remitterad',     'requested',   'cancelled' ],
        LAST   => [ 'Läst',           'requested',   'cancelled' ],
        RES    => [ 'Reservation',    'requested',   'cancelled' ],
        AVBEST => [ 'Avbeställd',     'requested',   'cancelled' ],
        EJAVB  => [ 'Ej avbeställd!', 'requested',   'cancelled' ],
        KANRES => [ 'Kan reserveras', 'conditional', 'cancelled' ],
        RESAD  => [ 'Reserverad',     'accepted',    'cancelled' ],
        LEV    => [ 'Levererad',      'shipped',     'completed' ],
        NEG    => [ 'Negativt svar',  'unfilled',    'unfilled' ],
        MAK    => [ 'Makulerad',      'cancelled',   'cancelled' ],
    );
    plan tests => 2 + 7 * keys %by_code;
    is_deeply( [ sort keys %by_code, 'AVSL' ], [ sort keys %{ $driver->status_map } ], 'every status of the driver is covered' );
    my $lf = 9610;
    my %lf_of = map { $_ => $lf++ } sort keys %by_code;
    my ($result) = poll_with( delivered => [ map { libris_data( 'delivered', $lf_of{$_}, $by_code{$_}[0], { message => 'Test Testsson ringde' } ) } sort keys %by_code ] );
    is_deeply( $result->{failed}, [], 'the requests are created' );
    foreach my $code ( sort keys %by_code ) {
        my ( $text, $before, $after ) = @{ $by_code{$code} };
        my $request = request_of( $lf_of{$code} );
        is( join( '/', $request->driver_status, $request->status ), "$code/$before", "$code: starts $before" );
        ok( ( grep { $_->{id} eq 'Close' } @{ $driver->available_actions($request) } ), "$code: Close is offered" );
        ok( Koha::ILL::Supply->perform_action( $request, 'Close', {} ), "$code: Close" );
        $request->discard_changes;
        is( $request->status,         $after, "$code: ends $after" );
        is( $request->driver_status,  'AVSL', "$code: AVSL" );
        is( $request->pending_action, undef,  "$code: no pending action" );
        unlike( raw_row( $lf_of{$code} ), qr/Testsson|TESTCARD1|example\.org|ringde/, "$code: the end user is gone" );
    }
};

subtest 'Close reaches the legacy copy whichever row carries it' => sub {
    plan tests => 6;
    my ($result) = poll_with( delivered => [ libris_data( 'delivered', 9511 ) ] );
    my $request = request_of(9511);
    my $first   = $store->find( { sigil => 'Tst', lf_number => '9511' } );
    $store->link( $first->{id}, $request->id );
    my @legacy  = map {
        my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
        my $row    = $builder->build_object( { class => 'Koha::ILL::Requests', value => { backend => 'Libris', status => 'OUT_MIGRATED', orderid => '9511', borrowernumber => $patron->borrowernumber } } );
        Koha::ILL::Request::Attribute->new( { illrequest_id => $row->id, type => $_->[0], value => $_->[1] } )->store
            for [ end_user_last_name => 'Testsson' ], [ user_id => 'TESTCARD1' ], [ title => 'Kvar' ];
        $row;
    } 1 .. 2;
    # the oldest row (the one Close reads) carries no legacy id; two later rows, one of them unlinked, do
    my $second = $store->upsert( { sigil => 'Ts2', lf_number => '9511', data => libris_data( 'delivered', 9511 ), legacy_illrequest_id => $legacy[0]->id } );
    $store->link( $second->{id}, $request->id );
    $store->upsert( { sigil => 'Ts3', lf_number => '9511', data => libris_data( 'delivered', 9511 ), legacy_illrequest_id => $legacy[1]->id } );
    is( $store->find_for_request($request)->{id}, $first->{id}, 'precondition: Close reads the oldest row' );
    is( $first->{legacy_illrequest_id}, undef, '... which has no legacy id' );
    ok( Koha::ILL::Supply->perform_action( $request, 'Close', {} ), 'Close' );
    for my $n ( 0, 1 ) {
        my $copy = Koha::ILL::Requests->find( $legacy[$n]->id );
        is_deeply(
            [ $copy->borrowernumber, attr( $copy, 'end_user_last_name' ), attr( $copy, 'user_id' ), attr( $copy, 'title' ) ],
            [ $anon->borrowernumber, '', '', 'Kvar' ],
            'legacy copy ' . ( $n + 1 ) . ' is anonymised'
        );
    }
    unlike( rows_text(9511), qr/Testsson|TESTCARD1|example\.org/, 'every row is clean' );
};

subtest 'every personal key Libris sends is removed from both copies' => sub {
    plan tests => 8;
    no warnings 'once';
    my @personal = @Koha::Plugin::Com::OpenFifth::Libris::Supply::Store::PERSONAL_KEYS;

    # every fixture: what looks personal is a personal key
    my @unknown;
    foreach my $name (qw( delivered incoming may_reserve notfullfilled recent update_read update_response_neg )) {
        foreach my $r ( @{ fixture($name)->{ill_requests} || [] } ) {
            push @unknown, grep { my $k = $_; /user/i && !grep { $_ eq $k } @personal } keys %$r;
        }
    }
    is_deeply( \@unknown, [], 'every user key of the fixtures is in @PERSONAL_KEYS' );

    # a request carrying every personal key, and a legacy copy holding the same as 1.x stored it:
    # one attribute for a value, <key>_<field> for a hash
    my $data = libris_data( 'delivered', 9521, 'Levererad', { message => 'Test Testsson ringde' } );
    $data->{$_} //= 'TESTCARD1' for @personal;
    is( ref $data->{end_user}, 'HASH', 'precondition: the fixture has an end user' );
    my ($result) = poll_with( delivered => [$data] );
    my $request = request_of(9521);
    my $patron  = $builder->build_object( { class => 'Koha::Patrons' } );
    my $legacy  = $builder->build_object( { class => 'Koha::ILL::Requests', value => { backend => 'Libris', status => 'OUT_MIGRATED', orderid => '9521', borrowernumber => $patron->borrowernumber } } );
    my %flat;
    foreach my $key ( @personal, 'message' ) {
        if ( ref $data->{$key} eq 'HASH' ) { $flat{"${key}_$_"} = $data->{$key}{$_} for keys %{ $data->{$key} } }
        else                               { $flat{$key} = $data->{$key} }
    }
    $flat{title} = 'Kvar';
    Koha::ILL::Request::Attribute->new( { illrequest_id => $legacy->id, type => $_, value => $flat{$_} } )->store for sort keys %flat;
    is( $store->link_legacy( $request, $legacy->id ), 1, 'the legacy copy is linked' );
    like( raw_row(9521), qr/TESTCARD1/, 'precondition: the personal keys are stored' );

    ok( Koha::ILL::Supply->perform_action( $request, 'Close', {} ), 'Close' );
    my $row = $store->find( { sigil => 'Tst', lf_number => '9521' } );
    is_deeply( [ $row->{end_user}, grep { exists $row->{payload}{$_} } @personal, 'message' ], [undef], 'no personal key is left in the plugin copy' );
    my %left = map { $_->type => $_->value } Koha::ILL::Requests->find( $legacy->id )->extended_attributes->as_list;
    is_deeply( [ sort grep { $_ ne 'title' && length $left{$_} } keys %left ], [], 'every one of them is blanked in the legacy copy' );
    is( $left{title}, 'Kvar', '... and nothing else' );
};

subtest 'a status the core does not apply makes Close fail and roll back' => sub {
    plan tests => 4;
    my ($result) = poll_with( delivered => [ libris_data( 'delivered', 9701, 'Levererad', { message => 'Test Testsson ringde' } ) ] );
    my $request = request_of(9701);
    my $before  = raw_row(9701);
    my $core    = Test::MockModule->new('Koha::ILL::Supply');
    $core->mock( process_event => sub { return $request } );
    @logged = ();
    ok( !Koha::ILL::Supply->perform_action( $request, 'Close', {} ), 'the action fails' );
    $core->unmock('process_event');
    is( raw_row(9701), $before, 'anonymisation was rolled back' );
    $request->discard_changes;
    is( $request->status, 'shipped', 'the request is unchanged' );
    like( join( "\n", map { join ' ', grep { defined && !ref } @$_ } @logged ), qr{Tst/9701}, 'the log names sigil and lf_number' );
};

subtest 'a record without a stub item is not deleted' => sub {
    plan tests => 3;
    my ( $request, $legacy, $biblio ) = migrated(9801);
    $biblio->items->delete;
    ok( Koha::ILL::Supply->perform_action( $request, 'Close', {} ), 'Close' );
    ok( Koha::Biblios->find( $biblio->biblionumber ), 'the empty record survives' );
    is( Koha::ILL::Requests->find( $legacy->id )->borrowernumber, $anon->borrowernumber, 'the legacy request is anonymised' );
};

subtest 'no AnonymousPatron: Close fails and changes nothing' => sub {
    plan tests => 5;
    my ($result) = poll_with( delivered => [ libris_data( 'delivered', 9404, 'Levererad', { message => 'Test Testsson ringde' } ) ] );
    my $request = request_of(9404);
    my $saved   = C4::Context->preference('AnonymousPatron');
    t::lib::Mocks::mock_preference( 'AnonymousPatron', '' );
    my $row_before = raw_row(9404);
    dies_ok { $driver->send_update( $request, { action => 'Close', payload => {} } ) } 'send_update dies';
    like( $@, qr/The AnonymousPatron system preference must be set to close a request/, 'with the reason' );
    ok( !Koha::ILL::Supply->perform_action( $request, 'Close', {} ), 'perform_action fails' );
    is( raw_row(9404), $row_before, 'the store row is unchanged' );
    $request->discard_changes;
    is( $request->status, 'shipped', 'the request is unchanged' );
    t::lib::Mocks::mock_preference( 'AnonymousPatron', $saved );
};

is( scalar @perl_warnings, 0, 'no perl warnings' ) or diag explain \@perl_warnings;
my $logs = join "\n", map { join ' ', grep { defined && !ref } @$_ } @logged;
unlike( $logs . join( '', @perl_warnings ), qr/Testsson|TESTCARD1|testkey|ringde/, 'no end user data or key logged' );

$schema->storage->txn_rollback;
unregister_supply_driver();
done_testing();

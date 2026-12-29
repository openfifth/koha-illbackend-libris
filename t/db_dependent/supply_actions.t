#!/usr/bin/perl

=pod

=head1 supply_actions

The staff actions the Libris supply driver offers (Read, Respond, Close) and Read itself,
exercised through Koha::ILL::Supply->perform_action.

=cut

use Modern::Perl;
use utf8;
use Test::More;
use Test::Exception;
use Test::MockModule;

use Koha::Database;
use Koha::ILL::Supply;
use Koha::ILL::Supply::Requests;
use lib 't/lib';
use LibrisTestHelper qw(
    fixture supply_framework_or_skip ensure_supply_tables supply_driver
    unregister_supply_driver libris_config mock_client plugin
);

supply_framework_or_skip();

# CREATE TABLE commits implicitly, so it happens before the transaction starts
ensure_supply_tables();

my $schema = Koha::Database->new->schema;
$schema->storage->txn_begin;

sub request_of { my ($lf) = @_; return Koha::ILL::Supply::Requests->search( { driver => 'Libris', external_id => "$lf" } )->next }
sub ids_for    { my ( $driver, $request ) = @_; return [ map { $_->{id} } @{ $driver->available_actions($request) } ] }

my @logged;
my $logger_mock = Test::MockModule->new('Koha::Logger');
{
    package TestLog;
    sub new { return bless {}, shift }
    sub AUTOLOAD { our $AUTOLOAD; my ( $self, @args ) = @_; ( my $level = $AUTOLOAD ) =~ s/.*:://; return if $level eq 'DESTROY'; push @logged, [ $level, @args ]; return 1 }
}
$logger_mock->mock( get => sub { return TestLog->new } );

libris_config();
my $driver = supply_driver();
{
    my ( $mock, $calls ) = mock_client( { modes => [qw( recent incoming may_reserve notfullfilled delivered )] } );
    my $result = Koha::ILL::Supply->poll_all( { driver => 'Libris' } );
    is_deeply( $result->{failed}, [], 'the requests are created from the fixtures' );
}

subtest 'actions offered by state' => sub {
    plan tests => 15;
    my %want = (
        9101 => [ 'Read', 'Respond', 'Close' ],    # UTEL
        9103 => [ 'Respond', 'Close' ],            # LAST
        9105 => [ 'Respond', 'Close' ],            # KANRES
        9106 => ['Close'],                         # NEG
        9107 => ['Close'],                         # LEV
        9104 => ['Close'],                         # AVBEST
    );
    is_deeply( ids_for( $driver, request_of($_) ), $want{$_}, "$_: " . join( ',', @{ $want{$_} } ) || 'none' ) for sort keys %want;

    my $respond = ( grep { $_->{id} eq 'Respond' } @{ $driver->available_actions( request_of(9101) ) } )[0];
    is( scalar @{ $respond->{fields}[0]{options} }, 9, 'Respond has 9 options' );
    is_deeply( $respond->{fields}[0]{options}[8], { value => 9, label => 'Levererad' }, 'value 9 is Levererad' );
    is_deeply( [ map { $_->{name} } @{ $respond->{fields} } ], [qw( response_id added_response may_reserve )], 'fields' );

    my @all = map { @{ $driver->available_actions( request_of($_) ) } } sort keys %want;
    is( scalar( grep { exists $_->{status} } @all ), 0, 'no action declares a status' );
    my ($close) = grep { $_->{id} eq 'Close' } @all;
    is( $close->{style}, 'danger', 'Close is a danger action' );
    is_deeply( [ grep { !defined $_->{description} || $_->{description} !~ /\S/ } @all ], [], 'every action explains itself in its confirmation dialog' );

    my $finished = request_of(9106);
    $finished->transition( $finished->status, { driver_status => 'AVSL' } );
    is_deeply( ids_for( $driver, $finished ), [], 'AVSL: nothing' );
    $finished->transition( $finished->status, { driver_status => 'XXXX' } );
    is_deeply( ids_for( $driver, $finished ), [], 'unknown status: nothing' );

    # Close is offered for every status the driver knows, whatever the status of the request
    my %offered = ( UTEL => 'Read Respond Close', REM => 'Read Respond Close', LAST => 'Respond Close', RES => 'Respond Close', KANRES => 'Respond Close' );
    my $any = request_of(9101);
    my @wrong;
    foreach my $code ( sort keys %{ $driver->status_map } ) {
        $any->transition( $any->status, { driver_status => $code } );
        my $want = $code eq 'AVSL' ? '' : $offered{$code} // 'Close';
        push @wrong, $code unless join( ' ', @{ ids_for( $driver, $any ) } ) eq $want;
    }
    is_deeply( \@wrong, [], 'every known status but AVSL offers Close, next to Read and Respond where they apply' );
    $any->transition( $any->status, { driver_status => 'UTEL' } );
};

subtest 'Read' => sub {
    plan tests => 9;
    my $request = request_of(9101);
    my ( $mock, $calls ) = mock_client( { update => sub { return fixture('update_read')->{ill_requests}[0] } } );
    ok( Koha::ILL::Supply->perform_action( $request, 'Read', {} ), 'perform_action Read' );
    my @updates = grep { $_->[0] eq 'update' } @$calls;
    is( scalar @updates, 1, 'one update call' );
    is_deeply( $updates[0], [ 'update', 'Tst', '9101', 'read', {} ], 'with sigil, order, action and no parameters' );
    $request->discard_changes;
    is( $request->status,        'requested', 'status requested' );
    is( $request->driver_status, 'LAST',      'driver_status LAST' );
    is( $driver->store->find( { sigil => 'Tst', lf_number => '9101' } )->{last_modified}, '2026-12-01 09:00:00', 'last_modified stored' );

    @$calls = ();
    ok( !Koha::ILL::Supply->perform_action( $request, 'Read', {} ), 'Read on a LAST request is not offered' );
    is( scalar( grep { $_->[0] eq 'update' } @$calls ), 0, 'no update call' );

    my $text = join "\n", map { join ' ', grep { defined && !ref } @$_ } @logged;
    unlike( $text, qr/testkey|Testsson|TESTCARD1/, 'no key or end user data logged' );
};

subtest 'Read with an answer without status, and failures' => sub {
    plan tests => 6;
    my $request = request_of(9102);    # REM
    my ( $mock, $calls ) = mock_client( { update => sub { return {} } } );
    ok( Koha::ILL::Supply->perform_action( $request, 'Read', {} ), 'Read succeeds' );
    $request->discard_changes;
    is( $request->driver_status, 'LAST', 'no status in the answer: LAST' );

    my $failing = request_of(9101);
    $failing->transition( $failing->status, { driver_status => 'UTEL' } );
    my ( $mock2, $calls2 ) = mock_client( { update => sub { die "Libris POST failed for api-key testkey\n" } } );
    @logged = ();
    ok( !Koha::ILL::Supply->perform_action( $failing, 'Read', {} ), 'a failing Libris call fails the action' );
    $failing->discard_changes;
    is( $failing->driver_status, 'UTEL', 'nothing changed' );
    my $text = join "\n", map { join ' ', grep { defined && !ref } @$_ } @logged;
    unlike( $text, qr/testkey/, 'no key in the log' );

    my $bare = request_of(9101);
    my $table = plugin()->get_qualified_table_name('libris_requests');
    my $saved = $driver->store->find( { sigil => 'Tst', lf_number => '9101' } );
    $schema->storage->dbh->do( "DELETE FROM `$table` WHERE id = ?", undef, $saved->{id} );
    ok( !Koha::ILL::Supply->perform_action( $bare, 'Read', {} ), 'no plugin row: the action fails' );
    $driver->store->upsert( { sigil => 'Tst', lf_number => '9101', data => fixture('incoming')->{ill_requests}[0] } );
};

subtest 'an unlinked store row is linked by Read' => sub {
    plan tests => 3;
    my $request = request_of(9101);
    $request->discard_changes;
    my $table = plugin()->get_qualified_table_name('libris_requests');
    $schema->storage->dbh->do( "UPDATE `$table` SET ill_supply_request_id = NULL WHERE lf_number = '9101'" );
    is( $driver->store->find( { sigil => 'Tst', lf_number => '9101' } )->{ill_supply_request_id}, undef, 'unlinked' );
    my ( $mock, $calls ) = mock_client( { update => sub { return fixture('update_read')->{ill_requests}[0] } } );
    $request->transition( $request->status, { driver_status => 'UTEL' } );
    ok( Koha::ILL::Supply->perform_action( $request, 'Read', {} ), 'Read succeeds' );
    is( $driver->store->find( { sigil => 'Tst', lf_number => '9101' } )->{ill_supply_request_id}, $request->id, 'linked afterwards' );
};

subtest 'two linked rows: the lowest id decides' => sub {
    plan tests => 4;
    my $request = request_of(9102);
    $request->transition( $request->status, { driver_status => 'UTEL' } );
    my $table = plugin()->get_qualified_table_name('libris_requests');
    my $dbh   = $schema->storage->dbh;
    my $first = $driver->store->find( { sigil => 'Tst', lf_number => '9102' } );
    my $data  = fixture('incoming')->{ill_requests}[0];
    $data->{lf_number} = 9102;
    $driver->store->link( $first->{id}, $request->id );
    my $second = $driver->store->upsert( { sigil => 'Ts2', lf_number => '9102', data => $data } );
    $driver->store->link( $second->{id}, $request->id );
    ok( $first->{id} < $second->{id}, 'the Tst row has the lower id' );

    my ( $mock, $calls ) = mock_client( { update => sub { return {} } } );
    ok( Koha::ILL::Supply->perform_action( $request, 'Read', {} ), 'Read' );
    is( ( grep { $_->[0] eq 'update' } @$calls )[0][1], 'Tst', 'the lowest-id row (Tst) is used' );

    # give the Ts2 row the lowest id: it is the one used now
    $dbh->do( "UPDATE `$table` SET id = ? WHERE id = ?", undef, $first->{id} + 100000, $first->{id} );
    $dbh->do( "UPDATE `$table` SET id = ? WHERE id = ?", undef, $first->{id}, $second->{id} );
    $request->transition( $request->status, { driver_status => 'UTEL' } );
    @$calls = ();
    Koha::ILL::Supply->perform_action( $request, 'Read', {} );
    is( ( grep { $_->[0] eq 'update' } @$calls )[0][1], 'Ts2', 'with the ids swapped, Ts2 is used' );
};

subtest 'lifecycle notices and unknown actions' => sub {
    plan tests => 4;
    my $request = request_of(9105);
    my ( $mock, $calls ) = mock_client();
    is( $driver->send_update( $request, { action => 'hold_cancelled', payload => {} } ), 1, 'hold_cancelled acknowledged' );
    is( $driver->send_update( $request, { action => 'checkout',       payload => {} } ), 1, 'checkout acknowledged' );
    is( scalar @$calls, 0, 'no client call' );
    is( $driver->send_update( $request, { action => 'Bogus', payload => {} } ), 0, 'unknown action: 0' );
};

# a new Uteliggande request, created through a poll
sub fresh_request {
    my ($lf) = @_;
    my $data = fixture('incoming')->{ill_requests}[0];
    $data->{lf_number} = $lf;
    $data->{request_id} = "Tst-$lf";
    $data->{status}     = 'Uteliggande';
    my ( $mock, $calls ) = mock_client(
        {
            get => sub {
                my ( $self, @a ) = @_;
                return fixture('library_Zzz') if $a[1] =~ m{^libraries/};
                return $a[1] =~ m{/recent} ? { count => 1, ill_requests => [$data] } : { count => 0, ill_requests => [] };
            }
        }
    );
    Koha::ILL::Supply->poll_all( { driver => 'Libris' } );
    return request_of($lf);
}

sub logtext { return join "\n", map { join ' ', grep { defined && !ref } @$_ } @logged }

subtest 'Respond: failures change nothing and Libris is the judge' => sub {
    plan tests => 22;
    my $request = request_of(9101);
    $request->transition( $request->status, { driver_status => 'UTEL' } );
    my $before = $driver->store->find( { sigil => 'Tst', lf_number => '9101' } )->{last_modified};

    foreach my $die ( "Libris did not accept 'response' for order 9101: timestamp\n", "Libris POST https://libris.example/x failed: 500\n" ) {
        my ( $mock, $calls ) = mock_client( { update => sub { die $die } } );
        @logged = ();
        ok( !Koha::ILL::Supply->perform_action( $request, 'Respond', { response_id => 4 } ), 'a failing Libris call fails the action' );
        $request->discard_changes;
        is( $request->status,        'requested', 'status unchanged' );
        is( $request->driver_status, 'UTEL',      'driver_status unchanged' );
        is( $driver->store->find( { sigil => 'Tst', lf_number => '9101' } )->{last_modified}, $before, 'last_modified unchanged' );
        unlike( logtext(), qr/testkey|Testsson|TESTCARD1/, 'no key or end user data logged' );
    }

    foreach my $bad ( 12, 0, 'x', '' ) {
        my ( $mock, $calls ) = mock_client( { update => sub { return {} } } );
        ok( !Koha::ILL::Supply->perform_action( $request, 'Respond', { response_id => $bad } ), "response_id '$bad' fails" );
        is( scalar( grep { $_->[0] eq 'update' } @$calls ), 0, 'no update call' );
    }

    # Libris still has the request as Uteliggande: nothing to reconcile
    my $still = fixture('update_response_neg');
    $still->{ill_requests}[0]{status} = 'Uteliggande';
    my $get = sub { my ( $self, @a ) = @_; return fixture('library_Zzz') if $a[1] =~ m{^libraries/}; return $a[1] =~ m{/recent} ? $still : { count => 0, ill_requests => [] } };
    {
        my ( $mock, $calls ) = mock_client( { get => $get } );
        my $result = Koha::ILL::Supply->poll_all( { driver => 'Libris' } );
        is( $result->{processed}, 0, 'poll: Libris still Uteliggande, nothing to reconcile' );
    }
    # the POST had in fact landed
    {
        my ( $mock, $calls ) = mock_client( { get => sub { my ( $self, @a ) = @_; return $a[1] =~ m{/recent} ? fixture('update_response_neg') : $get->( $self, @a ) } } );
        my $result = Koha::ILL::Supply->poll_all( { driver => 'Libris' } );
        is( $result->{processed}, 1, 'poll: one event' );
        $request->discard_changes;
        is( $request->status,        'unfilled', 'healed: unfilled' );
        is( $request->driver_status, 'NEG',      'healed: NEG' );
    }
};

subtest 'Respond: success and the status of the answer' => sub {
    plan tests => 22;
    my $neg = request_of(9103);    # LAST
    my ( $mock, $calls ) = mock_client( { update => sub { return fixture('update_response_neg')->{ill_requests}[0] } } );
    ok( Koha::ILL::Supply->perform_action( $neg, 'Respond', { response_id => 4, added_response => 'Finns ej här' } ), 'Respond NEG' );
    my @updates = grep { $_->[0] eq 'update' } @$calls;
    is_deeply( $updates[0], [ 'update', 'Tst', '9103', 'response', { response_id => 4, added_response => 'Finns ej här', may_reserve => 0 } ], 'update arguments' );
    $neg->discard_changes;
    is( $neg->status,        'unfilled', 'unfilled' );
    is( $neg->driver_status, 'NEG',      'NEG' );
    is( $driver->store->find( { sigil => 'Tst', lf_number => '9103' } )->{last_modified}, '2026-12-01 09:05:00', 'last_modified stored' );

    my %case = (
        9201 => [ 'Levererad',      'shipped',     'LEV',    { response_id => 9 } ],
        9202 => [ 'Reserverad',     'accepted',    'RESAD',  { response_id => 7 } ],
        9203 => [ 'Kan reserveras', 'conditional', 'KANRES', { response_id => 7, may_reserve => 1 } ],
    );
    foreach my $lf ( sort keys %case ) {
        my ( $text, $status, $code, $params ) = @{ $case{$lf} };
        my $request = fresh_request($lf);
        my ( $m, $c ) = mock_client( { update => sub { return { status => $text, last_modified => '2026-12-02 10:00:00' } } } );
        @logged = ();
        ok( Koha::ILL::Supply->perform_action( $request, 'Respond', $params ), "$lf: Respond $text" );
        is_deeply(
            ( grep { $_->[0] eq 'update' } @$c )[0],
            [ 'update', 'Tst', $lf, 'response', { response_id => $params->{response_id}, added_response => '', may_reserve => $params->{may_reserve} ? 1 : 0 } ],
            "$lf: update arguments (a missing added_response is sent as '')"
        );
        unlike( logtext(), qr/not applied/, "$lf: no 'not applied' warning" );
        $request->discard_changes;
        is( $request->status,        $status, "$lf: $status" );
        is( $request->driver_status, $code,   "$lf: $code" );
    }
    is( ( grep { $_->[0] eq 'update' } @$calls )[0][4]{may_reserve}, 0, 'may_reserve defaults to 0' );
    unlike( logtext(), qr/testkey|Testsson|TESTCARD1/, 'no key or end user data logged' );
};

subtest 'Respond: MAK clears pending_action, an unknown status is left alone' => sub {
    plan tests => 8;
    my $request = request_of(9104);    # AVBEST with a pending cancel
    is( $request->pending_action, 'cancel', 'pending cancel' );
    my ( $mock, $calls ) = mock_client( { update => sub { return { status => 'Makulerad' } } } );
    @logged = ();
    ok( $driver->send_update( $request, { action => 'Respond', payload => { response_id => 3 } } ), 'send_update Respond' );
    $request->discard_changes;
    is( $request->driver_status, 'MAK', 'MAK' );
    is( $request->pending_action, undef, 'pending_action cleared' );
    unlike( logtext(), qr/not applied/, 'MAK: no not-applied warning' );

    my $other = request_of(9106);
    my $was   = $other->driver_status;
    my ( $mock2, $calls2 ) = mock_client( { update => sub { return { status => 'Nåt nytt' } } } );
    @logged = ();
    my @perl_warnings;
    local $SIG{__WARN__} = sub { push @perl_warnings, @_ };
    ok( $driver->send_update( $other, { action => 'Respond', payload => { response_id => 3 } } ), 'unknown status: still true' );
    $other->discard_changes;
    is( $other->driver_status, $was, 'status left alone' );
    ok( scalar( grep { $_->[0] eq 'warn' && $_->[1] =~ m{Nåt nytt.*Tst/9106} } @logged ) && !@perl_warnings, 'warning with sigil, lf_number and status text, no perl warning' );
};

subtest 'an unknown status is sanitised and capped in the log' => sub {
    plan tests => 3;
    my $request = request_of(9106);
    my ( $mock, $calls ) = mock_client( { update => sub { return { status => "Fel\nrad\x{7}" . ( 'Y' x 200 ) } } } );
    @logged = ();
    ok( $driver->send_update( $request, { action => 'Respond', payload => { response_id => 3 } } ), 'still true' );
    my ($warn) = grep { $_->[0] eq 'warn' } @logged;
    unlike( $warn->[1] // '', qr/[\x00-\x1F\x7F]/, 'no control characters in the log line' );
    unlike( $warn->[1] // '', qr/Y{61}/, 'the status text is capped at 60 characters' );
};

subtest 'a status the core does not apply is warned about, not fatal' => sub {
    plan tests => 4;
    my $request = request_of(9101);
    @logged = ();
    my $result;
    lives_ok { $result = $driver->_apply_native_status( $request, 'X' x 300 ) } 'does not die';
    my ($warn) = grep { $_->[0] eq 'warn' } @logged;
    ok( $warn && $warn->[1] =~ m{Tst/9101}, 'warning names sigil and lf_number' ) or diag explain \@logged;
    like( $warn->[1] // '', qr/not applied/, 'the warning says the status was not applied' );
    unlike( logtext(), qr/testkey|Testsson|TESTCARD1/, 'no key or end user data logged' );
};

$schema->storage->txn_rollback;
unregister_supply_driver();
done_testing();

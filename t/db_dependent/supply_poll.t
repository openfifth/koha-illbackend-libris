#!/usr/bin/perl

=pod

=head1 supply_poll

The driver-wide poll of the Libris supply driver: modes, one request handled once, isolation of
sigils and requests, replay and a lost event, end to end through
Koha::ILL::Supply->poll_all.

=cut

use Modern::Perl;
use utf8;
use Test::More;
use Test::Exception;
use Test::MockModule;

use t::lib::TestBuilder;
use t::lib::Mocks;
use Koha::Database;
use Koha::ILL::Requests;
use Koha::ILL::Request::Attribute;
use Koha::ILL::Supply;
use Koha::ILL::Supply::Partners;
use Koha::ILL::Supply::Requests;
use lib 't/lib';
use LibrisTestHelper qw(
    fixture sample_request supply_framework_or_skip ensure_supply_tables supply_driver
    unregister_supply_driver libris_config mock_client plugin
);

supply_framework_or_skip();

# CREATE TABLE commits implicitly, so it happens before the transaction starts
ensure_supply_tables();

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;

my @ALL = qw( recent incoming may_reserve notfullfilled delivered );

sub request_of { my ($lf) = @_; return Koha::ILL::Supply::Requests->search( { driver => 'Libris', external_id => "$lf" } )->next }
sub libris_requests { return Koha::ILL::Supply::Requests->search( { driver => 'Libris' } ) }

# a logger that remembers what it is told
my @logged;
my $logger_mock = Test::MockModule->new('Koha::Logger');
{
    package TestLog;
    sub new   { return bless {}, shift }
    sub AUTOLOAD { our $AUTOLOAD; my ( $self, @args ) = @_; ( my $level = $AUTOLOAD ) =~ s/.*:://; return if $level eq 'DESTROY'; push @logged, [ $level, @args ]; return 1 }
}
$logger_mock->mock( get => sub { return TestLog->new } );

subtest 'poll_modes' => sub {
    plan tests => 4;
    libris_config();
    is_deeply( supply_driver()->poll_modes, \@ALL, 'default: the five modes' );
    libris_config( { cron_modes => ['outgoing'] } );
    is_deeply( supply_driver()->poll_modes, \@ALL, 'only outgoing: the five modes' );
    libris_config( { cron_modes => [ 'outgoing', 'recent' ] } );
    is_deeply( supply_driver()->poll_modes, ['recent'], 'outgoing is left out' );
    libris_config( { cron_modes => [ 'delivered', 'incoming' ] } );
    is_deeply( supply_driver()->poll_modes, [ 'delivered', 'incoming' ], 'configured order kept' );
    unregister_supply_driver();
};

subtest 'poll once for every sigil and mode, no update' => sub {
    plan tests => 6;
    libris_config();
    my $driver = supply_driver();
    my ( $mock, $calls ) = mock_client( { modes => \@ALL } );
    for my $n ( 1 .. 3 ) {
        Koha::ILL::Supply::Partner->new( { driver => 'Libris', external_id => "Ext$n", borrowernumber => $driver->config->{unknown_patron}, name => "Extra $n" } )->store;
    }
    my $events = $driver->poll( { partner => undef } );
    is( ref $events, 'ARRAY', 'an arrayref' );
    my %seen;
    $seen{ $_->payload->{external_id} }++ for grep { $_->type eq 'received' } @$events;
    is_deeply( [ sort keys %seen ], [ 9101 .. 9107 ], 'events for 9101-9107' );
    is( $seen{9101}, 1, '9101 (in recent and incoming) once' );
    is( ( scalar grep { $_->[0] eq 'update' } @$calls ), 0, 'no update call' );
    is( ( scalar grep { $_->[0] eq 'get' && $_->[2] =~ m{^illrequests/} } @$calls ), 5, 'one get per sigil and mode' );
    is( ( scalar grep { $_->[0] eq 'get' && $_->[2] =~ m{^libraries/} } @$calls ), 1, 'one library lookup, though more partners exist' );
    unregister_supply_driver();
};

subtest 'end to end, replay and a lost event' => sub {
    plan tests => 13;
    libris_config();
    my $driver = supply_driver();
    my ( $mock, $calls ) = mock_client( { modes => \@ALL } );

    my $result = Koha::ILL::Supply->poll_all( { driver => 'Libris' } );
    is_deeply( $result->{failed}, [], 'nothing failed' );
    my %want = (
        9101 => [ 'requested',   'UTEL' ],
        9102 => [ 'requested',   'REM' ],
        9103 => [ 'requested',   'LAST' ],
        9104 => [ 'requested',   'AVBEST' ],
        9105 => [ 'conditional', 'KANRES' ],
        9106 => [ 'unfilled',    'NEG' ],
        9107 => [ 'shipped',     'LEV' ],
    );
    my @got = map { my $r = request_of($_); $r ? [ $r->status, $r->driver_status ] : undef } sort keys %want;
    is_deeply( \@got, [ map { $want{$_} } sort keys %want ], 'statuses' );
    is( request_of(9104)->pending_action, 'cancel', '9104 has a pending cancel' );
    is( request_of(9101)->pending_action, undef,    '9101 has none' );

    my %stamp = map { $_->external_id => $_->updated_on } libris_requests()->as_list;
    my $count = libris_requests()->count;
    is( $count, 7, 'seven requests' );

    $result = Koha::ILL::Supply->poll_all( { driver => 'Libris' } );
    is_deeply( $result->{failed}, [], 'replay: nothing failed' );
    is( $result->{processed}, 0, 'replay: nothing processed' );
    is_deeply( { map { $_->external_id => $_->updated_on } libris_requests()->as_list }, \%stamp, 'replay: updated_on untouched' );
    is( libris_requests()->count, $count, 'replay: no new request' );

    request_of(9102)->delete;
    is( request_of(9102), undef, 'a lost event: the request is gone, the plugin copy stays' );
    $result = Koha::ILL::Supply->poll_all( { driver => 'Libris' } );
    is_deeply( $result->{failed}, [], 'lost event: nothing failed' );
    is( $result->{processed}, 1, 'lost event: one event processed' );
    my $again = request_of(9102);
    is( $again && $again->driver_status, 'REM', 'the request is back' );
    unregister_supply_driver();
};

subtest 'one sigil, one request failing does not stop the rest' => sub {
    plan tests => 8;
    libris_config( { libraries => { Tst => { libris_key => 'testkey' }, Bad => { libris_key => 'badkey' } } } );
    my $driver = supply_driver();
    Koha::ILL::Supply::Requests->search( { driver => 'Libris' } )->delete;
    my ( $mock, $calls ) = mock_client(
        {
            get => sub {
                my ( $self, $sigil, $fragment ) = @_;
                die "Libris GET failed for api-key testkey and badkey (Bad)\n" if $sigil eq 'Bad';
                return fixture('library_Zzz') if $fragment =~ m{^libraries/};
                if ( $fragment =~ m{/incoming$} ) {
                    my $data = fixture('incoming');
                    push @{ $data->{ill_requests} }, sample_request( { lf_number => '9140', status => 'Okänd' } ),
                        sample_request( { lf_number => '9141', request_id => 'Tst-9141' } );
                    return $data;
                }
                return { count => 0, ill_requests => [] };
            },
        }
    );
    @logged = ();
    my $result = Koha::ILL::Supply->poll_all( { driver => 'Libris' } );
    is_deeply( $result->{failed}, [], 'no failure reaches the core' );
    is( request_of(9101) ? 1 : 0, 1, 'Tst requests are processed' );
    is( request_of(9141) ? 1 : 0, 1, 'the neighbour of the bad request is processed' );
    is( request_of(9140), undef, 'the request with an unknown status is skipped' );
    my @errors = grep { $_->[0] eq 'error' } @logged;
    is( scalar @errors, 6, 'one error for each mode of the sigil, one for the request' ) or diag explain \@logged;
    my $text = join "\n", map { join ' ', @$_ } @logged;
    unlike( $text, qr/testkey|badkey/, 'no key in the log' );
    like( $text, qr{Bad/recent failed}, 'the failing sigil and mode are logged' );
    like( $text, qr{Tst/9140 skipped}, 'the failing request is logged by sigil and lf_number' );
    unregister_supply_driver();
};

subtest 'two sigils listing the same request' => sub {
    plan tests => 6;
    libris_config( { libraries => { Tst => { libris_key => 'testkey' }, Ts2 => { libris_key => 'otherkey' } } } );
    my $driver = supply_driver();
    Koha::ILL::Supply::Requests->search( { driver => 'Libris' } )->delete;
    my $table = plugin()->get_qualified_table_name('libris_requests');
    $schema->storage->dbh->do( "DELETE FROM `$table` WHERE lf_number = '9101'" );
    is( $driver->store->find( { sigil => $_, lf_number => '9101' } ), undef, "no $_ row to begin with" ) for qw( Ts2 Tst );
    my ( $mock, $calls ) = mock_client( { modes => ['incoming'] } );
    my $result = Koha::ILL::Supply->poll_all( { driver => 'Libris' } );
    is_deeply( $result->{failed}, [], 'no failure' ) or diag explain $result;
    is( Koha::ILL::Supply::Requests->search( { driver => 'Libris', external_id => '9101' } )->count, 1, 'one core request' );
    my @rows = grep { defined } map { $driver->store->find( { sigil => $_, lf_number => '9101' } ) } qw( Ts2 Tst );
    is( scalar @rows, 2, 'two store rows' );
    is( Koha::ILL::Supply::Partners->search( { driver => 'Libris', external_id => 'Zzz' } )->count, 1, 'one partner' );
    unregister_supply_driver();
};

subtest 'a failing mode does not stop the others' => sub {
    plan tests => 7;
    libris_config();
    my $driver = supply_driver();
    Koha::ILL::Supply::Requests->search( { driver => 'Libris' } )->delete;
    my ( $mock, $calls ) = mock_client(
        {
            get => sub {
                my ( $self, $sigil, $fragment ) = @_;
                die "Libris GET failed for api-key testkey\n" if $fragment =~ m{/may_reserve$};
                return fixture('library_Zzz') if $fragment =~ m{^libraries/};
                if ( $fragment =~ m{/(\w+)$} ) { return $1 eq 'delivered' ? fixture('delivered') : { count => 0, ill_requests => [] } }
            },
        }
    );
    @logged = ();
    my $events = $driver->poll( { partner => undef } );
    is_deeply( [ map { $_->payload->{external_id} } grep { $_->type eq 'received' } @$events ], ['9107'], 'a later mode is still read' );
    my @errors = grep { $_->[0] eq 'error' } @logged;
    is( scalar @errors, 1, 'one error' );
    like( $errors[0][1], qr{Tst/may_reserve}, 'naming sigil and mode' );
    unlike( join( "\n", map { join ' ', @$_ } @logged ), qr/testkey/, 'no key' );

    libris_config( { cron_modes => [ 'bogus', 'incoming' ] } );
    $driver = supply_driver();
    Koha::ILL::Supply::Requests->search( { driver => 'Libris' } )->delete;
    ( $mock, $calls ) = mock_client(
        {
            get => sub {
                my ( $self, $sigil, $fragment ) = @_;
                return fixture('library_Zzz') if $fragment =~ m{^libraries/};
                return fixture('incoming') if $fragment =~ m{/incoming$};
                return undef;
            },
        }
    );
    @logged = ();
    $events = $driver->poll( { partner => undef } );
    is( scalar( grep { $_->type eq 'received' } @$events ), 2, 'other modes processed' );
    @errors = grep { $_->[0] eq 'error' } @logged;
    is( scalar @errors, 1, 'an unknown mode is logged once' );
    like( $errors[0][1], qr{Tst/bogus}, 'by sigil and mode' );
    unregister_supply_driver();
};

subtest 'the newer snapshot of a request wins' => sub {
    plan tests => 3;
    libris_config( { cron_modes => [ 'incoming', 'recent' ] } );
    my $driver = supply_driver();
    Koha::ILL::Supply::Requests->search( { driver => 'Libris' } )->delete;
    my $row    = sample_request( { lf_number => '9150', request_id => 'Tst-9150' } );
    my ( $mock, $calls ) = mock_client(
        {
            get => sub {
                my ( $self, $sigil, $fragment ) = @_;
                return fixture('library_Zzz') if $fragment =~ m{^libraries/};
                my %answer = (
                    incoming => { %$row, status => 'Uteliggande', last_modified => '2026-11-30 10:00:00' },
                    recent   => { %$row, status => 'Läst',        last_modified => '2026-11-30 11:00:00' },
                );
                $fragment =~ m{/(\w+)$};
                return { count => 1, ill_requests => [ $answer{$1} ] };
            },
        }
    );
    my $events = $driver->poll( { partner => undef } );
    is_deeply( [ map { $_->type } @$events ], [ 'received', 'status_changed' ], 'received, then moved on' );
    is( $events->[-1]->payload->{driver_status}, 'LAST', 'the newer snapshot (LAST) is emitted' );
    is( scalar @$events, 2, 'once' );
    unregister_supply_driver();
};

subtest 'a request closed in 1.x is not brought back' => sub {
    plan tests => 18;
    my $config = libris_config();
    my $driver = supply_driver();
    Koha::ILL::Supply::Requests->search( { driver => 'Libris' } )->delete;
    my $table = plugin()->get_qualified_table_name('libris_requests');
    $schema->storage->dbh->do("DELETE FROM `$table`");
    my $rows = sub { return scalar $schema->storage->dbh->selectrow_array( "SELECT COUNT(*) FROM `$table` WHERE lf_number = ?", undef, "$_[0]" ) };

    my $anon = $builder->build_object( { class => 'Koha::Patrons' } );
    t::lib::Mocks::mock_preference( 'AnonymousPatron', $anon->borrowernumber );
    my $legacy = sub {
        my ( $orderid, $status, $patron ) = @_;
        my $row = $builder->build_object(
            {
                class => 'Koha::ILL::Requests',
                value => { backend => 'Libris', status => $status, orderid => $orderid, borrowernumber => ( $patron // $builder->build_object( { class => 'Koha::Patrons' } ) )->borrowernumber }
            }
        );
        Koha::ILL::Request::Attribute->new( { illrequest_id => $row->id, type => $_->[0], value => $_->[1] } )->store
            for [ orderid => $orderid ], [ end_user_last_name => '' ], [ end_user_library_card => '' ], [ end_user_email => '' ], [ user_id => '' ];
        return $row;
    };
    $legacy->( '9160', 'OUT_AVSL' );                # closed and anonymised in 1.x
    $legacy->( '9161', 'OUT_MIGRATED', $anon );     # migrated as closed: the anonymous patron owns it
    $legacy->( '9162', 'OUT_MIGRATED' );            # migrated and open, its supply request was lost
    $legacy->( '9163', 'IN_AVSL' );                 # not a request to us: no say here

    my $listed = sub {
        my ( $lf, $library ) = @_;
        my $data = fixture('delivered')->{ill_requests}[0];
        @$data{qw( lf_number request_id )} = ( $lf, "Tst-$lf" );
        $data->{receiving_library} = { name => 'Testbib', library_code => $library };
        return $data;
    };
    my ( $mock, $calls ) = mock_client(
        {
            get => sub {
                my ( $self, $sigil, $fragment ) = @_;
                return fixture('library_Zzz') if $fragment =~ m{^libraries/};
                return { count => 5, ill_requests => [ $listed->( 9160, 'Qqq' ), $listed->( 9161, 'Qqq' ), $listed->( 9162, 'Zzz' ), $listed->( 9163, 'Zzz' ), $listed->( 9164, 'Zzz' ) ] }
                    if $fragment =~ m{/delivered$};
                return { count => 0, ill_requests => [] };
            },
        }
    );
    like( join( '', map { $_ // '' } %{ $listed->( 9160, 'Qqq' )->{end_user} || {} }, $listed->( 9160, 'Qqq' )->{user_id} // '' ), qr/Testsson|TESTCARD1/, 'precondition: Libris still sends the end user' );

    @logged = ();
    my $events = $driver->poll( { partner => undef } );
    my %emitted;
    $emitted{ $_->payload->{external_id} }++ for @$events;
    for my $lf ( 9160, 9161 ) {
        ok( !$emitted{$lf}, "$lf: no event" );
        is( $rows->($lf), 0, "$lf: no row in the plugin table" );
    }
    ok( $emitted{$_}, "$_: still emitted" ) for 9162, 9163, 9164;
    is( Koha::ILL::Supply::Partners->search( { driver => 'Libris', external_id => 'Qqq' } )->count, 0, 'no partner for the library of the closed requests' );
    is( ( scalar grep { $_->[0] eq 'get' && $_->[2] =~ m{^libraries/Qqq|Qqq} } @$calls ), 0, '... and it is not looked up' );
    my @info = grep { $_->[0] eq 'info' && $_->[1] =~ /closed/ } @logged;
    is( scalar @info, 2, 'each one is logged at info' );
    like( $info[0][1], qr{Tst/9160}, '... by sigil and lf_number' );
    unlike( join( "\n", map { join ' ', grep { defined && !ref } @$_ } @logged ), qr/Testsson|TESTCARD1|example\.org|testkey/, '... without end-user data or key' );

    my $result = Koha::ILL::Supply->poll_all( { driver => 'Libris' } );
    is_deeply( $result->{failed}, [], 'through the core: nothing failed' );
    is( request_of(9160), undef, '9160: no supply request' );
    is( request_of(9161), undef, '9161: no supply request' );
    ok( request_of(9164), 'an order without a closed legacy request becomes a supply request' );
    unlike(
        join( "\n", map { join ' ', map { $_ // '' } @$_ } @{ $schema->storage->dbh->selectall_arrayref("SELECT payload, end_user FROM `$table` WHERE lf_number IN ('9160','9161')") } ),
        qr/Testsson|TESTCARD1|example\.org/, 'nothing personal was written for the closed requests'
    );
    unregister_supply_driver();
};

subtest 'a total outage is a failure, a partial one is not' => sub {
    plan tests => 9;
    libris_config( { libraries => { Tst => { libris_key => 'testkey' }, Ts2 => { libris_key => 'otherkey' } } } );
    my $driver = supply_driver();
    my %down   = ( Tst => 1, Ts2 => 1 );
    my ( $mock, $calls ) = mock_client(
        {
            get => sub {
                my ( $self, $sigil, $fragment ) = @_;
                die "Libris GET failed for api-key testkey otherkey: 500 Can't connect\n" if $down{$sigil};
                return fixture('library_Zzz') if $fragment =~ m{^libraries/};
                return { count => 0, ill_requests => [] };
            },
        }
    );
    @logged = ();
    throws_ok { $driver->poll( { partner => undef } ) } qr/\ALibris: every request list failed\n\z/, 'every mode of every sigil failed: poll dies, naming no sigil and no key';
    is( ( scalar grep { $_->[0] eq 'error' } @logged ), 10, '... after logging each failed read' );
    is( ( scalar grep { $_->[0] eq 'get' } @$calls ), 10, '... and trying them all' );

    @logged = ();
    my $result = Koha::ILL::Supply->poll_all( { driver => 'Libris' } );
    is( scalar @{ $result->{failed} }, 1, 'the core records one failure' );
    unlike( join( "\n", ( map { join ' ', grep { defined && !ref } @$_ } @logged ), map { ref $_ eq 'HASH' ? join( ' ', map { $_ // '' } values %$_ ) : "$_" } @{ $result->{failed} } ), qr/testkey|otherkey/, '... without a key in it or in the log' );

    %down = ( Ts2 => 1 );
    @logged = ();
    my $events;
    lives_ok { $events = $driver->poll( { partner => undef } ) } 'one sigil down: poll lives';
    is( ( scalar grep { $_->[0] eq 'error' } @logged ), 5, '... and logs the failed reads' );
    $result = Koha::ILL::Supply->poll_all( { driver => 'Libris' } );
    is_deeply( $result->{failed}, [], '... and the core records no failure' );

    %down = ();
    lives_ok { $driver->poll( { partner => undef } ) } 'nothing listed anywhere is not an outage';
    unregister_supply_driver();
};

subtest 'no configuration at all' => sub {
    plan tests => 2;
    libris_config( { libraries => {} } );
    my $driver = supply_driver();
    throws_ok { $driver->poll( { partner => undef } ) } qr/configur/i, 'poll dies';
    my $result = Koha::ILL::Supply->poll_all( { driver => 'Libris' } );
    is( scalar @{ $result->{failed} }, 1, 'and the core records one failure' );
    unregister_supply_driver();
};

$schema->storage->txn_rollback;
done_testing;

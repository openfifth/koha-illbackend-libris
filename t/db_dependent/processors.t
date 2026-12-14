#!/usr/bin/perl

=pod

=head1 processors (Import and Refresh)

What the Import and Refresh processors ask Libris for, and what they hand on
for processing.

=cut

use Modern::Perl;
use Test::More;
use Test::MockModule;
use Test::Exception;

use t::lib::TestBuilder;
use Koha::Database;
use Koha::ILL::Request::Attribute;
use lib 't/lib';
use LibrisTestHelper qw( libris_config sample_request reset_plugin_state );

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;
reset_plugin_state();

my $ns = 'Koha::Plugin::Com::OpenFifth::Libris';
use_ok("${ns}::Processor::$_") for qw( Import Refresh );

my $libris = Test::MockModule->new($ns);
my ( @fetched, @requested );
$libris->redefine(
    get_data_by_mode => sub {
        my ( $c, $mode, $query ) = @_;
        push @fetched, [ $c->{libris_sigil}, $c->{libris_key}, $mode, $query // '' ];
        return { count => 1, ill_requests => [ sample_request() ] };
    }
);
$libris->redefine(
    get_request_data => sub {
        my ( $c, $order ) = @_;
        push @requested, [ $c->{libris_sigil}, $order ];
        return { count => 1, ill_requests => [ sample_request( { lf_number => $order } ) ] };
    }
);

my @processed;
my $base = Test::MockModule->new("${ns}::Processor::Base");
$base->redefine(
    process_requests => sub {
        my ( $self, $config, $data, $opts ) = @_;
        push @processed,
            {
            sigil => $config->{libris_sigil}, orders => [ map { $_->{lf_number} } @{ $data->{ill_requests} } ],
            opts  => $opts
            };
    }
);

# --- Import
libris_config( { libraries => { Aaa => { libris_key => 'key-a' }, Bbb => { libris_key => 'key-b' } } } );
my $import = "${ns}::Processor::Import"->new;

$import->run( undef, { start_date => '2026-01-01', end_date => '2026-01-02' } );
is_deeply( [ map { $_->[0] } @fetched ], [ 'Aaa', 'Bbb' ], 'Import runs for every configured sigil' );
is_deeply(
    $fetched[0], [ 'Aaa', 'key-a', 'outgoing', 'start_date=2026-01-01&end_date=2026-01-02' ],
    'The default mode is outgoing, with the date range, and each sigil uses its own key'
);
is( $processed[0]{opts}{mode}, 'outgoing', 'The mode is handed on for processing' );

@fetched = ();
$import->run( undef, { sigil => 'Bbb', mode => 'incoming' } );
is_deeply(
    \@fetched, [ [ 'Bbb', 'key-b', 'incoming', '' ] ],
    'A sigil and a mode can be given; only outgoing takes dates'
);

# One sigil failing (here Libris refuses its key) does not stop the next
@fetched = ();
{
    my $m = Test::MockModule->new($ns);
    $m->redefine(
        get_data_by_mode => sub {
            my ( $c, $mode ) = @_;
            push @fetched, $c->{libris_sigil};
            die "Libris GET failed: 401 Unauthorized\n" if $c->{libris_sigil} eq 'Aaa';
            return { count => 0, ill_requests => [] };
        }
    );
    local $SIG{__WARN__} = sub { };
    throws_ok { "${ns}::Processor::Import"->new->run( undef, {} ) }
    qr/failed for 1 of 2 sigils:\nsigil Aaa: Libris GET failed: 401/, 'Import reports the sigil that failed';
    is_deeply( \@fetched, [ 'Aaa', 'Bbb' ], '... after trying the next sigil as well' );
}
throws_ok { $import->run( undef, { mode => 'bogus' } ) } qr/Unknown mode 'bogus'/, 'An unknown mode is refused';
throws_ok { $import->run( undef, { sigil => 'Nope' } ) } qr/sigil Nope: You need to define 'libris_key'/,
    'A sigil that is not configured is refused';

libris_config( { unknown_patron => undef } );
my $c = libris_config();
delete $c->{unknown_patron};
Koha::Plugin::Com::OpenFifth::Libris->new( { enable_plugins => 1 } )->save_config($c);
throws_ok { $import->run( undef, {} ) } qr/define 'unknown_patron'/,
    'An incomplete configuration is refused with a hint';

# --- Refresh
reset_plugin_state();
my $config  = libris_config( { libraries => { Aaa => { libris_key => 'key-a' }, Bbb => { libris_key => 'key-b' } } } );
my $refresh = "${ns}::Processor::Refresh"->new;

sub tracked {
    my ( $status, $order, $sigil ) = @_;
    my $r = $builder->build_object(
        { class => 'Koha::ILL::Requests', value => { backend => 'Libris', status => $status, orderid => $order } } );
    Koha::ILL::Request::Attribute->new( { illrequest_id => $r->id, type => 'requesting_library', value => $sigil } )
        ->store
        if $sigil;
    return $r;
}
$schema->resultset('Illrequest')->delete;
tracked( 'IN_UTEL',  'R1', 'Aaa' );
tracked( 'OUT_UTEL', 'R2', 'Bbb' ); # can still change, but only IN_LAST, IN_KANRES and IN_UTEL are refreshed by default
tracked( 'IN_LAST',  'R3', 'Bbb' );
tracked( 'IN_KANRES', 'R4', undef );     # no requesting_library: skipped
tracked( 'IN_UTEL',   'R5', 'Nope' );    # unknown sigil: skipped with a warning
tracked( 'IN_AVSL',   'R6', 'Aaa' );     # finished

@processed = @requested = ();
my @warnings;
{
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    throws_ok { $refresh->run( undef, { sleep => 0 } ) }
    qr/1 of 3 requests could not be refreshed:\n.*order R5: .*libris_key/s,
        'Refresh does the others, then reports the request it could not refresh';
}
is_deeply(
    [ sort map { $_->[1] } @requested ], [ 'R1', 'R3' ],
    'Only requests that can still change at Libris are refreshed'
);
my %sigil_of = map { $_->[1] => $_->[0] } @requested;
is_deeply( \%sigil_of, { R1 => 'Aaa', R3 => 'Bbb' }, 'Each request is fetched with the sigil stored on it' );
my %dir = map { $_->{orders}[0] => $_->{opts}{direction} } @processed;
is_deeply( \%dir, { R1 => 'IN', R3 => 'IN' }, 'The direction the request already has is kept' );
like(
    "@warnings", qr/Request \d+ .*R5|order R5: .*libris_key/,
    'A request whose sigil is not configured is reported with its order'
);
like(
    "@warnings", qr/R4\) has no requesting_library attribute/,
    'A request without a sigil is reported, not skipped silently'
);

@processed = @requested = ();
eval { $refresh->run( undef, { all => 1, sleep => 0 } ) };
is( scalar(@requested), 4, 'all => 1 refreshes every request that has a sigil we know (R1, R2, R3, R6)' );
is(
    ( grep { $_->{orders}[0] eq 'R2' && $_->{opts}{direction} eq 'OUT' } @processed ) + 0, 1,
    '... keeping OUT for a request we received'
);

# A request that was migrated to a supply request is not asked for at Libris, with or without --all
tracked( 'OUT_MIGRATED', 'R7', 'Aaa' );
@processed = @requested = ();
eval { $refresh->run( undef, { all => 1, sleep => 0 } ) };
is( scalar(@requested), 4, 'all => 1 does not ask Libris for an OUT_MIGRATED request' );
ok( !( grep { $_->[1] eq 'R7' } @requested ), '... R7 is not among them' );

@requested = ();
eval { $refresh->run( undef, { all => 1, limit => 2, sleep => 0 } ) };
is( scalar(@requested), 2, 'limit stops after that many requests' );

$schema->storage->txn_rollback;
done_testing();

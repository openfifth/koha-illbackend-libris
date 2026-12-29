#!/usr/bin/perl

=pod

=head1 supply_driver

Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver: identity, capabilities,
status map and labels. Needs no database.

=cut

use Modern::Perl;
use utf8;
use Test::More;

use lib ".", "t/lib";
use LibrisTestHelper qw( supply_framework_or_skip );

supply_framework_or_skip();

my $NS    = 'Koha::Plugin::Com::OpenFifth::Libris';
my $class = "${NS}::Supply::Driver";
require_ok($class);
require Koha::ILL::Supply::Status;

# a plugin whose configuration can not be read: building the driver must not touch it
{
    package DyingPlugin;
    our $calls = 0;
    sub new        { bless {}, shift }
    sub get_config { $calls++; die "get_config must not be called\n" }
}

my $driver;
is( eval { $driver = $class->new( { plugin => DyingPlugin->new } ); 1 }, 1, 'construction does not load the config' );

isa_ok( $driver, 'Koha::ILL::Supply::Driver' );
my @lazy = ( $driver->name, $driver->label, $driver->status_map, $driver->status_label('LAST'), $driver->poll_scope, $driver->capabilities );
is( $DyingPlugin::calls, 0, 'name, label, status_map and status_label stay lazy: get_config was never called' );
is( eval { $driver->config; 1 }, undef, 'config reads the plugin configuration' );
is( $DyingPlugin::calls, 1, 'config really calls get_config' );
is( $driver->name,       'Libris',          'name' );
is( $driver->label,      'Libris fjärrlån', 'label' );
is( $driver->poll_scope, 'driver',          'poll_scope' );
is_deeply( $driver->capabilities, { push => 0, pull => 1, sync => 0, creates_holds => 0 }, 'capabilities' );
is_deeply( $driver->partner_fields, [], 'no partner fields' );

my $map = $driver->status_map;
is_deeply( [ sort keys %$map ], [ sort qw(UTEL REM LAST RES KANRES RESAD LEV NEG MAK AVBEST EJAVB AVSL) ], 'status_map keys' );

my %expected = (
    UTEL => 'requested', REM => 'requested', LAST => 'requested', RES => 'requested',
    KANRES => 'conditional', RESAD => 'accepted', LEV => 'shipped', NEG => 'unfilled', MAK => 'cancelled',
    AVBEST => undef, EJAVB => undef, AVSL => undef,
);
is_deeply( $map, \%expected, 'status_map values' );

my %known = map { $_ => 1 } @{ Koha::ILL::Supply::Status->all };
my @bad = grep { defined $map->{$_} && !$known{ $map->{$_} } } keys %$map;
is_deeply( \@bad, [], 'every normalised status is a core status' );

# every code the plugin can derive from a Libris status is mapped. translate_status keeps its
# table in a lexical that cannot be reached, so the raw statuses are read from its source:
# adding a code there without a status_map key turns this red.
my @raw = do {
    my $file = $INC{'Koha/Plugin/Com/OpenFifth/Libris.pm'};
    open my $fh, '<:encoding(UTF-8)', $file or die "Cannot read $file: $!\n";
    my $src = do { local $/; <$fh> };
    close $fh;
    my ($body) = $src =~ /^sub translate_status \{(.*?)^\}/ms;
    $body =~ /^\s*'([^']+)'\s*=>\s*'\w+'/mg;
};
# the floor follows the map: every key but AVSL (ours) is read from translate_status
cmp_ok( scalar @raw, '>=', scalar( keys %$map ) - 1, 'found the raw statuses of translate_status' );
my @unmapped = grep { !defined || !exists $map->{$_} } map { Koha::Plugin::Com::OpenFifth::Libris::translate_status($_) } @raw;
is_deeply( \@unmapped, [], 'every code translate_status returns is a status_map key' );
my %returned = map { Koha::Plugin::Com::OpenFifth::Libris::translate_status($_) => 1 } @raw;
is_deeply( [ sort grep { $_ ne 'AVSL' && !$returned{$_} } keys %$map ], [], 'every status_map key but AVSL (ours, never read from Libris) is a code translate_status returns' );

my %labels = (
    UTEL => 'Uteliggande', REM => 'Remitterad', LAST => 'Läst', RES => 'Reservation', KANRES => 'Kan reserveras',
    RESAD => 'Reserverad', LEV => 'Levererad', NEG => 'Negativt svar', MAK => 'Makulerad', AVBEST => 'Avbeställd',
    EJAVB => 'Ej avbeställd!', AVSL => 'Avslutad',
);
is( $driver->status_label($_), $labels{$_}, "label of $_" ) for sort keys %labels;
is( $driver->status_label('XX'), 'XX', 'an unknown code is its own label' );

# The labels and translate_status are two tables of the same statuses. The migration writes
# the label (Migrate::request_data) and the driver reads it back with translate_status, so a
# label that drifts from the text Libris uses loses the status of every migrated request.
{
    require Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate;
    {
        package FakeAttributes;
        sub new  { return bless { list => [] }, shift }
        sub next { return }
        package FakeLegacy;
        sub new                 { my ( $class, %o ) = @_; return bless {%o}, $class }
        sub extended_attributes { return FakeAttributes->new }
        sub orderid             { return $_[0]{orderid} }
        sub medium              { return $_[0]{medium} }
        sub status              { return $_[0]{status} }
    }
    my ( @label_drift, @migrate_drift );
    foreach my $code ( sort keys %returned ) {
        my $label = $driver->status_label($code);
        push @label_drift, $code unless ( Koha::Plugin::Com::OpenFifth::Libris::translate_status($label) // '' ) eq $code;
        my $data = Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate::request_data( FakeLegacy->new( orderid => '9001', status => "OUT_$code" ) );
        push @migrate_drift, $code unless ( Koha::Plugin::Com::OpenFifth::Libris::translate_status( $data->{status} ) // '' ) eq $code;
    }
    is_deeply( \@label_drift, [], 'the label of every code translate_status returns translates back to that code' );
    is_deeply( \@migrate_drift, [], '... and so does the status the migration rebuilds from OUT_<code>' );
    is( Koha::Plugin::Com::OpenFifth::Libris::translate_status( $driver->status_label('AVSL') ), undef, 'the label of AVSL (ours) is not a status Libris sends' );
}

# What counts as personal is listed twice: @PERSONAL_KEYS (the plugin's copy of a request)
# and @ANON_ATTRIBUTES plus end_user_* (the legacy ILL request, where the hash end_user is
# flattened to end_user_<field>). A key added to one list only leaves data behind on Close.
{
    require Koha::Plugin::Com::OpenFifth::Libris::Supply::Store;
    no warnings 'once';
    my %store  = map { $_ => 1 } @Koha::Plugin::Com::OpenFifth::Libris::Supply::Store::PERSONAL_KEYS;
    my %legacy = map { $_ => 1 } @Koha::Plugin::Com::OpenFifth::Libris::ANON_ATTRIBUTES;
    ok( scalar( keys %store ) && scalar( keys %legacy ), 'both lists of personal keys are there' );
    is_deeply( [ sort grep { $_ ne 'end_user' && !$legacy{$_} } keys %store ], [], 'every personal key of the store is blanked in the legacy copy' );
    is_deeply( [ sort grep { !$store{ /^end_user_/ ? 'end_user' : $_ } } keys %legacy ], [], 'every attribute blanked in the legacy copy is a personal key of the store' );
}

done_testing;

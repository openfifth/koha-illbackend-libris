#!/usr/bin/perl

=pod

=head1 supply_lifecycle

The plugin's install, upgrade and environment_warnings with and without the ILL
supply drivers. CREATE TABLE commits implicitly, so the store's install is mocked
(supply_store.t covers the table) and everything runs in a transaction that is rolled
back: the plugin data of the database (last_upgraded, last_supply_migration) is left
as it was.

=cut

use Modern::Perl;
use Test::More;
use Test::MockModule;

use Koha::Database;
use lib 't/lib';
use LibrisTestHelper qw( plugin supply_framework_or_skip );

supply_framework_or_skip();

# upgrade migrates the open requests of the database it runs on: not what this test is about
require Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate;
my $migrate_mock = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate');
$migrate_mock->mock( run => sub { return [] } );

my $installs   = 0;
my $store_mock = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris::Supply::Store');
$store_mock->mock( install => sub { $installs++; return 1 } );

my $schema = Koha::Database->new->schema;
$schema->storage->txn_begin;

my $plugin  = plugin();
my %before  = map { $_ => scalar $plugin->retrieve_data($_) } qw( last_upgraded last_supply_migration );
my $pattern = qr/no ILL supply drivers/;

sub run_warned {
    my ($code) = @_;
    my $warning = '';
    my $result;
    {
        local $SIG{__WARN__} = sub { $warning .= shift };
        $result = $code->();
    }
    return ( $result, $warning );
}

my ( $result, $warning ) = run_warned( sub { $plugin->install } );
is( $result, 1, 'install returns 1' );
unlike( $warning, $pattern, '... without the supply warning' );
is( $plugin->install, 1, '... and is repeatable' );
is( $plugin->upgrade, 1, 'upgrade returns 1' );
is( $installs, 3, 'install and upgrade create the supply table' );
unlike( join( "\n", @{ $plugin->environment_warnings } ), $pattern, 'no supply warning with the framework' );

my $module = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris');
$module->redefine( _supply_framework_available => sub { 0 } );

( $result, $warning ) = run_warned( sub { $plugin->install } );
is( $result, 0, 'install returns 0 without the supply framework' );
like( $warning, $pattern, '... and warns why' );

( $result, $warning ) = run_warned( sub { $plugin->upgrade } );
is( $result, 0, 'upgrade returns 0 without the supply framework' );
like( $warning, $pattern, '... and warns why' );

like( join( "\n", @{ $plugin->environment_warnings } ), $pattern, 'environment_warnings reports it' );
is( $installs, 3, 'no table is created without the supply framework' );

$schema->storage->txn_rollback;
is_deeply(
    { map { $_ => scalar plugin()->retrieve_data($_) } qw( last_upgraded last_supply_migration ) }, \%before,
    'the plugin data of the database is left as it was'
);

done_testing;

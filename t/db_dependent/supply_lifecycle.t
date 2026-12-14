#!/usr/bin/perl

=pod

=head1 supply_lifecycle

The plugin's install, upgrade and environment_warnings with and without the ILL
supply drivers. CREATE TABLE commits implicitly, so this runs without a transaction.

=cut

use Modern::Perl;
use Test::More;
use Test::MockModule;

use lib 't/lib';
use LibrisTestHelper qw( plugin supply_framework_or_skip );

supply_framework_or_skip();

my $plugin  = plugin();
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

done_testing;

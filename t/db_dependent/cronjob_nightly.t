#!/usr/bin/perl

=pod

=head1 cronjob_nightly

The plugin cron hook: what it runs, in which order, and the switch that turns
it off.

=cut

use Modern::Perl;
use Test::More tests => 7;
use Test::MockModule;

use Koha::Database;
use lib 't/lib';
use LibrisTestHelper qw( plugin libris_config reset_plugin_state );

my $schema = Koha::Database->new->schema;
$schema->storage->txn_begin;
reset_plugin_state();

my $ns = 'Koha::Plugin::Com::OpenFifth::Libris::Processor';
my ( @calls, %die );
my %mock = map {
    my $name = $_;
    my $m    = Test::MockModule->new("${ns}::$name");
    $m->redefine(
        run => sub {
            my ( $self, $update, $options ) = @_;
            push @calls, join( ':', $name, $options->{mode} // '' );
            die "$name failed on purpose\n" if $die{$name};
            return;
        }
    );
    ( $name => $m );
} qw( Import Refresh CircStatus Reminders );

my $plugin = plugin();
my @warnings;
local $SIG{__WARN__} = sub { push @warnings, @_ };

# Not configured: nothing to do
$plugin->cronjob_nightly;
is_deeply( \@calls, [], 'Nothing runs when the plugin is not configured' );

# Default: outgoing, then refresh, then circstatus. Reminders is left to its own job
libris_config();
$plugin->cronjob_nightly;
is_deeply( \@calls, [ 'Import:outgoing', 'Refresh:', 'CircStatus:' ], 'Default run: Import outgoing, Refresh, CircStatus' );

# cron_modes
@calls = ();
libris_config( { cron_modes => [ 'outgoing', 'recent' ] } );
$plugin->cronjob_nightly;
is_deeply( \@calls, [ 'Import:outgoing', 'Import:recent', 'Refresh:', 'CircStatus:' ], 'Import runs once for each mode in cron_modes' );

# A failing step is reported and does not stop the next one
@calls = @warnings = ();
$die{Import} = 1;
libris_config();
$plugin->cronjob_nightly;
is_deeply( \@calls, [ 'Import:outgoing', 'Refresh:', 'CircStatus:' ], 'A failing step does not stop the following steps' );
like( "@warnings", qr/Import \(outgoing\) failed: Import failed on purpose/, '... and is reported' );
$die{Import} = 0;

# The switch
@calls = ();
libris_config( { disable_cron_hook => 1 } );
$plugin->cronjob_nightly;
is_deeply( \@calls, [], 'Nothing runs when the cron hook is disabled' );

libris_config( { disable_cron_hook => 0 } );
$plugin->cronjob_nightly;
is( scalar @calls, 3, 'It runs again when the setting is 0' );

$schema->storage->txn_rollback;

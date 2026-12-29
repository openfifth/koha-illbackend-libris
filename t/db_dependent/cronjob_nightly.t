#!/usr/bin/perl

=pod

=head1 cronjob_nightly

The plugin cron hook: what it runs, in which order, and the switch that turns
it off.

=cut

use Modern::Perl;
use Test::More tests => 11;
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
is_deeply(
    \@calls, [ 'Import:outgoing', 'Refresh:', 'CircStatus:' ],
    'Default run: Import outgoing, Refresh, CircStatus'
);

# cron_modes
@calls = ();
libris_config( { cron_modes => [ 'outgoing', 'recent' ] } );
$plugin->cronjob_nightly;
is_deeply(
    \@calls, [ 'Import:outgoing', 'Refresh:', 'CircStatus:' ],
    'Import runs once, for outgoing only: the other modes belong to the supply poll'
);

# A failing step is reported and does not stop the next one
@calls = @warnings = ();
$die{Import} = 1;
libris_config();
$plugin->cronjob_nightly;
is_deeply(
    \@calls, [ 'Import:outgoing', 'Refresh:', 'CircStatus:' ],
    'A failing step does not stop the following steps'
);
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

# A lock problem is not "still running"
{
    my $script = Test::MockModule->new('Koha::Script');
    my $error;
    $script->redefine( lock_exec => sub { die $error } );
    @calls = @warnings = ();
    libris_config();
    $error = "Unable to acquire the lock /var/lock/koha/x: Resource temporarily unavailable";
    $plugin->cronjob_nightly;
    like(
        "@warnings", qr/previous cron run is still running/,
        'A lock that is held means the last run is still going'
    );
    is_deeply( \@calls, [], '... and nothing runs' );
    $error = "Unable to open the lock file /var/lock/koha/x: Permission denied";
    eval { $plugin->cronjob_nightly };
    like(
        $@, qr/could not take the cron lock: Unable to open the lock file/,
        'A lock that can not be made is an error, not "still running"'
    );
}

# A damaged saved configuration is reported clearly
{
    $schema->resultset('PluginData')
        ->search( { plugin_class => 'Koha::Plugin::Com::OpenFifth::Libris', plugin_key => 'config' } )
        ->update( { plugin_value => '{not json' } );
    eval { $plugin->cronjob_nightly };
    like(
        $@, qr/saved configuration can not be read: The saved Libris configuration is not valid JSON/,
        'A damaged configuration is reported, not an obscure JSON error'
    );
}

$schema->storage->txn_rollback;

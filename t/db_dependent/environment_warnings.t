#!/usr/bin/perl

=pod

=head1 environment_warnings

Leftovers of the old backend, the koha-conf setting and bm_librisill are
reported.

=cut

use Modern::Perl;
use File::Temp qw( tempdir );
use File::Path qw( make_path );
use Test::More tests => 7;
use Test::MockModule;

use Koha::Database;
use C4::Context;
use lib 't/lib';
use LibrisTestHelper qw( plugin libris_config reset_plugin_state );

my $schema = Koha::Database->new->schema;
$schema->storage->txn_begin;
reset_plugin_state();

my $class  = 'Koha/Plugin/Com/OpenFifth/Libris.pm';
my $plugin = plugin();

my $legacy_file;
my $module = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris');
$module->redefine( _legacy_config_file => sub { $legacy_file } );

my $backend_dir;
my $context = Test::MockModule->new('C4::Context');
my $orig    = C4::Context->can('config');
$context->redefine(
    config => sub {
        my ( $self, $key ) = @_;
        return { backend_directory => $backend_dir } if $key && $key eq 'interlibrary_loans';
        return $orig->( $self, $key );
    }
);

is_deeply( $plugin->environment_warnings, [], 'A clean installation has no warnings' );

# The old backend is still installed
my $dir = tempdir( CLEANUP => 1 );
make_path("$dir/Libris");
open my $fh, '>', "$dir/Libris/Base.pm" or die $!;
close $fh;
$backend_dir = $dir;
my @w = @{ $plugin->environment_warnings };
is( scalar @w, 1, 'The old backend gives one warning' );
like( $w[0], qr/old Libris backend is still installed/, '... saying so' );
$backend_dir = undef;

# koha-conf still names the legacy config
$legacy_file = '/etc/koha/libris.yaml';
@w           = @{ $plugin->environment_warnings };
like(
    $w[0], qr/libris_config.*used until you save a configuration/s,
    'The legacy setting is used until a configuration is saved'
);
libris_config();
@w = @{ plugin()->environment_warnings };
like( $w[0], qr/ignored now that the plugin is configured/, '... and ignored after' );
$legacy_file = undef;

# bm_librisill has settings in plugin_data
$schema->resultset('PluginData')
    ->create(
    { plugin_class => 'Koha::Plugin::Com::BM::BM_librisill', plugin_key => 'itemtype', plugin_value => 'X' } );
@w = @{ plugin()->environment_warnings };
is( scalar @w, 1, 'bm_librisill gives one warning' );
like( $w[0], qr/bm_librisill plugin is installed/, '... saying so' );

$schema->storage->txn_rollback;

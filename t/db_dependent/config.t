#!/usr/bin/perl

=pod

=head1 config

Saving, loading and the legacy fallback of the plugin configuration.

=cut

use Modern::Perl;
use utf8;
use File::Temp qw( tempdir );
use Test::More tests => 13;
use Test::MockModule;
use Test::Exception;

use t::lib::TestBuilder;
use Koha::Database;
use lib 't/lib';
use LibrisTestHelper qw( plugin reset_plugin_state );

my $schema = Koha::Database->new->schema;
$schema->storage->txn_begin;
reset_plugin_state();

my $class  = 'Koha::Plugin::Com::OpenFifth::Libris';
my $plugin = plugin();

# Nothing saved, no legacy file
my $legacy = Test::MockModule->new($class);
$legacy->redefine( _legacy_config_file => sub { undef } );
is_deeply( $plugin->get_config, {}, 'No saved configuration is an empty hash' );
throws_ok { $class->can('load_config')->() } qr/No Libris configuration found/,
    'load_config dies when nothing is configured';

# Round trip, including non-ASCII values
my $config = {
    libraries            => { Tst => { libris_key => 'k' } }, ill_callnumber => 'Fjärrlån', item_level_holds => 0,
    patron_id_attributes => [ 'A', 'B' ]
};
$plugin->save_config($config);
is_deeply( $plugin->get_config,            $config, 'A saved configuration is read back unchanged' );
is_deeply( $class->can('load_config')->(), $config, 'load_config returns the saved configuration' );
is( plugin()->get_config->{item_level_holds}, 0, 'A setting that is 0 stays defined' );

# api_base_url
is( $class->can('api_base_url')->($config), 'https://iller.libris.kb.se/librisfjarrlan/api', 'Default API base URL' );
is(
    $class->can('api_base_url')->( { libris_api_url => 'http://localhost:3000/api' } ), 'http://localhost:3000/api',
    'API base URL can be overridden'
);

# Legacy YAML file: used when nothing is saved, ignored when something is
my $dir  = tempdir( CLEANUP => 1 );
my $file = "$dir/config.yaml";
open my $fh, '>:utf8', $file or die $!;
print $fh "---\nlibraries:\n  Old:\n    libris_key: oldkey\nill_callnumber: Fjärrlån\n";
close $fh;
$legacy->redefine( _legacy_config_file => sub { $file } );
$schema->resultset('PluginData')->search( { plugin_class => $class, plugin_key => 'config' } )->delete;
is_deeply(
    $class->can('load_config')->(),
    { libraries => { Old => { libris_key => 'oldkey' } }, ill_callnumber => 'Fjärrlån' },
    'The legacy YAML file is read when nothing is saved'
);

$plugin->import_legacy_config;
is_deeply(
    plugin()->get_config->{libraries}, { Old => { libris_key => 'oldkey' } },
    'import_legacy_config saves the legacy file as the configuration'
);

# An import only changes what the file has: the rest stays as it is, and what it does not
# mention is not touched. Then what changed is reported.
$plugin->save_config(
    {
        libraries => { Other => { libris_key => 'o' }, Old => { libris_key => 'stale' } }, ill_branch => 'B',
        ill_callnumber => 'Mine'
    }
);
my $before = plugin()->get_config;
$plugin->import_legacy_config;
my $after = plugin()->get_config;
is_deeply(
    $after->{libraries}, { Other => { libris_key => 'o' }, Old => { libris_key => 'oldkey' } },
    'An import overwrites the libraries it has and keeps the others'
);
is( $after->{ill_branch},    'B',        '... keeps a setting the file does not have' );
is( $after->{ill_callnumber}, 'Fjärrlån', '... and overwrites one that it has' );
is_deeply(
    $plugin->changed_settings( $before, $after ),
    { fields => { ill_callnumber => 1 }, libraries => { Old => 'key' }, other => [] },
    'changed_settings names the settings, and the libraries, that the import changed'
);

$schema->storage->txn_rollback;

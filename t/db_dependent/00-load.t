#!/usr/bin/perl

=pod

=head1 00-load

The plugin template's load test, for this plugin: the module loads and can be
created, its version is the one in package.json (which the release scripts keep
in step), and it states its licence.

=cut

use Modern::Perl;
use Test::More tests => 8;
use Test::Exception;
use JSON::MaybeXS qw(decode_json);
use Path::Tiny qw(path);

use Koha::Database;

my $plugin_dir = $ENV{KOHA_PLUGIN_DIR} || '.';
unshift @INC, $plugin_dir;

my $package_json = decode_json( path($plugin_dir)->child('package.json')->slurp );
my $module       = $package_json->{plugin}->{module};
my $pm_path      = $package_json->{plugin}->{pm_path};

# Creating a plugin stores its install data, so do it in a transaction
my $schema = Koha::Database->new->schema;
$schema->storage->txn_begin;

use_ok($module);

my $plugin;
lives_ok { $plugin = $module->new( { enable_plugins => 1 } ) } 'Plugin can be instantiated';

is( $plugin->{metadata}->{version}, $package_json->{version}, 'Plugin version matches package.json' );
ok( -f path($plugin_dir)->child($pm_path), 'pm_path in package.json points at the plugin module' );
is( $plugin->{metadata}->{name}, 'Libris', 'The name is the backend name that requests are stored under' );
is( $plugin->{metadata}->{license}, 'GPL-3.0-or-later', 'Plugin declares its licence in metadata' );
like( $plugin->{metadata}->{description}, qr/GPL-3\.0-or-later/, 'Licence is visible in the description shown in Koha' );
ok( $plugin->{metadata}->{minimum_version} ge '25.11', 'Koha 25.11 or newer is required' );

$schema->storage->txn_rollback;

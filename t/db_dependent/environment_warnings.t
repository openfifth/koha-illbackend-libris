#!/usr/bin/perl

=pod

=head1 environment_warnings

Leftovers of the old backend, the koha-conf setting and bm_librisill are
reported.

=cut

use Modern::Perl;
use File::Temp qw( tempdir );
use File::Path qw( make_path );
use Test::More tests => 12;
use Test::MockModule;

use Koha::Database;
use t::lib::TestBuilder;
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

# A reminder letter that does not exist
$schema->resultset('PluginData')->search( { plugin_class => 'Koha::Plugin::Com::BM::BM_librisill' } )->delete;
my $cfg = libris_config();
plugin()->save_config( { %$cfg, reminders => { 'Lån' => [ { days_after => 0, letter_code => 'ILL_NOSUCH' } ] } } );
@w = @{ plugin()->environment_warnings };
is( scalar @w, 1, 'A reminder letter that does not exist gives a warning' );
like( $w[0], qr/ILL_NOSUCH.*Lån.*does not exist/, '... naming the letter and the type' );
my $builder = t::lib::TestBuilder->new;
$builder->build_object(
    { class => 'Koha::Notice::Templates', value => { module => 'ill', code => 'ILL_NOSUCH', branchcode => '', lang => 'default', message_transport_type => 'email' } } );
is_deeply( plugin()->environment_warnings, [], 'It is gone when the letter is created' );
plugin()->save_config($cfg);

# Arrival letters: the Interlibrary loans module if the letter is there, else Circulation
is( Koha::Plugin::Com::OpenFifth::Libris::_letter_module('ILL_NOSUCH'), 'ill', 'A letter in the ill module is used from there' );
$schema->resultset('Letter')->search( { code => 'ILL_NOSUCH' } )->delete;
is( Koha::Plugin::Com::OpenFifth::Libris::_letter_module('ILL_NOSUCH'), 'circulation', '... else the circulation module is used' );

$schema->storage->txn_rollback;

#!/usr/bin/perl

=pod

=head1 configure

The configuration page: saving, rejecting bad input, the import buttons, and
what is shown. The template and the output are mocked.

=cut

use Modern::Perl;
use utf8;
use CGI;
use Test::More;
use Test::MockModule;

use t::lib::TestBuilder;
use Koha::Database;
use lib 't/lib';
use LibrisTestHelper qw( plugin libris_config reset_plugin_state );

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;
reset_plugin_state();

my $ns = 'Koha::Plugin::Com::OpenFifth::Libris';

# A template that remembers what it was given
{

    package FakeTemplate;
    sub new    { bless { params => {} }, shift }
    sub param  { my ( $self, %p ) = @_; @{ $self->{params} }{ keys %p } = values %p; return }
    sub output { 'html' }
}
my ( $template, $html );
my $base = Test::MockModule->new('Koha::Plugins::Base');
$base->redefine( get_template => sub { $template = FakeTemplate->new } );
$base->redefine( output_html  => sub { $html     = $_[1] } );

my $plugin = plugin();
my $legacy_file;
my $mod = Test::MockModule->new($ns);
$mod->redefine( _legacy_config_file => sub { $legacy_file } );

sub configure {
    my (%form) = @_;
    my $cgi = CGI->new;
    $cgi->param( $_ => ref $form{$_} ? @{ $form{$_} } : $form{$_} ) for keys %form;
    $plugin->{cgi} = $cgi;
    $plugin->configure;
    return $template->{params};
}

# --- The form
my $p = configure();
is( $html,                       'html', 'The page is output' );
is( scalar @{ $p->{messages} },  0,      'No messages when nothing was done' );
is( scalar @{ $p->{libraries} }, 0,      'No library rows when nothing is configured (the page adds rows)' );
my %field = map { $_->{name} => $_ } @{ $p->{fields} };
ok(
    $field{ill_itemtype} && $field{disable_cron_hook} && $field{cron_modes} && $field{close_on_return},
    'The settings are on the page, including the cron ones and close_on_return'
);
is( $field{close_on_return}{value}, 1, 'A setting that is not saved shows its default (close on return)' );
is( $field{patron_id_field}{value}, 'cardnumber', '... also for text settings' );
is( $field{cron_modes}{value}, 'outgoing', '... and lists' );
is( $field{ill_branch}{value}, '', 'A setting without a default is empty' );
is( $field{disable_cron_hook}{section}, 'cron', 'The cron settings are in their own section' );
ok( !$p->{cron_hook_disabled}, 'The cron hook is shown as enabled by default' );

# --- The last supply migration is shown
$plugin->store_data( { last_supply_migration => '2026-12-14 10:00:00: migrated 3, skipped 1, errors 0' } );
$p = configure();
is( $p->{supply_migration}, '2026-12-14 10:00:00: migrated 3, skipped 1, errors 0', 'The summary of the last supply migration is given to the page' );
$plugin->store_data( { last_supply_migration => undef } );

# --- Saving
my $unknown = $builder->build_object( { class => 'Koha::Patrons' } );
$p = configure(
    op                 => 'cud-save',               lib_sigil => [ 'Tst', 'Abc', '' ], lib_key => [ 'k1', 'k2', '' ],
    cfg_unknown_patron => $unknown->borrowernumber, cfg_ill_callnumber => 'Fjärrlån',  cfg_disable_cron_hook => '1',
    cfg_cron_modes     => 'outgoing, recent',
    advanced           => '{"subfields_for_942":{"n":1}}',
);
is_deeply( $p->{messages}, ['Configuration saved.'], 'Saving gives a message' );
my $saved = plugin()->get_config;
is_deeply(
    $saved->{libraries}, { Tst => { libris_key => 'k1' }, Abc => { libris_key => 'k2' } },
    'The libraries are saved'
);
is( $saved->{ill_callnumber},    'Fjärrlån', 'Settings are saved' );
is( $saved->{disable_cron_hook}, 1,          'The cron hook can be disabled' );
is_deeply( $saved->{cron_modes},        [ 'outgoing', 'recent' ], '... and its modes chosen' );
is_deeply( $saved->{subfields_for_942}, { n => 1 },               'The advanced JSON is saved' );
ok( $p->{cron_hook_disabled}, 'The page then shows the cron hook as disabled' );
is( ( grep { $_->{sigil} eq 'Abc' } @{ $p->{libraries} } ) + 0, 1, 'The saved libraries are shown again' );
like( $p->{advanced}, qr/subfields_for_942/, '... and the advanced settings' );

# --- Only the cud- operations change anything
my $kept = plugin()->get_config;
$p = configure( op => 'save', lib_sigil => ['Evil'], lib_key => ['k'] );
is_deeply( plugin()->get_config, $kept, 'An operation without cud- does not save' );
$p = configure( lib_sigil => ['Evil'], lib_key => ['k'] );
is_deeply( plugin()->get_config, $kept, 'No operation does not save' );
$p = configure(
    op       => 'cud-save', lib_sigil => ['Tst'], lib_key => ['k'],
    advanced => '{"unknown_patron": 1, "libris_api_url": "http://evil.example", "reminders": {"Lån": []}}'
);
my $after = plugin()->get_config;
ok(
    !exists $after->{libris_api_url} && !exists $after->{unknown_patron},
    'The advanced box can only set the advanced settings'
);
is_deeply( $after->{reminders}, { 'Lån' => [] }, '... which it does set' );
$p = configure( op => 'cud-save', lib_sigil => ['Tst'], lib_key => ['k'], advanced => '{"subfields_for_942":{"n":1}}' );
$saved = plugin()->get_config;
ok( !exists $saved->{reminders}, 'Settings not on the page are dropped when it is saved' );
$p = configure( op => 'cud-save', lib_sigil => ['Tst'], lib_key => ['k'], advanced => '{"subfields_for_942":{"n":1}}' );

# --- The API keys are encrypted, never shown, and kept when the key is left empty
my $raw = $schema->resultset('PluginData')->search( { plugin_class => ref plugin(), plugin_key => 'config' } )->first->plugin_value;
unlike( $raw, qr/k1|k2/, 'The stored configuration does not contain the API keys' );
like( $raw, qr/enc1:[0-9a-f]+/, '... but encrypted ones' );
ok( !grep( { exists $_->{libris_key} } @{ $p->{libraries} } ), 'The keys are not given to the template' );
$p = configure( op => 'cud-save', lib_sigil => [ 'Tst', 'Abc' ], lib_key => [ '', 'changed' ], advanced => '{}' );
is( plugin()->get_config->{libraries}{Tst}{libris_key}, 'k',       'An empty key keeps the saved one' );
is( plugin()->get_config->{libraries}{Abc}{libris_key}, 'changed', '... and a typed one replaces it' );
$p = configure( op => 'cud-save', lib_sigil => ['Tst'], lib_key => [''], advanced => '{}' );
is_deeply( [ sort keys %{ plugin()->get_config->{libraries} } ], ['Tst'], 'A library left out of the form is removed' );
# A key saved by an earlier version, in plain text, is encrypted when the page is opened
$schema->resultset('PluginData')->search( { plugin_class => ref plugin(), plugin_key => 'config' } )
    ->update( { plugin_value => '{"libraries":{"Old":{"libris_key":"plainkey"}}}' } );
is( plugin()->get_config->{libraries}{Old}{libris_key}, 'plainkey', 'A plain key is still read' );
$p = configure();
like( $p->{messages}[0], qr/API keys have been encrypted/, 'Opening the page encrypts it' );
$raw = $schema->resultset('PluginData')->search( { plugin_class => ref plugin(), plugin_key => 'config' } )->first->plugin_value;
unlike( $raw, qr/plainkey/, '... and the plain text is gone' );
is( plugin()->get_config->{libraries}{Old}{libris_key}, 'plainkey', '... while it still reads back' );

# --- Bad input is not saved
my $before = plugin()->get_config;
$p = configure( op => 'cud-save', lib_sigil => ['NoKey'], lib_key => [''] );
like( $p->{errors}[0], qr/needs both a sigil and a Libris API key/, 'A new library without a key is an error' );
is_deeply( plugin()->get_config, $before, '... and nothing is saved' );
$p = configure( op => 'cud-save', lib_sigil => ['Tst'], lib_key => ['k'], advanced => '{not json' );
like( $p->{errors}[0], qr/not valid JSON/, 'Broken JSON is an error' );
$p = configure( op => 'cud-save', lib_sigil => ['Tst'], lib_key => ['k'], cfg_unknown_patron => 'abc' );
like( $p->{errors}[0], qr/must be a number/, 'A number field must be a number' );
is_deeply( plugin()->get_config, $before, 'Still nothing saved' );

# --- Import buttons
$legacy_file = undef;
$p           = configure( op => 'cud-import-legacy' );
like(
    $p->{errors}[0], qr/Could not import the legacy configuration/,
    'Importing a legacy file fails clearly when there is none'
);
$p = configure( op => 'cud-import-bm' );
like(
    $p->{errors}[0], qr/Could not import from the bm_librisill plugin/,
    'Importing bm_librisill settings fails clearly when there are none'
);

$schema->resultset('PluginData')->create(
    {
        plugin_class => 'Koha::Plugin::Com::BM::BM_librisill', plugin_key => 'apikeys',
        plugin_value => "New : newkey\n"
    }
);
$p = configure( op => 'cud-import-bm' );
like(
    $p->{messages}[0], qr/Imported and saved the settings from the bm_librisill/,
    'bm_librisill settings are imported'
);
is( plugin()->get_config->{libraries}{New}{libris_key}, 'newkey', '... and saved' );
like( $p->{messages}[1] // $p->{messages}[0], qr/changed by the import/, '... and the import says what it changed' );
is( ( grep { $_->{sigil} eq 'New' } @{ $p->{libraries} } )[0]{changed}, 'new', '... marking the added library' );
ok(
    ( grep { /bm_librisill plugin is installed/ } @{ $p->{warnings} } ),
    'The page warns that bm_librisill is still installed'
);

# --- install, upgrade, uninstall
my @warnings;
require Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate;
my $migrate_mock = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate');
$migrate_mock->mock( run => sub { return [] } );    # upgrade must not migrate the requests of the database

# CREATE TABLE and DROP TABLE commit implicitly, which would end this test's transaction (leaking
# what it built) and drop the table of the database the suite runs on: the store is mocked.
my %ddl;
my $store_mock = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris::Supply::Store');
$store_mock->mock( install   => sub { $ddl{install}++;   return 1 } );
$store_mock->mock( uninstall => sub { $ddl{uninstall}++; return 1 } );
{
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    ok( $plugin->install, 'install succeeds' );
    ok( $plugin->upgrade, 'upgrade succeeds' );
}
like( "@warnings", qr/Libris ILL backend: .*bm_librisill/, 'Leftovers are written to the log on install and upgrade' );
ok( $plugin->retrieve_data('last_upgraded'), 'upgrade records when it ran' );
ok( $plugin->uninstall,                      'uninstall succeeds' );
is_deeply( \%ddl, { install => 2, uninstall => 1 }, 'install and upgrade create the supply table, uninstall drops it' );

# --- The settings of each library
my $lib_type = $builder->build_object( { class => 'Koha::ItemTypes' } )->itemtype;
$p = configure(
    op                 => 'cud-save', lib_sigil => ['Tst'], lib_key => ['k'], lib_ill_itemtype => [$lib_type],
    lib_ill_callnumber => ['Fjärr, Tst'], advanced => '{}'
);
is( plugin()->get_config->{libraries}{Tst}{ill_itemtype}, $lib_type, 'The item type of a library is saved' );
is( $p->{libraries}[0]{ill_itemtype}, $lib_type, '... and given back to the page' );

$schema->storage->txn_rollback;
done_testing();

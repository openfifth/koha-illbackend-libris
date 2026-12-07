#!/usr/bin/perl

=pod

=head1 config_from_cgi

Tests for Koha::Plugin::Com::OpenFifth::Libris::_config_from_cgi: turning the
configuration form into the stored config hash.

=cut

use Modern::Perl;
use utf8;
use CGI;
use Test::More tests => 20;
use lib ".";

BEGIN { use_ok('Koha::Plugin::Com::OpenFifth::Libris'); }

my $class = 'Koha::Plugin::Com::OpenFifth::Libris';

sub form { CGI->new( {@_} ) }

my $cgi = CGI->new;
$cgi->param( lib_sigil                => 'Abc',  '' );
$cgi->param( lib_key                  => 'key1', '' );
$cgi->param( cfg_ill_itemtype         => 'BK' );
$cgi->param( cfg_unknown_patron       => ' 12 ' );
$cgi->param( cfg_item_level_holds     => '0' );
$cgi->param( cfg_patron_id_attributes => 'A, B ,,C' );
$cgi->param( cfg_ill_callnumber       => 'Fjärrlån' );
$cgi->param( cfg_partner_code         => '' );
$cgi->param( cfg_disable_cron_hook    => '1' );
$cgi->param( cfg_cron_modes           => 'outgoing, recent' );
$cgi->param( advanced                 => '{"subfields_for_942":{"n":1}}' );

my $config = $class->_config_from_cgi($cgi);
is_deeply(
    $config->{libraries}, { Abc => { libris_key => 'key1' } },
    'Libraries become a sigil => key hash, empty rows dropped'
);
is( $config->{unknown_patron},   12, 'Ints are trimmed and numeric' );
is( $config->{item_level_holds}, 0,  'A bool set to 0 is kept (defined, not empty)' );
ok( !exists $config->{partner_code}, 'Empty values are left out' );
is_deeply( $config->{patron_id_attributes}, [qw( A B C )], 'Lists are split on commas' );
is( $config->{ill_callnumber},    'Fjärrlån', 'Non-ASCII text is kept' );
is( $config->{disable_cron_hook}, 1,          'The cron hook switch is a number' );
is_deeply( $config->{cron_modes},        [qw( outgoing recent )], 'cron_modes is a list' );
is_deeply( $config->{subfields_for_942}, { n => 1 },              'Advanced JSON is merged in' );

# reminders
is( $class->can('validate_reminders')->(undef), undef, 'No reminders is fine' );
my $good = { 'Lån' => [ { days_after => 0, letter_code => 'L1' } ], Kopia => [ { days_after => 14, letter_code => 'K1' } ] };
is( $class->can('validate_reminders')->($good), undef, 'Valid reminders are accepted' );
like( $class->can('validate_reminders')->( { Lan => [] } ), qr/unknown type 'Lan'/, 'A misspelt type is an error' );
like( $class->can('validate_reminders')->( { 'Lån' => {} } ), qr/must be a list/, 'A type must be a list' );
like( $class->can('validate_reminders')->( { 'Lån' => [ { days_after => 'x', letter_code => 'L' } ] } ), qr/days_after/, 'days_after must be a number' );
like( $class->can('validate_reminders')->( { 'Lån' => [ { days_after => 1 } ] } ), qr/letter_code/, 'A letter code is required' );
like( $class->can('validate_reminders')->( [] ), qr/object/, 'It must be an object' );
my $badrem = CGI->new;
$badrem->param( lib_sigil => 'Abc' );
$badrem->param( lib_key   => 'k' );
$badrem->param( advanced  => '{"reminders":{"Lan":[]}}' );
like( $class->_config_from_cgi($badrem)->{_error}, qr/unknown type/, 'Saving the page with bad reminders is an error' );

my $bad = CGI->new;
$bad->param( lib_sigil => 'Abc' );
$bad->param( lib_key   => '' );
like( $class->_config_from_cgi($bad)->{_error}, qr/sigil and a Libris API key/, 'A library without a key is an error' );

my $nolib = CGI->new;
$nolib->param( cfg_unknown_patron => 'x' );
like( $class->_config_from_cgi($nolib)->{_error}, qr/must be a number/, 'A non-numeric int is an error' );

#!/usr/bin/perl

=head1 NAME

migrate_supply.pl - Move open Libris requests to us into the supply framework

=head1 SYNOPSIS

  perl migrate_supply.pl [-v] [--confirm]

  -v, --verbose   one line per request: illrequest_id orderid result detail
  --confirm       migrate; without it this is a dry run and nothing is written
  -h, --help      this help

Run as the Koha user, e.g. C<koha-shell -c "perl migrate_supply.pl -v" E<lt>instanceE<gt>>,
with PERL5LIB including the plugins directory.

=head1 DESCRIPTION

Runs L<Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate>. The plugin's upgrade
does the same; use this tool to see what would happen first, or to run it again.

Always prints a line C<Totals:> with the number of requests per result (C<migrated>,
C<would_migrate>, C<linked>, C<would_link>, C<linked_closed>, C<would_link_closed>,
C<skipped>, C<error>). Prints ids and results only, never request data. Exits 1 if any
request is an C<error>, otherwise 0; exits 2 on a Koha without the ILL supply drivers. Run it once
at a time.

The tool sets C<LIBRIS_SKIP_UPGRADE_MIGRATION> before it loads the plugin. Koha runs the plugin's
C<upgrade> from the constructor when a newer plugin version was installed; with the variable set
that upgrade still installs the supply tables but does not migrate. So upgrading the plugin
through this tool does not auto-migrate: only C<--confirm> does. The plugin's C<install> does not
migrate either: a fresh install on a site with leftover 1.x data needs this tool once.

=cut

use Modern::Perl;
use Koha::Script;
use Getopt::Long;
use Pod::Usage;

my ( $confirm, $verbose, $help ) = ( 0, 0, 0 );
GetOptions( 'confirm' => \$confirm, 'v|verbose' => \$verbose, 'h|help' => \$help ) or pod2usage(2);
pod2usage(1) if $help;

# Koha runs the plugin's upgrade from its constructor when a newer version was installed, and upgrade
# migrates: the flag keeps it from doing that before --confirm. Set before anything is constructed.
BEGIN { $ENV{LIBRIS_SKIP_UPGRADE_MIGRATION} = 1 }

unless ( eval { require Koha::ILL::Supply::Driver; 1 } ) {
    say STDERR 'This Koha has no ILL supply drivers (needs Koha 27.05): nothing to migrate to.';
    exit 2;
}
require Koha::Plugin::Com::OpenFifth::Libris;
require Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate;

my $plugin = Koha::Plugin::Com::OpenFifth::Libris->new( { enable_plugins => 1 } );
my $report = Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate->new( { plugin => $plugin } )->run( { dry_run => $confirm ? 0 : 1 } );

my %count;
foreach my $r (@$report) {
    $count{ $r->{result} }++;
    say join ' ', map { $_ // '' } @$r{qw( illrequest_id orderid result detail )} if $verbose;
}
say 'Totals: ' . ( %count ? join( ', ', map { "$_: $count{$_}" } sort keys %count ) : 'nothing to migrate' );
unless ($confirm) {
    say 'Dry run, nothing was changed. Use --confirm to migrate.';
    say 'The plugin version is already recorded, so the pending migration only happens with --confirm: a later upgrade will not do it.'
        if grep { /^would_/ } keys %count;
}
exit( $count{error} ? 1 : 0 );

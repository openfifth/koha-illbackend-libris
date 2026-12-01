#!/usr/bin/perl

=head1 NAME

migrate_from_bm_librisill.pl - Adopt items created by the bm_librisill plugin

=head1 SYNOPSIS

  perl migrate_from_bm_librisill.pl [--dry-run]

Run as the Koha user, e.g. C<koha-shell -c "perl migrate_from_bm_librisill.pl --dry-run" <instance>>,
with PERL5LIB including the plugins directory.

=head1 DESCRIPTION

Uses the configuration saved in the Libris plugin (import the bm_librisill
settings first, on the plugin's configuration page). See
C<Koha::Plugin::Com::OpenFifth::Libris::migrate_from_bm> and F<docs/migration.pod>.

=cut

use Modern::Perl;
use Koha::Script;
use Getopt::Long;
use Pod::Usage;
use Koha::Plugin::Com::OpenFifth::Libris;

my ( $dry_run, $help ) = ( 0, 0 );
GetOptions( 'dry-run|n' => \$dry_run, 'h|help' => \$help ) or pod2usage(2);
pod2usage(1) if $help;

my $config = Koha::Plugin::Com::OpenFifth::Libris::load_config();
my %count;
my @report = Koha::Plugin::Com::OpenFifth::Libris::migrate_from_bm( $config, { dry_run => $dry_run } );
say 'No bm_librisill items found (items of its item type with a Libris order number in the non-public note).'
    unless @report;
foreach my $r (@report) {
    $count{ $r->{result} }++;
    say "$r->{result}: order $r->{orderid}, item $r->{itemnumber}" . ( $r->{detail} ? " ($r->{detail})" : '' );
}
say join ', ', map { "$_: $count{$_}" } sort keys %count;
say "Dry run, nothing was changed." if $dry_run;
exit( $count{error} ? 1 : 0 );

#!/usr/bin/perl

# Copyright 2017 Magnus Enger Libriotech

=head1 NAME

get_data_from_libris.pl - Fetch updates from Libris (wrapper for the Import and Refresh processors)

=head1 SYNOPSIS

 sudo koha-shell -c "perl get_data_from_libris.pl -v --sigil Abc -m outgoing" koha

This script is a thin wrapper around the C<Import> and C<Refresh> processors,
kept for ad hoc runs. The regular way to run them is
F<process_ill_backend_wide_processors.pl> or the plugin's C<cronjob_nightly>,
see F<docs/cron.pod>.

=cut

use Koha::Script -cron;
use Try::Tiny;
my $script = Koha::Script->new({ script => $0 });
try {
    $script->lock_exec;
} catch {
    die "$0 is already running\n";
};

use Getopt::Long;
use Pod::Usage;
use DateTime;
use Modern::Perl;
use utf8;
binmode STDOUT, ":utf8";
$| = 1; # Don't buffer output

use Koha::Plugin::Com::OpenFifth::Libris::Processor::Import;
use Koha::Plugin::Com::OpenFifth::Libris::Processor::Refresh;

my ( $libris_sigil, $mode, $start_date, $end_date, $limit, $refresh, $refresh_all, $verbose, $debug, $test ) = get_options();

my %options = (
    verbose    => $verbose || $debug,
    debug      => $debug,
    dry_run    => $test,
    limit      => $limit,
);

if ( $refresh || $refresh_all ) {
    Koha::Plugin::Com::OpenFifth::Libris::Processor::Refresh->new->run( undef, { %options, all => $refresh_all } );
} else {
    Koha::Plugin::Com::OpenFifth::Libris::Processor::Import->new->run(
        undef,
        { %options, sigil => $libris_sigil, mode => $mode, start_date => $start_date, end_date => $end_date }
    );
}

=head1 OPTIONS

=over 4

=item B<--sigil>

Which of the sigils defined in the configfile should we fetch data for?

=item B<-m, --mode>

This script can fetch data from endpoints, specified by this parameter. Available
options are:

=over 4

=item * recent (default)

=item * incoming

=item * may_reserve

=item * notfullfilled

=item * delivered

=item * outgoing

=back

If no mode is specified, "recent" is the default.

If "outgoing" is specified, the default date range is from "yesterday" to "today". See --start_date
and --end_date for other options.

=item B<-s, --start_date>

First day to fetch outgoing requests for. Defaults to "yesterday". Only applicable if mode=outgoing.

=item B<-e, --end_date>

Most recent day to fetch outgoing requests for. Defaults to "today". Only applicable if mode=outgoing.

=item B<-l, --limit>

Only process the n first requests. Not implemented.

=item B<-r, --refresh>

Get fresh data for requests with certain statuses in the database. This should
catch requests that fall outside the --start_date and --end_date range.

=item B<-a, --refresh_all>

Get fresh data for all requests in the database.

=item B<-v --verbose>

More verbose output.

=item B<-d --debug>

Even more verbose output. Specifically, this option will cause all retreived data
from the API to be dumped.

=item B<-t --test>

Retrieve data, but do not try to save it.

=item B<-h, -?, --help>

Prints this help message and exits.

=back

=cut

sub get_options {

    my $dt = DateTime->now;

    # Options
    my $libris_sigil = '';
    my $mode         = 'recent';
    my $end_date     = $dt->ymd; # Today
    my $start_date   = $dt->subtract(days => 1)->ymd; # Yesterday
    my $limit        = '';
    my $refresh      = '';
    my $refresh_all  = '';
    my $verbose      = '';
    my $debug        = '';
    my $test         = '';
    my $help         = '';

    GetOptions (
        'sigil=s'        => \$libris_sigil,
        'm|mode=s'       => \$mode,
        's|start_date=s' => \$start_date,
        'e|end_date=s'   => \$end_date,
        'l|limit=i'      => \$limit,
        'r|refresh'      => \$refresh,
        'a|refresh_all'  => \$refresh_all,
        'v|verbose'      => \$verbose,
        'd|debug'        => \$debug,
        't|test'         => \$test,
        'h|?|help'       => \$help
    );

    pod2usage( -exitval => 0 ) if $help;

    if ( $refresh && $libris_sigil ) {
        pod2usage( -msg => "\n--refresh and --sigil can not be specified at the same time.\n", -exitval => 0 );
    }

    if ( !$refresh && !$libris_sigil ) {
        pod2usage( -msg => "\nIf you are not doing a --refresh, you must specify --mode and --sigil.\n", -exitval => 0 );
    }

    # Make sure mode has a valid value
    my %mode_ok = (
        'recent' => 1,
        'incoming' => 1,
        'may_reserve' => 1,
        'notfullfilled' => 1,
        'delivered' => 1,
        'outgoing' => 1,
    );
    # FIXME Point out that the mode was invalid
    pod2usage( -exitval => 0 ) unless $mode_ok{ $mode };

    return ( $libris_sigil, $mode, $start_date, $end_date, $limit, $refresh, $refresh_all, $verbose, $debug, $test );

}

=head1 AUTHOR

Magnus Enger, <magnus [at] libriotech.no>

=head1 LICENSE

 This program is free software: you can redistribute it and/or modify
 it under the terms of the GNU General Public License as published by
 the Free Software Foundation, either version 3 of the License, or
 (at your option) any later version.
 This program is distributed in the hope that it will be useful,
 but WITHOUT ANY WARRANTY; without even the implied warranty of
 MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 GNU General Public License for more details.
 You should have received a copy of the GNU General Public License
 along with this program.  If not, see <http://www.gnu.org/licenses/>.

=cut

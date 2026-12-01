#!/usr/bin/perl

=head1 NAME

reminder_notice.pl - Send reminders about received ILL requests (wrapper for the Reminders processor)

=cut

use Koha::Script -cron;
use Modern::Perl;
use Getopt::Long;
use Pod::Usage;
use DateTime;
use utf8;
binmode( STDOUT, ":encoding(UTF-8)" );
$| = 1; # Don't buffer output

use Koha::Plugin::Com::OpenFifth::Libris::Processor::Reminders;

my ($skip_issues_check, $verbose) = get_options();

Koha::Plugin::Com::OpenFifth::Libris::Processor::Reminders->new->run(
    undef,
    { skip_issues_check => $skip_issues_check, verbose => $verbose }
);

=head1 OPTIONS

=over 4

=item B<--skip-issues-check>

When given, the script does not check issues table for patron's checkouts. It is
not necessary to query issues if this script is executed after
cron/circstatus2illstatus.pl

=item B<-v, --verbose>

Adds verbosity.

=item B<-h, -?, --help>

Prints this help message and exits.

=back

=cut

sub get_options {

    my $dt = DateTime->now;

    # Options
    my $help               = '';
    my $skip_issues_check;
    my $verbose;

    GetOptions (
        'h|?|help'          => \$help,
        'skip-issues-check' => \$skip_issues_check,
        'v|verbose'         => \$verbose,
    );

    pod2usage( -exitval => 0 ) if $help;

    return ( $skip_issues_check, $verbose );
}

=head1 AUTHOR

Lari Taskula, <lari.taskula [at] hypernova.fi>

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

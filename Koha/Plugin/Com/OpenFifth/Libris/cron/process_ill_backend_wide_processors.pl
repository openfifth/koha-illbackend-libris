#!/usr/bin/perl

# This file is part of Koha.
#
# Koha is free software; you can redistribute it and/or modify it under the
# terms of the GNU General Public License as published by the Free Software
# Foundation; either version 3 of the License, or (at your option) any later
# version.
#
# Koha is distributed in the hope that it will be useful, but WITHOUT ANY
# WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR
# A PARTICULAR PURPOSE.  See the GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License along
# with Koha; if not, write to the Free Software Foundation, Inc.,
# 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.

=head1 NAME

process_ill_backend_wide_processors.pl - Run the Libris backend-wide processors

=head1 SYNOPSIS

  process_ill_backend_wide_processors.pl --backend Libris --processor Import -o mode=outgoing -o sigil=Abc
  process_ill_backend_wide_processors.pl --backend Libris --processor Refresh
  process_ill_backend_wide_processors.pl --backend Libris --processor CircStatus
  process_ill_backend_wide_processors.pl --backend Libris --processor Reminders

=head1 OPTIONS

=over 4

=item B<--backend>

Name of the backend. Required (use C<Libris>).

=item B<--processor>

Name of the processor to run: Import, Refresh, CircStatus or Reminders. If
omitted, all of them are run in that order.

=item B<-o, --option key=value>

An option for the processor, can be repeated. See the processor documentation:
Import takes C<sigil>, C<mode>, C<start_date> and C<end_date>; Refresh takes
C<all>, C<limit> and C<sleep>; Reminders takes C<skip_issues_check>.

=item B<--dry-run>

Do not save anything.

=item B<-v, --verbose>

Print what is done.

=item B<--debug>

Print more.

=item B<-h, --help>

=back

Only one instance of a given processor runs at a time (a lock file in the
C<lockdir> of koha-conf.xml).

=cut

use Modern::Perl;
use utf8;
binmode STDOUT, ":utf8";
$| = 1;

use Getopt::Long qw( GetOptions );
use Pod::Usage   qw( pod2usage );
use Try::Tiny;

use Koha::Script -cron;
use Koha::ILL::Request;

my ( $backend, $processor, $dry_run, $verbose, $debug, $help ) = ( '', '', 0, 0, 0, 0 );
my %opt;
GetOptions(
    'backend=s'     => \$backend,
    'processor=s'   => \$processor,
    'o|option=s%'   => \%opt,
    'dry-run'       => \$dry_run,
    'v|verbose'     => \$verbose,
    'debug'         => \$debug,
    'h|help'        => \$help,
) or pod2usage(2);
pod2usage(1) if $help;
pod2usage( -msg => "--backend is required\n", -exitval => 2 ) unless $backend;

my $loaded = Koha::ILL::Request->new->load_backend($backend);
my $plugin = $loaded->{_my_backend};
my @available = @{ $plugin->{backend_wide_processors} || [] };
die "Backend $backend has no backend-wide processors\n" unless @available;

my @run = $processor ? grep { $_->{name} eq $processor } @available : @available;
die "Processor '$processor' not found in backend $backend\n" unless @run;

$ENV{LIBRIS_DEBUG} = 1 if $debug;

my $options = { %opt, dry_run => $dry_run, verbose => $verbose || $debug, debug => $debug };

foreach my $p (@run) {
    my $script = Koha::Script->new( { script => $0, lock_name => "libris_$p->{name}" } );
    try {
        $script->lock_exec;
    } catch {
        die "Processor $p->{name} is already running\n";
    };
    say "Running processor $p->{name}" if $options->{verbose};
    $p->run( undef, $options );
}

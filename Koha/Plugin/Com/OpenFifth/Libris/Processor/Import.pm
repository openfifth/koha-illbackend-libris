package Koha::Plugin::Com::OpenFifth::Libris::Processor::Import;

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

use Modern::Perl;
use utf8;
use DateTime;

use Koha::Plugin::Com::OpenFifth::Libris;
use parent qw(Koha::Plugin::Com::OpenFifth::Libris::Processor::Base);

=head1 NAME

Koha::Plugin::Com::OpenFifth::Libris::Processor::Import - Fetch requests from Libris

=head1 DESCRIPTION

Fetches requests of one mode (C<recent>, C<incoming>, C<may_reserve>,
C<notfullfilled>, C<delivered> or C<outgoing>) for each configured sigil and
creates or updates the corresponding Koha ILL requests.

Options: C<sigil> (default: all configured), C<mode> (default: C<outgoing>),
C<start_date> and C<end_date> (C<outgoing> only; default yesterday and today).

=cut

my %MODE_OK = map { $_ => 1 } qw( recent incoming may_reserve notfullfilled delivered outgoing );

sub new {
    my ($class) = @_;
    return $class->SUPER::new('Import');
}

sub known_options { return qw( sigil mode start_date end_date limit ) }

sub run {
    my ( $self, $update, $options ) = @_;
    $options ||= {};

    my $mode = $options->{mode} || 'outgoing';
    die "Unknown mode '$mode'\n" unless $MODE_OK{$mode};

    my $config = Koha::Plugin::Com::OpenFifth::Libris::load_config();
    my @sigils = $options->{sigil} ? ( $options->{sigil} ) : sort keys %{ $config->{libraries} || {} };
    die "No sigils configured\n" unless @sigils;

    my $dt         = DateTime->now;
    my $end_date   = $options->{end_date}   || $dt->ymd;
    my $start_date = $options->{start_date} || $dt->clone->subtract( days => 1 )->ymd;

    # A problem with one sigil (a wrong key, Libris being unreachable) must not stop the others
    my @errors;
    foreach my $sigil (@sigils) {
        say "Sigil $sigil, mode $mode" if $options->{verbose};
        my $ok = eval {
            my $ill_config = $self->config_for_sigil( $sigil, $config );
            my $data;
            if ( $mode eq 'outgoing' ) {
                my $query = "start_date=$start_date&end_date=$end_date";
                say $query if $options->{verbose};
                $data = Koha::Plugin::Com::OpenFifth::Libris::get_data_by_mode( $ill_config, $mode, $query );
            } else {
                $data = Koha::Plugin::Com::OpenFifth::Libris::get_data_by_mode( $ill_config, $mode );
            }
            say "Found " . ( $data->{'count'} // 0 ) . " requests" if $options->{verbose};
            $self->process_requests( $ill_config, $data, { %$options, mode => $mode } );
            1;
        };
        next if $ok;
        my $error = $@;
        $error =~ s/\s+\z//;
        warn "Sigil $sigil, mode $mode: $error\n";
        push @errors, "sigil $sigil: $error";
    }
    die "Import ($mode) failed for "
        . scalar(@errors) . " of "
        . scalar(@sigils)
        . " sigils:\n"
        . join( "\n", @errors ) . "\n"
        if @errors;
    return;
}

1;

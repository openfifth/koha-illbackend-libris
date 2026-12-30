package Koha::Plugin::Com::OpenFifth::Libris::Processor::Refresh;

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

use Koha::Plugin::Com::OpenFifth::Libris;
use parent qw(Koha::Plugin::Com::OpenFifth::Libris::Processor::Base);

=head1 NAME

Koha::Plugin::Com::OpenFifth::Libris::Processor::Refresh - Refresh requests we already track

=head1 DESCRIPTION

Fetches fresh data from Libris for requests that are already in Koha and
updates them. By default only requests that can still change at the Libris end
(IN_LAST, IN_KANRES and IN_UTEL); with C<all> every Libris request. The sigil
used for each request is the one stored on it (C<requesting_library>).

Options: C<all>, C<limit> (stop after this many requests), C<sleep> (seconds
between Libris calls, default 5).

=cut

sub new {
    my ($class) = @_;
    return $class->SUPER::new('Refresh');
}

sub known_options { return qw( all limit sleep ) }

sub run {
    my ( $self, $update, $options ) = @_;
    $options ||= {};
    my $sleep = defined $options->{sleep} ? $options->{sleep} : 5;

    my $config = Koha::Plugin::Com::OpenFifth::Libris::load_config();
    my $old_requests =
        $options->{all}
        ? Koha::ILL::Requests->search( { backend => 'Libris' } )
        : Koha::ILL::Requests->search( { backend => 'Libris', status => [ 'IN_LAST', 'IN_KANRES', 'IN_UTEL' ] } );

    my $count = 0;
    my @errors;
    while ( my $req = $old_requests->next ) {
        next unless $req->orderid;
        next if ( $req->status // '' ) eq 'OUT_MIGRATED';    # a supply request now (set by 2.0): leave it alone
        say "Going to refresh request with illrequest_id=", $req->illrequest_id if $options->{verbose};

        # The sigil of the library that placed the request is stored as the
        # ILL request attribute "requesting_library"
        my $attr = $req->extended_attributes->find( { type => 'requesting_library' } );
        unless ($attr) {
            warn "Request "
                . $req->illrequest_id
                . " (order "
                . $req->orderid
                . ") has no requesting_library attribute, so it can not be refreshed\n";
            next;
        }
        my $ok = eval {
            my $ill_config  = $self->config_for_sigil( $attr->value, $config );
            my $req_data    = Koha::Plugin::Com::OpenFifth::Libris::get_request_data( $ill_config, $req->orderid );
            my ($direction) = $req->status =~ /^(IN|OUT)_/;
            $self->process_requests(
                $ill_config, $req_data,
                { %$options, ( $direction ? ( direction => $direction ) : () ) }
            );
            1;
        };
        if ( !$ok ) {
            my $error = $@;
            $error =~ s/\s+\z//;
            warn "Request " . $req->illrequest_id . " (order " . $req->orderid . "): $error\n";
            push @errors, "order " . $req->orderid . ": $error";
        }
        $count++;
        last         if $options->{limit} && $options->{limit} == $count;
        sleep $sleep if $sleep;
    }
    say "Refreshed $count requests" if $options->{verbose};
    die scalar(@errors) . " of $count requests could not be refreshed:\n" . join( "\n", @errors ) . "\n" if @errors;
    return;
}

1;

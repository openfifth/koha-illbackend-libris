package Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver;

# Copyright OpenFifth 2026
#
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
# You should have received a copy of the GNU General Public License along with
# Koha; if not, see <https://www.gnu.org/licenses>.

use Modern::Perl;
use utf8;

use base 'Koha::ILL::Supply::Driver';

use Koha::Plugin::Com::OpenFifth::Libris::Supply::Store;
use Koha::Plugin::Com::OpenFifth::Libris::Supply::Client;
use Koha::ILL::Supply::Event;
use Koha::ILL::Supply::Partner;
use Koha::ILL::Supply::Partners;
use Koha::ILL::Supply::Requests;
use Koha::Logger;
use Try::Tiny;

my %STATUS_MAP = (
    UTEL   => 'requested',
    REM    => 'requested',
    LAST   => 'requested',
    RES    => 'requested',
    KANRES => 'conditional',
    RESAD  => 'accepted',
    LEV    => 'shipped',
    NEG    => 'unfilled',
    MAK    => 'cancelled',
    AVBEST => undef,
    EJAVB  => undef,
    AVSL   => undef,
);

my %STATUS_LABEL = (
    UTEL   => 'Uteliggande',
    REM    => 'Remitterad',
    LAST   => 'Läst',
    RES    => 'Reservation',
    KANRES => 'Kan reserveras',
    RESAD  => 'Reserverad',
    LEV    => 'Levererad',
    NEG    => 'Negativt svar',
    MAK    => 'Makulerad',
    AVBEST => 'Avbeställd',
    EJAVB  => 'Ej avbeställd!',
    AVSL   => 'Avslutad',
);

=encoding utf8

=head1 NAME

Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver - The Libris ILL supply driver

=head1 SYNOPSIS

  my $driver = Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver->new( { plugin => $plugin } );

=head1 DESCRIPTION

Lets this library act as a supplier in Libris through the Koha ILL supply
framework. Constructing the driver is cheap: the plugin configuration (which
holds the encrypted API keys) is only loaded by L</config>, when something
needs it.

=head1 METHODS

=head2 new

  my $driver = ...->new( { plugin => $plugin } );

=cut

sub new {
    my ( $class, $args ) = @_;
    my $plugin = $args->{plugin} or die "Supply::Driver->new needs a plugin\n";
    return bless { plugin => $plugin }, $class;
}

=head2 name

C<Libris>.

=cut

sub name { return 'Libris' }

=head2 label

C<Libris fjärrlån>.

=cut

sub label { return 'Libris fjärrlån' }

=head2 capabilities

Pull only: Libris is polled, nothing is pushed to us, and no holds are created.

=cut

sub capabilities {
    return { push => 0, pull => 1, sync => 0, creates_holds => 0 };
}

=head2 poll_scope

C<driver>: one poll covers every sigil in the configuration.

=cut

sub poll_scope { return 'driver' }

=head2 partner_fields

Empty: sigils and keys come from the plugin configuration, not from partners.

=cut

sub partner_fields { return [] }

=head2 status_map

Libris status code (see C<translate_status>) to normalised status. C<AVBEST>,
C<EJAVB> and C<AVSL> are present with an undef value: they are stored as the
native status and move nothing.

=cut

sub status_map { return {%STATUS_MAP} }

=head2 status_label

  my $label = $driver->status_label('LAST');    # 'Läst'

The Swedish name of a Libris status code; an unknown code is returned as it is.

=cut

sub status_label {
    my ( $self, $code ) = @_;
    return $STATUS_LABEL{ $code // '' } // $code;
}

=head2 config

The plugin configuration (API keys decrypted), loaded on first use.

=cut

sub config {
    my ($self) = @_;
    return $self->{config} //= $self->{plugin}->get_config;
}

=head2 store

The L<Koha::Plugin::Com::OpenFifth::Libris::Supply::Store>, built on first use.

=cut

sub store {
    my ($self) = @_;
    return $self->{store} //=
        Koha::Plugin::Com::OpenFifth::Libris::Supply::Store->new( { plugin => $self->{plugin} } );
}

=head2 client

The L<Koha::Plugin::Com::OpenFifth::Libris::Supply::Client>, built on first use
from the configuration.

=cut

sub client {
    my ($self) = @_;
    return $self->{client} //=
        Koha::Plugin::Com::OpenFifth::Libris::Supply::Client->new( { config => $self->config } );
}

=head2 partner_for

  my $partner = $driver->partner_for( { sigil => 'Tst', library_code => 'Zzz', patron => $patron_or_undef } );

The L<Koha::ILL::Supply::Partner> of driver C<Libris> whose C<external_id> is the
Libris code of the lending library, created when it is missing. A new partner takes
its patron from C<patron> when given, otherwise from
C<upsert_receiving_library> (a lookup at Libris as C<sigil>, with the key of that
sigil from the configuration), and is named after the surname of that patron. Dies,
creating nothing, when the library cannot be resolved.

=cut

sub partner_for {
    my ( $self, $args ) = @_;
    my ( $sigil, $code, $patron, $lf ) = @$args{qw( sigil library_code patron lf_number )};
    die "partner_for needs a sigil and a library_code\n" unless length( $sigil // '' ) && length( $code // '' );
    my $who = "Libris $sigil" . ( length( $lf // '' ) ? "/$lf" : '' );

    my $partner = $self->_find_partner($code);
    return $partner if $partner;

    unless ($patron) {
        require Koha::Plugin::Com::OpenFifth::Libris;
        my $config = $self->config;
        my $key    = ( $config->{libraries} || {} )->{$sigil}{libris_key};
        $patron = eval {
            Koha::Plugin::Com::OpenFifth::Libris::upsert_receiving_library(
                { %$config, libris_sigil => $sigil, libris_key => $key }, $code );
        };
        die "$who: library $code could not be resolved: " . $self->clean_error($@) . "\n" if $@;
    }
    die "$who: library $code could not be resolved\n" unless $patron;

    my $name = substr( $patron->surname // $code, 0, 80 );
    $partner = eval {
        Koha::ILL::Supply::Partner->new(
            { driver => 'Libris', external_id => $code, borrowernumber => $patron->borrowernumber, name => $name } )->store;
    };
    my $error = $@;

    # lost a race on the unique key: the winner's partner is ours too. Anything else is the cause.
    return $partner // $self->_find_partner($code) // die "$who: partner $code could not be created: " . $self->clean_error($error) . "\n";
}

sub _find_partner {
    my ( $self, $code ) = @_;
    return Koha::ILL::Supply::Partners->search( { driver => 'Libris', external_id => $code } )->next;
}

=head2 clean_error

  my $text = $driver->clean_error($@);

An exception as one line of text without any API key of the configuration, safe to log or
to put in a message.

=cut

sub clean_error {
    my ( $self, $error ) = @_;
    require Koha::Plugin::Com::OpenFifth::Libris;
    my $text = Koha::Plugin::Com::OpenFifth::Libris::clean_error( $error // '' );
    $text =~ s/\s+/ /g;
    my $config = $self->config;
    my @keys   = grep { length } ( $config->{libris_key} // '', map { $_->{libris_key} // '' } values %{ $config->{libraries} || {} } );
    for my $key ( sort { length $b <=> length $a } @keys ) { $text =~ s/\Q$key\E/***/g }
    return $text;
}

=head2 events_for_request

  my $events = $driver->events_for_request(
      { sigil => 'Tst', data => \%libris_request, partner => $partner_or_undef,
        biblio_id => $id_or_undef, legacy_illrequest_id => $id_or_undef } );

The L<Koha::ILL::Supply::Event>s (an arrayref, possibly empty) that bring the Koha
request in line with a Libris request, to be handed to
C<< Koha::ILL::Supply->process_event >>. Every event carries this driver and a stored
partner.

The plugin keeps its own copy of the Libris request (L</store>) and that is updated
first. What to emit is decided by comparing Libris with the Koha request, not with the
copy, so an event that was lost (or never processed) is emitted again by the next call
and a request that is up to date emits nothing:

=over 4

=item * no request yet: C<received> (C<driver_status> C<UTEL> or C<REM>, whichever Libris
reports, otherwise C<UTEL>) and, when Libris reports something else, a C<status_changed>
after it;

=item * a request: a C<status_changed> when the native status differs, when Libris has
cancelled (C<AVBEST>) and the request has no pending cancel, or when Libris withdrew or
completed a cancel (C<EJAVB>, C<MAK>) and the request still has a pending action.
C<AVBEST> sets C<pending_action> to C<cancel>; C<EJAVB> and C<MAK> clear it.

=back

C<biblio_id> is the record of the request; without it a C<bib_id> that is not a
C<BIB> placeholder is looked up. Returns C<[]>, writing nothing, for a request the plugin
has anonymised. Dies on a request that cannot be used (an unknown status, no
C<lf_number>, no lending library, a library that cannot be resolved); the message
names the request by sigil and C<lf_number> only. The caller isolates such failures.

=cut

sub events_for_request {
    my ( $self, $args ) = @_;
    my ( $sigil, $data ) = @$args{qw( sigil data )};
    require Koha::Plugin::Com::OpenFifth::Libris;

    my $lf = $data->{lf_number};
    die "Libris request without sigil or lf_number\n" unless length( $sigil // '' ) && length( $lf // '' );
    my $who = "Libris $sigil/$lf";

    my $code = Koha::Plugin::Com::OpenFifth::Libris::translate_status( $data->{status} );
    die "$who: unknown status\n" unless defined $code;

    my $library_code = ( $data->{receiving_library} || {} )->{library_code};
    die "$who: no receiving library\n" unless $args->{partner} || length( $library_code // '' );

    my $store = $self->store;
    my $row   = $store->find( { sigil => $sigil, lf_number => "$lf" } );
    return [] if $row && $row->{anonymised_on};

    # everything that can die without leaving anything behind comes before the partner is created
    my $partner = $args->{partner} || ( length( $library_code // '' ) ? $self->_find_partner($library_code) : undef );
    my $request = $partner
        ? Koha::ILL::Supply::Requests->search( { driver => 'Libris', ill_supply_partner_id => $partner->id, external_id => "$lf" } )->next
        : undef;

    my $biblio_id = $args->{biblio_id};
    my $bib_id    = $data->{bib_id};
    if ( !$request && !defined $biblio_id && length( $bib_id // '' ) && $bib_id !~ /^BIB/i ) {
        $biblio_id = Koha::Plugin::Com::OpenFifth::Libris::recordid2biblionumber( $bib_id, $self->config );
    }

    $partner ||= $self->partner_for( { sigil => $sigil, library_code => $library_code, patron => undef, lf_number => $lf } );
    $row = $store->upsert(
        { sigil => $sigil, lf_number => "$lf", data => $data, legacy_illrequest_id => $args->{legacy_illrequest_id} } );
    $store->link( $row->{id}, $request->id ) if $request && !$row->{ill_supply_request_id};

    my %event = ( partner => $partner, driver => $self );
    my @events;

    unless ($request) {
        push @events, Koha::ILL::Supply::Event->new(
            {
                %event,
                type    => 'received',
                payload => {
                    external_id        => "$lf",
                    supplier_reference => $data->{request_id},
                    service_type       => ( ( $data->{media_type} // '' ) eq 'Kopia' ? 'Copy' : 'Loan' ),
                    driver_status      => ( $code eq 'UTEL' || $code eq 'REM' ) ? $code : 'UTEL',
                    biblio_id          => $biblio_id,
                },
            }
        );
        return \@events if $code eq 'UTEL' || $code eq 'REM';
    }
    else {
        my $pending = $request->pending_action;
        my $changed =
               ( $request->driver_status // '' ) ne $code
            || ( $code eq 'AVBEST'                   && ( $pending // '' ) ne 'cancel' )
            || ( ( $code eq 'EJAVB' || $code eq 'MAK' ) && defined $pending );
        return [] unless $changed;
    }

    my %payload = ( external_id => "$lf", driver_status => $code );
    $payload{pending_action} = 'cancel' if $code eq 'AVBEST';
    $payload{pending_action} = undef    if $code eq 'EJAVB' || $code eq 'MAK';
    push @events, Koha::ILL::Supply::Event->new( { %event, type => 'status_changed', payload => \%payload } );

    return \@events;
}

=head2 poll_modes

  my $modes = $driver->poll_modes;    # [ 'recent', 'incoming', ... ]

The Libris modes a poll reads, as an arrayref: the C<cron_modes> of the configuration
without C<outgoing> (that one belongs to the nightly import). When nothing is left,
which is the default, all of C<recent incoming may_reserve notfullfilled delivered>.

=cut

sub poll_modes {
    my ($self) = @_;
    my @modes = grep { $_ ne 'outgoing' } @{ $self->config->{cron_modes} || [] };
    return [@modes] if @modes;
    return [qw( recent incoming may_reserve notfullfilled delivered )];
}

=head2 poll

  my $events = $driver->poll( { partner => undef } );

Reads every mode of L</poll_modes> for every sigil of the configuration (sorted) and
returns the L<Koha::ILL::Supply::Event>s of L</events_for_request> as an arrayref. Called
once for the whole driver and outside any transaction (C<poll_scope> is C<driver>), so
it decides what to emit by comparing Libris with the Koha requests: an event whose
processing failed is emitted again by the next poll, and nothing is emitted for a
request that is up to date.

A request that several modes of one sigil list is handled once, using the entry with
the greater C<last_modified> (the first one on a tie). Each mode read of a sigil, and each request, is isolated: a failure is logged with
the sigil and mode, or the C<lf_number> and the cleaned error (never the API key, never request or
end-user data) and skipped. Dies only when there is no configuration at all. Never
changes anything at Libris.

=cut

sub poll {
    my ( $self, $args ) = @_;

    my $config = $self->config;
    my @sigils = sort keys %{ ( ref $config eq 'HASH' ? $config->{libraries} : undef ) || {} };
    die "Libris is not configured: no library (sigil) with an API key\n" unless @sigils;

    my $logger = Koha::Logger->get;
    my $modes  = $self->poll_modes;
    my @events;

    foreach my $sigil (@sigils) {
        my ( %best, @order );
        foreach my $mode (@$modes) {
            try {
                my $answer = $self->client->requests( $sigil, $mode );
                die "unexpected answer\n" unless ref $answer eq 'HASH';
                foreach my $data ( @{ $answer->{ill_requests} || [] } ) {
                    my $lf = ref $data eq 'HASH' ? $data->{lf_number} : undef;
                    $lf = "$lf" if defined $lf;
                    my $key = $lf // '';
                    if ( !exists $best{$key} ) {
                        push @order, $key;
                        $best{$key} = $data;
                    }

                    # the same request in two modes: the newer snapshot wins, a tie keeps the first
                    elsif ( defined $lf && ( $data->{last_modified} // '' ) gt ( $best{$key}{last_modified} // '' ) ) {
                        $best{$key} = $data;
                    }
                }
            } catch {
                $logger->error( "Libris poll: $sigil/$mode failed: " . $self->clean_error($_) );
            };
        }

        foreach my $key (@order) {
            my $data = $best{$key};
            try {
                push @events, @{ $self->events_for_request( { sigil => $sigil, data => $data } ) };
            } catch {
                $logger->error( "Libris poll: $sigil/" . ( length $key ? $key : '?' ) . ' skipped: ' . $self->clean_error($_) );
            };
        }
    }

    return \@events;
}

=head2 request_metadata

  my $meta = $driver->request_metadata($request);

Bibliographic details of a Koha::ILL::Supply::Request for display:
C<title>, C<author>, C<publisher> (the Libris imprint) and C<publication_date>
(the Libris year), only those that have a value. Never anything about the end
user. An empty hashref when the plugin holds no copy of the request.

Looking the row up goes through L<Koha::Plugin::Com::OpenFifth::Libris::Supply::Store/find_for_request>,
which links a stored row that is not yet linked to the request (matched on
C<external_id>) as a side effect.

=cut

sub request_metadata {
    my ( $self, $request ) = @_;
    my $row = $self->store->find_for_request($request) or return {};
    my $p   = $row->{payload} || {};
    my %map = ( title => 'title', author => 'author', publisher => 'imprint', publication_date => 'year' );
    return { map { ( defined $p->{ $map{$_} } && length $p->{ $map{$_} } ) ? ( $_ => $p->{ $map{$_} } ) : () } keys %map };
}

1;

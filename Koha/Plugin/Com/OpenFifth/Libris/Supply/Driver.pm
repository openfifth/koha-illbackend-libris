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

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
use Koha::ILL::Supply;
use Koha::ILL::Supply::Event;
use Koha::ILL::Supply::Partner;
use Koha::ILL::Supply::Partners;
use Koha::ILL::Supply::Requests;
use Koha::ILL::Supply::Status;
use Koha::ILL::Requests;
use Koha::Items;
use C4::Biblio qw( DelBiblio );
use C4::Context;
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
Nothing is compared, emitted or stored when the C<last_modified> of C<data> is older
than the one of the copy (compared as strings, the format is fixed): a staff action
has been answered by Libris since that snapshot was fetched.

=back

C<biblio_id> is the record of the request; without it a C<bib_id> that is not a
C<BIB> placeholder is looked up. Returns C<[]>, writing nothing, for a request the plugin
has anonymised: the row for the sigil and C<lf_number>, any row of the request
it belongs to (it may be listed under several sigils), or a request whose
C<driver_status> is C<AVSL> (closed; its rows are anonymised again if any came back).
The same holds, with a line in the log at info (sigil and C<lf_number>), for an order
that has no Koha request and that the legacy backend closed: an ILL request of backend
C<Libris> with that C<orderid> whose status is C<OUT_AVSL>, or C<OUT_MIGRATED> when it
belongs to the anonymous patron. Libris goes on listing such an order (C<recent>,
C<delivered>) after 1.x closed and anonymised it; no partner is created for it either.
Dies on a request that cannot be used (an unknown status, no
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

    # A closed request stays closed: no row of it is written again, under any sigil. AVSL is
    # ours alone (translate_status never returns it), so it marks a closed request even when
    # no row says so; a row that has come back (a racing poll, a reinstalled table) is cleaned.
    if ( $request && ( ( $request->driver_status // '' ) eq 'AVSL' || $store->anonymised_for_request( $request->id ) ) ) {
        $store->anonymise_for_request($request);
        return [];
    }

    # A request that was closed before it ever became a supply request stays closed too:
    # Libris goes on listing it, and a fresh request would store the end user again.
    if ( !$request && $self->_closed_in_legacy($lf) ) {
        Koha::Logger->get->info("Libris supply: $sigil/$lf was closed as an ILL request and is left alone");
        return [];
    }

    # A snapshot older than the copy we hold (a staff action answered by Libris after this
    # list was fetched) says nothing new: comparing it would undo the action for one cycle.
    my ( $seen, $held ) = ( $data->{last_modified} // '', ( $row || {} )->{last_modified} // '' );
    return [] if $request && length $seen && length $held && $seen lt $held;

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

# True when the legacy backend holds a closed copy of the order: an ILL request of backend
# Libris with this orderid that is OUT_AVSL (closed, and anonymised, by 1.x), or that is
# OUT_MIGRATED and belongs to the anonymous patron (the migration or Close anonymised it; an
# open request is never migrated for that patron).
sub _closed_in_legacy {
    my ( $self, $lf ) = @_;
    my @closed = ( { status => 'OUT_AVSL' } );
    my $anon = C4::Context->preference('AnonymousPatron');
    push @closed, { status => 'OUT_MIGRATED', borrowernumber => $anon } if $anon;
    return Koha::ILL::Requests->search( { backend => 'Libris', orderid => "$lf", -or => \@closed } )->count ? 1 : 0;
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
once for the whole driver and outside any transaction (C<poll_scope> is C<driver>),
except under the outer transaction of the cron script: F<misc/cronjobs/ill_supply_poll.pl>
wraps the whole C<poll_all>, this poll included, in one transaction and rolls it back
without C<--confirm>, so what the poll writes itself (the plugin's table, partners,
patrons) is kept by a direct C<< Koha::ILL::Supply->poll_all >> and by C<--confirm>, and
undone by a dry run of the script. It decides what to emit by comparing Libris with the
Koha requests: an event whose processing failed is emitted again by the next poll, and
nothing is emitted for a request that is up to date.

A request that several modes of one sigil list is handled once, using the entry with
the greater C<last_modified> (the first one on a tie). Each mode read of a sigil, and each request, is isolated: a failure is logged with
the sigil and mode, or the C<lf_number> and the cleaned error (never the API key, never request or
end-user data) and skipped. Dies when there is no configuration at all, and, after
trying them all, when every mode read of every sigil failed (C<Libris: every request
list failed>, no sigil and no key in it: Libris is down or no key is accepted), so the
core records one failure and the cron script exits non-zero. A partial failure is only
logged. Never changes anything at Libris.

=cut

sub poll {
    my ( $self, $args ) = @_;

    my $config = $self->config;
    my @sigils = sort keys %{ ( ref $config eq 'HASH' ? $config->{libraries} : undef ) || {} };
    die "Libris is not configured: no library (sigil) with an API key\n" unless @sigils;

    my $logger = Koha::Logger->get;
    my $modes  = $self->poll_modes;
    my @events;
    my ( $reads, $failed ) = ( 0, 0 );

    foreach my $sigil (@sigils) {
        my ( %best, @order );
        foreach my $mode (@$modes) {
            $reads++;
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
                $failed++;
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

    # not one list could be read: Libris is down or no key works. Each read is in the log.
    die "Libris: every request list failed\n" if $reads && $failed == $reads;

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

my @RESPONSES = (
    [ 1 => 'Utlånad' ],            [ 2 => 'Förkommen' ],        [ 3 => 'Utlånas ej' ],
    [ 4 => 'Finns ej' ],           [ 5 => 'F n ej tillgänglig' ], [ 6 => 'Ej anländ' ],
    [ 7 => 'Reserverad för er' ],  [ 8 => 'Övrigt' ],           [ 9 => 'Levererad' ],
);

my %LIFECYCLE = map { $_ => 1 } qw( hold_created hold_waiting hold_waiting_reverted hold_cancelled checkout loan_completed );

=head2 available_actions

  my $actions = $driver->available_actions($request);

The staff actions offered for a request, by its Libris status (C<driver_status>):
C<Read> (C<Läst>) for C<UTEL> and C<REM>; C<Respond> (C<Svara>, with the answer to
send) for C<UTEL>, C<REM>, C<LAST>, C<KANRES> and C<RES>; and C<Close> (C<Avsluta>,
which also removes the end user's personal data) for every status the driver knows
(the keys of L</status_map>) except C<AVSL>, as the legacy backend offered it: the end
user's data must be removable whatever state Libris left the request in.
Nothing is offered once the request is C<AVSL> or when the status is unknown. No
action declares a C<status>: the new status comes from the Libris answer, or from
L</_close>.

=cut

sub available_actions {
    my ( $self, $request ) = @_;
    my $native = $request->driver_status // '';
    return [] if $native eq 'AVSL';

    my %base = (
        UTEL   => [qw( Read Respond )],
        REM    => [qw( Read Respond )],
        LAST   => [qw( Respond )],
        KANRES => [qw( Respond )],
        RES    => [qw( Respond )],
    );
    return [] unless exists $STATUS_MAP{$native};

    my @ids = ( @{ $base{$native} || [] }, 'Close' );

    my %declaration = (
        Read    => { id => 'Read', label => 'Läst', fields => [], description => 'Markerar ärendet som läst hos Libris.' },
        Respond => {
            id          => 'Respond',
            label       => 'Svara',
            description => 'Skickar ditt svar till Libris.',
            fields      => [
                {
                    name     => 'response_id',
                    type     => 'select',
                    label    => 'Svar',
                    required => 1,
                    options  => [ map { { value => $_->[0], label => $_->[1] } } @RESPONSES ],
                },
                { name => 'added_response', type => 'text',    label => 'Kommentar',      required => 0 },
                { name => 'may_reserve',    type => 'boolean', label => 'Kan reserveras', required => 0 },
            ],
        },
        Close => {
            id          => 'Close',
            label       => 'Avsluta',
            style       => 'danger',
            fields      => [],
            description => 'Avslutar ärendet och tar bort låntagarens personuppgifter. Kan inte ångras.',
        },
    );
    return [ map { $declaration{$_} } @ids ];
}

=head2 send_update

  my $ok = $driver->send_update( $request, { action => 'Read', payload => {} } );

Called by C<< Koha::ILL::Supply->perform_action >> inside the action's transaction.
C<Read> tells Libris the request is read (the store row, see
L<Koha::Plugin::Com::OpenFifth::Libris::Supply::Store/find_for_request>, gives the
sigil to act as and the order), records the new C<last_modified> and applies the
status of the answer (C<LAST> when it has none) through C<_apply_native_status>.
Dies when the plugin holds no copy of the request or Libris refuses; the core then
rolls the action back. The hold and loan notices of the core (C<hold_created>,
C<hold_waiting>, C<hold_waiting_reverted>, C<hold_cancelled>, C<checkout>,
C<loan_completed>) change nothing at Libris: they are logged and acknowledged. Any
other action returns 0.

C<Respond> (C<response_id> 1 to 9, an optional C<added_response> text and
C<may_reserve>) is sent the same way, see L</_send_respond>. C<Close> calls Libris
not at all, see L</_close>.

A later C<die> (here or in the core) rolls back the local state of the action,
C<set_last_modified> included, while Libris has already changed. That is safe:
C<Client::update> re-reads C<last_modified> before each POST, and the next poll
compares Libris with the core request and re-emits the status the rollback lost.

=cut

sub send_update {
    my ( $self, $request, $event ) = @_;
    my $action = ref $event eq 'HASH' ? $event->{action} : undef;
    return 0 unless defined $action;

    if ( $LIFECYCLE{$action} ) {
        my $row = $self->store->find_for_request($request);
        Koha::Logger->get->info( "Libris supply: $action noted for " . ( $row ? "$row->{sigil}/$row->{lf_number}" : 'request ' . $request->external_id ) );
        return 1;
    }
    return $self->_send_read($request)                                  if $action eq 'Read';
    return $self->_send_respond( $request, $event->{payload} || {} ) if $action eq 'Respond';
    return $self->_close($request)                                    if $action eq 'Close';
    return 0;
}

sub _send_read {
    my ( $self, $request ) = @_;
    require Koha::Plugin::Com::OpenFifth::Libris;

    my $row = $self->store->find_for_request($request) or die 'no Libris data for request ' . $request->external_id . "\n";
    my $answer = try {
        $self->client->update( $row->{sigil}, $request->external_id, 'read', {} );
    } catch {
        die 'Libris Read failed for ' . $row->{sigil} . '/' . $request->external_id . ': ' . $self->clean_error($_) . "\n";
    };
    $answer = {} unless ref $answer eq 'HASH';

    $self->store->set_last_modified( $row->{id}, $answer->{last_modified} ) if defined $answer->{last_modified};
    my $code = ( defined $answer->{status} ? Koha::Plugin::Com::OpenFifth::Libris::translate_status( $answer->{status} ) : undef ) // 'LAST';
    $self->_apply_native_status( $request, $code );
    return 1;
}

=head2 _send_respond

  $driver->_send_respond( $request, { response_id => 4, added_response => '...', may_reserve => 0 } );

Sends the answer to Libris. C<response_id> must be a digit 1 to 9, else it dies
before anything is sent. Records the new C<last_modified>, then applies the status
of the Libris answer (a C<MAK> answer also clears C<pending_action>). An answer
whose status is unknown leaves the status as it is and is logged (sigil and
C<lf_number> and the status text only). Errors carry no key and no end user data.

=cut

sub _send_respond {
    my ( $self, $request, $p ) = @_;
    require Koha::Plugin::Com::OpenFifth::Libris;

    my $response_id = $p->{response_id};
    die "Respond needs a response_id from 1 to 9\n" unless defined $response_id && !ref $response_id && $response_id =~ /^[1-9]$/;

    my $row = $self->store->find_for_request($request) or die 'no Libris data for request ' . $request->external_id . "\n";
    my $answer = try {
        $self->client->update(
            $row->{sigil}, $request->external_id,
            'response',
            {
                response_id    => $response_id,
                added_response => $p->{added_response} // '',
                may_reserve    => $p->{may_reserve} ? 1 : 0,
            }
        );
    } catch {
        die 'Libris Respond failed for ' . $row->{sigil} . '/' . $request->external_id . ': ' . $self->clean_error($_) . "\n";
    };
    $answer = {} unless ref $answer eq 'HASH';

    $self->store->set_last_modified( $row->{id}, $answer->{last_modified} ) if defined $answer->{last_modified};

    my $text = $answer->{status};
    my $code = defined $text ? Koha::Plugin::Com::OpenFifth::Libris::translate_status($text) : undef;
    if ( defined $code ) {
        $self->_apply_native_status( $request, $code, $code eq 'MAK' ? { pending_action => undef } : {} );
    } else {
        ( my $shown = $text // '(none)' ) =~ s/[\x00-\x1F\x7F]//g;
        $shown = substr( $shown, 0, 60 );
        Koha::Logger->get->warn(
            'Libris Respond: unknown status ' . $shown . ' in the answer for ' . $row->{sigil} . '/' . $request->external_id );
    }
    return 1;
}

=head2 _close

  $driver->_close($request);

What C<Close> does, in this order; any failure dies so the action rolls back:

=over

=item 1. the C<AnonymousPatron> system preference must be set

=item 2. for a migrated request (any of its store rows has a C<legacy_illrequest_id>;
a request listed under several sigils has several rows) with a
C<biblio_id>: the stub items (item type C<ill_itemtype>) are retyped, set not for
loan, stripped of the barcode and deleted, and the record is deleted when at least
one stub item went and no other item is left on it (a C<DelBiblio> error dies); then
every legacy ILL request those rows name that still exists gets the anonymous patron
and its end-user attributes are blanked: those of
C<@Koha::Plugin::Com::OpenFifth::Libris::ANON_ATTRIBUTES>, every C<end_user_*>
attribute and the free-text C<message>. A request that is not migrated keeps its
record and items, which belong to the catalogue.

=item 3. every store row of the request (one for each sigil that lists it) is
anonymised, see L<Koha::Plugin::Com::OpenFifth::Libris::Supply::Store/anonymise>: end
user data and the free-text C<message> go, the rest of the payload stays

=item 4. the native status becomes C<AVSL> and a pending action is cleared. The request
becomes C<completed> when that is a legal move from its status (C<shipped>,
C<returned>), otherwise C<cancelled> (C<requested>, C<accepted>, C<conditional>: a
request closed before it was supplied); C<completed>, C<unfilled> and C<cancelled>
keep their status. Dies when the request does not end with C<AVSL>, so nothing above
is kept.

=back

The driver writes no core request attributes. Nothing here logs payload or end-user
values; messages name the request by sigil and C<lf_number>.

=cut

sub _close {
    my ( $self, $request ) = @_;
    require Koha::Plugin::Com::OpenFifth::Libris;

    my $anon = C4::Context->preference('AnonymousPatron');
    die "The AnonymousPatron system preference must be set to close a request\n" unless $anon;

    my $row = $self->store->find_for_request($request) or die 'no Libris data for request ' . $request->external_id . "\n";
    my $who = "Libris $row->{sigil}/$row->{lf_number}";

    # every row of the request may name a legacy copy, not only the one found above
    my %legacy_ids = map { $_ => 1 } grep { defined } $row->{legacy_illrequest_id}, $self->store->legacy_ids_for_request($request);
    if (%legacy_ids) {
        $self->_remove_stub_record( $request, $who ) if $request->biblio_id;
        foreach my $id ( sort { $a <=> $b } keys %legacy_ids ) {
            my $legacy = Koha::ILL::Requests->find($id) or next;
            $self->anonymise_legacy( $legacy, $anon );
        }
    }

    $self->store->anonymise_for_request($request);

    my $status = $request->status;
    my $target =
          Koha::ILL::Supply::Status->can_transition( $status, 'completed' ) ? 'completed'
        : Koha::ILL::Supply::Status->can_transition( $status, 'cancelled' ) ? 'cancelled'
        :                                                                      undef;
    my $result = $self->_apply_native_status( $request, 'AVSL', { status => $target, pending_action => undef } );
    die "$who: the request did not end up closed\n" unless ( $result->driver_status // '' ) eq 'AVSL';
    return 1;
}

=head2 anonymise_legacy

  $driver->anonymise_legacy( $legacy_illrequest, $anonymous_borrowernumber_or_undef );

Removes the end user from a legacy ILL request: its patron becomes the anonymous
patron (when given) and its personal attributes are blanked: those of
C<@Koha::Plugin::Com::OpenFifth::Libris::ANON_ATTRIBUTES>, every C<end_user_*>
attribute and the free-text C<message>. Used by Close and by the migration.

=cut

sub anonymise_legacy {
    my ( $self, $legacy, $anon ) = @_;
    require Koha::Plugin::Com::OpenFifth::Libris;
    $legacy->borrowernumber($anon)->store if $anon;
    no warnings 'once';    ## no critic (ProhibitNoWarnings) the plugin is required above
    my %personal = map { $_ => 1 } @Koha::Plugin::Com::OpenFifth::Libris::ANON_ATTRIBUTES, 'message';
    foreach my $attribute ( $legacy->extended_attributes->as_list ) {
        next unless $personal{ $attribute->type } || $attribute->type =~ /^end_user_/;
        $attribute->update( { value => '' } );
    }
    return 1;
}

# The items of the stub record that are ILL items are retired and deleted, the record
# goes when at least one of them went and nothing else is on it. The same rules as the
# legacy close, which did not guard against a record without items.
sub _remove_stub_record {
    my ( $self, $request, $who ) = @_;
    my $config    = $self->config;
    my $biblio_id = $request->biblio_id;
    my ( $stubs, $others ) = ( 0, 0 );
    my $items = Koha::Items->search( { biblionumber => $biblio_id } );
    while ( my $item = $items->next ) {
        if ( $item->itype eq ( $config->{ill_itemtype} // '' ) ) {
            $item->itype( $config->{ill_closed_itemtype} );
            $item->notforloan(1);
            $item->barcode(undef);
            $item->store;
            $item->delete;
            $stubs++;
        } else {
            $others++;
        }
    }
    if ( $stubs && !$others ) {
        my $error = C4::Biblio::DelBiblio($biblio_id);
        die "$who: could not delete record $biblio_id: $error\n" if $error;
    }
    return;
}

# Hands a status_changed event for the request to the core, the same path a remote
# change takes. Dies when the core does not return the request. When the request
# does not end up with the status asked for (the core ignores what it cannot
# apply) a warning is logged but nothing dies: Libris has already changed and the
# next poll heals the difference.
sub _apply_native_status {
    my ( $self, $request, $code, $extra ) = @_;
    my $result = Koha::ILL::Supply->process_event(
        Koha::ILL::Supply::Event->new(
            {
                type    => 'status_changed',
                driver  => $self,
                partner => $request->partner,
                request => $request,
                payload => { driver_status => $code, %{ $extra || {} } },
            }
        )
    );
    die "Libris status $code could not be applied to request " . $request->id . "\n" unless $result;

    $result->discard_changes;
    if ( ( $result->driver_status // '' ) ne $code ) {
        my $row = $self->store->find_for_request($request);
        Koha::Logger->get->warn( 'Libris supply: status ' . $code . ' was not applied to ' . ( $row ? "$row->{sigil}/$row->{lf_number}" : 'request ' . $request->external_id ) );
    }
    return $result;
}

1;

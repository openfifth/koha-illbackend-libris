package Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate;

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

use C4::Context;
use Koha::Database;
use Koha::ILL::Requests;
use Koha::ILL::Supply;
use Koha::ILL::Supply::Partners;
use Koha::ILL::Supply::Requests;
use Koha::Logger;

=encoding utf8

=head1 NAME

Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate - Open requests to us, as supply requests

=head1 SYNOPSIS

  my $report = Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate->new( { plugin => $plugin } )->run( { dry_run => 1 } );

=head1 DESCRIPTION

Copies the open C<OUT_*> requests of the legacy backend (requests Libris sent to
this library) into the supply framework. Only open requests are migrated; the
legacy request is kept, with its attributes, and its status is set to
C<OUT_MIGRATED>. A request that is already a supply request is not created again.

Nothing here talks to Libris. Reports, C<detail> texts and log lines carry ids
and reasons only (the C<orderid> and the id of the ILL request), never values of
the end user.

=head1 METHODS

=head2 new

  my $migrate = ...->new( { plugin => $plugin } );

=cut

sub new {
    my ( $class, $args ) = @_;
    my $plugin = $args->{plugin} or die "Supply::Migrate->new needs a plugin\n";
    return bless { plugin => $plugin }, $class;
}

=head2 run

  my $report = $migrate->run( { dry_run => 0 } );

Migrates every C<Libris> ILL request whose status is C<OUT_*> except C<OUT_AVSL>
and C<OUT_MIGRATED>, each in its own transaction, so a failure leaves that request
untouched. Returns an arrayref of
C<< { illrequest_id, orderid, result, detail } >> where C<result> is C<migrated>,
C<would_migrate> (dry run), C<linked>, C<linked_closed>, C<would_link>,
C<would_link_closed>, C<skipped> or C<error>. A dry run checks everything and writes
nothing.

When the request already exists in the supply framework (the poll created it, or an
earlier run was interrupted) it is not touched and the stale legacy copy is not
stored: the store rows only get the legacy request id and the legacy row is flagged
C<OUT_MIGRATED> (C<linked>). If that request is closed (C<AVSL> or anonymised), the
legacy row is also anonymised as Close does it, and its patron becomes the anonymous
patron (C<linked_closed>). The same holds when only a store row exists for the sigil and
orderid (live: C<linked>; anonymised: C<linked_closed>). C<linked> is only reported when a
store row carries the legacy request id afterwards; a missing row is created from the legacy
data. C<linked_closed> blanks the legacy attributes but does not remove the stub record or
items (they hold no personal data; Close removes them when it runs). Creating a request that
comes out without any supply request is an C<error> and is rolled back.

The C<detail> of an C<error> is kept only for the reasons our own code produces and that name
a request by sigil and orderid at most; any other error is the text C<error>.

A store row that has no supply request (the poll stored it and its event failed) and a
legacy request whose order is already carried by another legacy request are C<skipped>,
and so is a closed request while C<AnonymousPatron> is not set: nothing is written and the
legacy row stays as it is. An C<orderid> that is not 1 to 80 characters of C<A-Za-z0-9_>, C<.> and
C<-> is skipped as C<invalid order id> (ASCII only; the value is never reported or logged,
the report entry has no C<orderid>). A request whose store row for the sigil is closed while
the request is open, or whose rows carry another legacy request, is skipped for an operator. Two runs at the same
time can still race on the link; run the migration once at a time.

A request that is migrated gets a new partner (when the lending library has none)
bound to the patron of the legacy row.

=cut

sub run {
    my ( $self, $args ) = @_;
    my $dry_run = $args && $args->{dry_run} ? 1 : 0;

    require Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver;
    my $driver = $self->{driver} //= Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver->new( { plugin => $self->{plugin} } );
    my $logger = Koha::Logger->get;

    my @sigils = sort keys %{ $driver->config->{libraries} || {} };
    my $anon   = C4::Context->preference('AnonymousPatron');

    my $rows = Koha::ILL::Requests->search(
        {
            backend => 'Libris',
            -and    => [ { status => { -like => 'OUT\_%' } }, { status => { -not_in => [ 'OUT_AVSL', 'OUT_MIGRATED' ] } } ],
        },
        { order_by => 'illrequest_id' }
    );

    my @report;
    while ( my $illrequest = $rows->next ) {
        # a free-text order id never goes into the report or the log
        my $oid   = $illrequest->orderid;
        my $entry = { illrequest_id => $illrequest->id, orderid => ( defined $oid && $oid =~ /\A[A-Za-z0-9_.-]{1,80}\z/ ? $oid : undef ), result => 'error', detail => '' };
        my $ok    = eval {
            $self->_migrate_one( $driver, $illrequest, $entry, $dry_run, $anon, \@sigils );
            1;
        };
        unless ($ok) {
            @$entry{qw( result detail )} = ( 'error', _safe_error( $driver, $@ ) );
        }
        my $level = $entry->{result} =~ /^(?:skipped|error)$/ ? 'warn' : 'info';
        $logger->$level( "Libris migrate: illrequest $entry->{illrequest_id} orderid " . ( $entry->{orderid} // '' ) . ": $entry->{result}" . ( length $entry->{detail} ? " ($entry->{detail})" : '' ) );
        push @report, $entry;
    }
    return \@report;
}

# An error as a short text that cannot carry values of the end user. Only reasons that
# our own code produces, which name a request by sigil and lf_number at most, are kept;
# anything else (database and parser errors can quote values) is the fixed text 'error'.
my @SAFE_REASONS = (
    qr/^(Libris \S+\/\S+: unknown status)/,
    qr/^(Libris \S+\/\S+: no receiving library)/,
    qr/^(Libris \S+\/\S+: library \S+ could not be resolved)/,
    qr/^(Libris \S+\/\S+: partner \S+ could not be created)/,
    qr/^(Libris request without sigil or lf_number)/,
    qr/^(Libris \S+\/\S+: no events and no supply request)/,
    qr/^(event \w+ could not be processed)/,
    qr/^(Libris \S+\/\S+: the store row belongs to another supply request)/,
    qr/^(Libris \S+\/\S+: the legacy request could not be linked)/,
);

sub _safe_error {
    my ( $driver, $error ) = @_;
    my $text = $driver->clean_error("$error");
    $text =~ s/[\x00-\x1F\x7F]//g;
    for my $re (@SAFE_REASONS) {
        return substr( $1, 0, 200 ) if $text =~ $re;
    }
    return 'error';
}

sub _migrate_one {
    my ( $self, $driver, $illrequest, $entry, $dry_run, $anon, $sigils ) = @_;

    my $data_for = sub { return request_data($illrequest) };
    my $skip = sub { @$entry{qw( result detail )} = ( 'skipped', $_[0] ); return };

    return $skip->('no orderid') unless length( $illrequest->orderid // '' );

    return $skip->('invalid order id') unless $illrequest->orderid =~ /\A[A-Za-z0-9_.-]{1,80}\z/;

    my $patron = $illrequest->patron;
    return $skip->('anonymised or no patron') if !$patron || ( $anon && $patron->borrowernumber == $anon );

    my $attr = sub { my $a = $illrequest->extended_attributes->find( { type => $_[0] } ); return $a ? $a->value : undef };

    my $sigil = $attr->('requesting_library');
    $sigil = $sigils->[0] if !length( $sigil // '' ) && @$sigils == 1;
    return $skip->('no sigil') unless length( $sigil // '' );

    return $skip->('sigil not configured') unless grep { $_ eq $sigil } @$sigils;

    my ($code) = ( $illrequest->status // '' ) =~ /^OUT_(\w+)$/;
    return $skip->('unknown status') unless defined $code && exists $driver->status_map->{$code};

    my $library_code = $attr->('receiving_library_library_code');
    $library_code = $patron->cardnumber unless length( $library_code // '' );
    return $skip->('no receiving library') unless length( $library_code // '' );

    # What is there already in the supply framework is only linked, never rewritten: the
    # supply request (found by partner and orderid, or through the store row of the
    # sigil and orderid) and/or the plugin's store row.
    my $store    = $driver->store;
    my $orderid  = $illrequest->orderid;
    my $row      = $store->find( { sigil => $sigil, lf_number => "$orderid" } );
    my $partner  = Koha::ILL::Supply::Partners->search( { driver => 'Libris', external_id => $library_code } )->next;
    my $existing = $partner
        ? Koha::ILL::Supply::Requests->search( { driver => 'Libris', ill_supply_partner_id => $partner->id, external_id => "$orderid" } )->next
        : undef;
    if ( !$existing && $row && $row->{ill_supply_request_id} ) {
        $existing = Koha::ILL::Supply::Requests->find( $row->{ill_supply_request_id} )
            or die "Libris $sigil/$orderid: the legacy request could not be linked\n";
    }
    if ( $existing || $row ) {
        return $skip->( 'order already carried by legacy request ' . $row->{legacy_illrequest_id} )
            if $row && $row->{legacy_illrequest_id} && $row->{legacy_illrequest_id} != $illrequest->id;
        return $skip->('store row without a supply request: run the poll first') if !$existing && !$row->{anonymised_on};
        my $existing_closed = $existing && ( ( $existing->driver_status // '' ) eq 'AVSL' || $store->anonymised_for_request( $existing->id ) );
        return $skip->('store row closed but request open: resolve manually') if $existing && !$existing_closed && $row && $row->{anonymised_on};
        if ( $existing && !$row ) {
            my ($other) = grep { $_ != $illrequest->id } $store->legacy_ids_for_request($existing);
            return $skip->("order already carried by legacy request $other") if $other;
        }
        my $closed = $existing_closed || ( $row && $row->{anonymised_on} );
        return $skip->('AnonymousPatron not set') if $closed && !$anon;
        $entry->{result} = ( $dry_run ? 'would_link' : 'linked' ) . ( $closed ? '_closed' : '' );
        return if $dry_run;
        Koha::Database->new->schema->txn_do(
            sub {
                if ($closed) {
                    $driver->anonymise_legacy( $illrequest, $anon );
                    $store->anonymise_for_request($existing) if $existing;
                }
                else {
                    $self->_link_open( $store, $existing, $row, $illrequest, $sigil, $data_for->() );
                }
                $illrequest->status('OUT_MIGRATED')->store;
            }
        );
        return;
    }

    if ($dry_run) {
        $entry->{result} = 'would_migrate';
        return;
    }

    my $data = $data_for->();
    Koha::Database->new->schema->txn_do(
        sub {
            my $partner = $driver->partner_for( { sigil => $sigil, library_code => $library_code, patron => $patron, lf_number => $illrequest->orderid } );
            my $events  = $driver->events_for_request(
                {
                    sigil                => $sigil,
                    data                 => $data,
                    partner              => $partner,
                    biblio_id            => $illrequest->biblio_id,
                    legacy_illrequest_id => $illrequest->id,
                }
            );
            for my $event (@$events) {
                die "event " . $event->type . " could not be processed\n" unless Koha::ILL::Supply->process_event($event);
            }
            die "Libris $sigil/$orderid: no events and no supply request\n"
                unless Koha::ILL::Supply::Requests->search( { driver => 'Libris', ill_supply_partner_id => $partner->id, external_id => "$orderid" } )->count;
            $illrequest->status('OUT_MIGRATED')->store;
        }
    );
    $entry->{result} = 'migrated';
    return;
}

sub _link_open {
    my ( $self, $store, $existing, $row, $illrequest, $sigil, $data ) = @_;
    my $orderid = $illrequest->orderid;
    my $id      = $illrequest->id;

    my $n = $existing ? $store->link_legacy( $existing, $id ) : 0;
    unless ($n) {
        if ($row) {
            die "Libris $sigil/$orderid: the store row belongs to another supply request\n"
                if $existing && $row->{ill_supply_request_id} && $row->{ill_supply_request_id} != $existing->id;
            $store->link( $row->{id}, $existing->id ) if $existing && !$row->{ill_supply_request_id};
            $store->set_legacy( $row->{id}, $id );
        }
        else {
            my $new = $store->upsert( { sigil => $sigil, lf_number => "$orderid", data => $data, legacy_illrequest_id => $id } );
            $store->link( $new->{id}, $existing->id ) if $existing;
        }
    }
    die "Libris $sigil/$orderid: the legacy request could not be linked\n" unless $store->legacy_linked($id);
    return 1;
}

=head2 request_data

  my $data = Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate::request_data($illrequest);

A Libris-shaped request (as the Libris API returned it) rebuilt from the
attributes of a legacy ILL request: C<end_user_E<lt>kE<gt>> and
C<receiving_library_E<lt>kE<gt>> become the hashes C<end_user> and
C<receiving_library>, C<recipients_E<lt>nE<gt>_E<lt>kE<gt>> the list C<recipients>,
the aliases the legacy backend added for Koha's table (C<type>, C<article_title>,
C<volume>) are dropped and the rest is top-level. C<lf_number> is the C<orderid>,
C<media_type> the C<medium> (when set) and C<status> the Libris text of the
request's status code.

=cut

sub request_data {
    my ($illrequest) = @_;

    my ( %data, %recipients );
    my %alias = map { $_ => 1 } qw( type article_title volume );
    my $attributes = $illrequest->extended_attributes;
    while ( my $a = $attributes->next ) {
        my ( $type, $value ) = ( $a->type, $a->value );
        if ( $type =~ /^recipients_(\d+)_(.+)$/ ) {
            $recipients{$1}{$2} = $value;
        }
        elsif ( $type =~ /^(end_user|receiving_library)_(.+)$/ ) {
            $data{$1}{$2} = $value;
        }
        elsif ( !$alias{$type} ) {
            $data{$type} = $value;
        }
    }
    $data{recipients} = [ map { $recipients{$_} } sort { $a <=> $b } keys %recipients ] if %recipients;

    $data{lf_number} = $illrequest->orderid;
    my $medium = $illrequest->medium;
    $data{media_type} = $medium if length( $medium // '' );

    require Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver;
    my ($code) = ( $illrequest->status // '' ) =~ /^OUT_(\w+)$/;
    $data{status} = Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver->status_label($code);

    return \%data;
}

1;

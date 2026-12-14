package Koha::Plugin::Com::OpenFifth::Libris::Supply::Store;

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

use JSON ();
use C4::Context;

# the database handle encodes characters itself, so the JSON is kept as characters
my $json = JSON->new->canonical;

our @PERSONAL_KEYS = qw( end_user user user_id enduser_id libris_enduser_request_id );

=head1 NAME

Koha::Plugin::Com::OpenFifth::Libris::Supply::Store - The plugin's copy of the Libris requests

=head1 SYNOPSIS

  my $store = Koha::Plugin::Com::OpenFifth::Libris::Supply::Store->new( { plugin => $plugin } );
  $store->install;
  my $row = $store->upsert( { sigil => 'Tst', lf_number => '9101', data => $libris_request } );

=head1 DESCRIPTION

Keeps, per sigil and lf_number, what Libris sent: the request itself (C<payload>),
its C<last_modified> and the personal data of the end user (C<end_user>), which is
kept apart so it can be removed (see L</anonymise>) without touching the rest.
Nothing here logs payload or end-user values.

=head2 @PERSONAL_KEYS

The top-level keys of a Libris request that hold personal data: C<end_user>,
C<user>, C<user_id>, C<enduser_id> and C<libris_enduser_request_id>.

=head1 METHODS

=head2 new

  my $store = ...->new( { plugin => $plugin } );

=cut

sub new {
    my ( $class, $args ) = @_;
    my $plugin = $args->{plugin} or die "Supply::Store->new needs a plugin\n";
    return bless { plugin => $plugin }, $class;
}

sub _table {
    my ($self) = @_;
    return $self->{plugin}->get_qualified_table_name('libris_requests');
}

=head2 install

Creates the table when it is missing. Returns 1.

=cut

sub install {
    my ($self) = @_;
    my $table = $self->_table;
    C4::Context->dbh->do(
        qq{
        CREATE TABLE IF NOT EXISTS `$table` (
            `id` INT NOT NULL AUTO_INCREMENT,
            `ill_supply_request_id` INT NULL,
            `sigil` VARCHAR(20) NOT NULL,
            `lf_number` VARCHAR(80) NOT NULL,
            `payload` LONGTEXT NULL,
            `last_modified` VARCHAR(32) NULL,
            `end_user` LONGTEXT NULL,
            `anonymised_on` DATETIME NULL,
            `legacy_illrequest_id` INT NULL,
            `updated_on` TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
            PRIMARY KEY (`id`),
            UNIQUE KEY `sigil_lf_number` (`sigil`, `lf_number`),
            KEY `ill_supply_request_id` (`ill_supply_request_id`),
            KEY `legacy_illrequest_id` (`legacy_illrequest_id`)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
    }
    );
    return 1;
}

=head2 uninstall

Drops the table if it exists. Returns 1.

=cut

sub uninstall {
    my ($self) = @_;
    C4::Context->dbh->do( 'DROP TABLE IF EXISTS `' . $self->_table . '`' );
    return 1;
}

=head2 upsert

  my $row = $store->upsert( { sigil => 'Tst', lf_number => '9101', data => \%libris_request,
                              legacy_illrequest_id => $id_or_undef } );

Stores a Libris request: the C<@PERSONAL_KEYS> of C<data> go to C<end_user>, the
rest to C<payload>, and C<last_modified> is taken from C<data>. A row that has been
anonymised is returned unchanged. Returns the row as L</find> does.

=cut

sub upsert {
    my ( $self, $args ) = @_;
    my ( $sigil, $lf, $data ) = @$args{qw( sigil lf_number data )};
    my $dbh   = C4::Context->dbh;
    my $table = $self->_table;

    my %personal = map { exists $data->{$_} ? ( $_ => $data->{$_} ) : () } @PERSONAL_KEYS;
    my %rest     = map { $_ => $data->{$_} } grep { my $k = $_; !grep { $_ eq $k } @PERSONAL_KEYS } keys %$data;
    my $payload  = $json->encode( \%rest );
    my $end_user = %personal ? $json->encode( \%personal ) : undef;

    # One statement, so concurrent first upserts cannot collide and an anonymised row
    # can not be rewritten between a read and a write: the UPDATE part leaves it alone.
    $dbh->do(
        "INSERT INTO `$table` (sigil, lf_number, payload, last_modified, end_user, legacy_illrequest_id)
            VALUES (?, ?, ?, ?, ?, ?)
         ON DUPLICATE KEY UPDATE
            payload = IF(anonymised_on IS NULL, VALUES(payload), payload),
            last_modified = IF(anonymised_on IS NULL, VALUES(last_modified), last_modified),
            end_user = IF(anonymised_on IS NULL, VALUES(end_user), end_user),
            legacy_illrequest_id = IF(anonymised_on IS NULL, COALESCE(legacy_illrequest_id, VALUES(legacy_illrequest_id)), legacy_illrequest_id)",
        undef, $sigil, $lf, $payload, $data->{last_modified}, $end_user, $args->{legacy_illrequest_id}
    );
    return $self->find( { sigil => $sigil, lf_number => $lf } );
}

sub _decode_row {
    my ( $self, $row ) = @_;
    return unless $row;
    $row->{$_} = defined $row->{$_} ? $json->decode( $row->{$_} ) : undef for qw( payload end_user );
    return $row;
}

=head2 find

  my $row = $store->find( { sigil => 'Tst', lf_number => '9101' } );

The row as a hashref with C<payload> and C<end_user> decoded to hashrefs
(C<end_user> is undef once anonymised), or undef.

=cut

sub find {
    my ( $self, $args ) = @_;
    my $row = C4::Context->dbh->selectrow_hashref(
        'SELECT * FROM `' . $self->_table . '` WHERE sigil = ? AND lf_number = ?',
        undef, $args->{sigil}, $args->{lf_number}
    );
    return $self->_decode_row($row);
}

=head2 find_for_request

  my $row = $store->find_for_request($request);

The row linked to the Koha::ILL::Supply::Request, or else the lowest-id unlinked row
whose lf_number is the request's C<external_id>, which is then linked to it. Undef
when there is none.

In the rare case that one request has two linked rows (the same C<lf_number> listed
under two sigils) the result is deterministic: the linked row with the lowest id.

=cut

sub find_for_request {
    my ( $self, $request ) = @_;
    my $dbh   = C4::Context->dbh;
    my $table = $self->_table;

    my $row = $dbh->selectrow_hashref( "SELECT * FROM `$table` WHERE ill_supply_request_id = ? ORDER BY id LIMIT 1", undef, $request->id );
    unless ($row) {
        $row = $dbh->selectrow_hashref(
            "SELECT * FROM `$table` WHERE ill_supply_request_id IS NULL AND lf_number = ? ORDER BY id LIMIT 1",
            undef, $request->external_id );
        return unless $row;
        unless ( $self->link( $row->{id}, $request->id ) ) {
            # somebody linked it first: ours only if it was linked to this request
            $row = $dbh->selectrow_hashref( "SELECT * FROM `$table` WHERE id = ?", undef, $row->{id} );
            return unless $row && ( $row->{ill_supply_request_id} // 0 ) == $request->id;
        }
        $row->{ill_supply_request_id} = $request->id;
    }
    return $self->_decode_row($row);
}

=head2 link

  $store->link( $id, $ill_supply_request_id );

Links a row that is not linked yet. Returns 1 when it did, 0 when the row was
already linked (or does not exist).

=cut

sub link {
    my ( $self, $id, $request_id ) = @_;
    my $rows = C4::Context->dbh->do(
        'UPDATE `' . $self->_table . '` SET ill_supply_request_id = ? WHERE id = ? AND ill_supply_request_id IS NULL',
        undef, $request_id, $id
    );
    return $rows > 0 ? 1 : 0;
}

=head2 link_legacy

  $store->link_legacy( $request, $legacy_illrequest_id );

Sets C<legacy_illrequest_id> on the rows of the Koha::ILL::Supply::Request (the linked
ones and the unlinked ones with its C<external_id>, as in L</anonymise_for_request>).
A row that has been anonymised, or that carries another legacy id, is left alone. Returns the number of rows changed.

=cut

sub link_legacy {
    my ( $self, $request, $legacy_id ) = @_;
    return C4::Context->dbh->do(
        'UPDATE `' . $self->_table . '` SET legacy_illrequest_id = ? WHERE anonymised_on IS NULL AND (legacy_illrequest_id IS NULL OR legacy_illrequest_id = ?) AND (ill_supply_request_id = ? OR (ill_supply_request_id IS NULL AND lf_number = ?))',
        undef, $legacy_id, $legacy_id, $request->id, $request->external_id
    ) + 0;
}

=head2 set_legacy

  $store->set_legacy( $id, $legacy_illrequest_id );

Sets C<legacy_illrequest_id> on the row; a row that has been anonymised or that carries another legacy id is left alone.
Returns 1 when the row changed, 0 otherwise.

=cut

sub set_legacy {
    my ( $self, $id, $legacy_id ) = @_;
    my $rows = C4::Context->dbh->do(
        'UPDATE `' . $self->_table . '` SET legacy_illrequest_id = ? WHERE id = ? AND anonymised_on IS NULL AND (legacy_illrequest_id IS NULL OR legacy_illrequest_id = ?)',
        undef, $legacy_id, $id, $legacy_id
    );
    return $rows > 0 ? 1 : 0;
}

=head2 legacy_linked

  my $count = $store->legacy_linked($legacy_illrequest_id);

The number of rows that have not been anonymised and carry the legacy request id.

=cut

sub legacy_linked {
    my ( $self, $legacy_id ) = @_;
    my ($n) = C4::Context->dbh->selectrow_array(
        'SELECT COUNT(*) FROM `' . $self->_table . '` WHERE legacy_illrequest_id = ? AND anonymised_on IS NULL',
        undef, $legacy_id
    );
    return $n;
}

=head2 legacy_ids_for_request

  my @ids = $store->legacy_ids_for_request($request);

The legacy request ids carried by the rows of the Koha::ILL::Supply::Request that have
not been anonymised (the linked rows and the unlinked ones with its C<external_id>), sorted.

=cut

sub legacy_ids_for_request {
    my ( $self, $request ) = @_;
    my $ids = C4::Context->dbh->selectcol_arrayref(
        'SELECT DISTINCT legacy_illrequest_id FROM `' . $self->_table . '` WHERE legacy_illrequest_id IS NOT NULL AND anonymised_on IS NULL AND (ill_supply_request_id = ? OR (ill_supply_request_id IS NULL AND lf_number = ?)) ORDER BY legacy_illrequest_id',
        undef, $request->id, $request->external_id
    );
    return @$ids;
}

=head2 set_last_modified

  $store->set_last_modified( $id, $timestamp );

=cut

sub set_last_modified {
    my ( $self, $id, $timestamp ) = @_;
    C4::Context->dbh->do( 'UPDATE `' . $self->_table . '` SET last_modified = ? WHERE id = ?', undef, $timestamp, $id );
    return 1;
}

=head2 anonymise

  $store->anonymise($id);

Removes the end-user block, removes any C<@PERSONAL_KEYS> and the free-text
C<message> (which may name the end user) from the payload and sets
C<anonymised_on>. Later upserts of the row change nothing, and anonymising again keeps
the first C<anonymised_on>. A row without a payload is anonymised too. Returns 0 only
when there is no such row.

=cut

sub anonymise {
    my ( $self, $id ) = @_;
    my $dbh   = C4::Context->dbh;
    my $table = $self->_table;

    my ( $found, $payload ) = $dbh->selectrow_array( "SELECT id, payload FROM `$table` WHERE id = ?", undef, $id );
    return 0 unless defined $found;
    if ( defined $payload ) {
        my $data = $json->decode($payload);
        delete @$data{ @PERSONAL_KEYS, 'message' };
        $payload = $json->encode($data);
    }
    $dbh->do( "UPDATE `$table` SET payload = ?, end_user = NULL, anonymised_on = NOW() WHERE id = ? AND anonymised_on IS NULL",
        undef, $payload, $id );
    return 1;
}

=head2 anonymise_for_request

  my $count = $store->anonymise_for_request($request);

L</anonymise> for every row of the Koha::ILL::Supply::Request: the rows linked to it
(a request listed under two sigils has two) and the unlinked ones whose C<lf_number>
is its C<external_id> (see L</find_for_request>). Returns the number of rows.

=cut

sub anonymise_for_request {
    my ( $self, $request ) = @_;
    my $ids = C4::Context->dbh->selectcol_arrayref(
        'SELECT id FROM `' . $self->_table . '` WHERE ill_supply_request_id = ? OR (ill_supply_request_id IS NULL AND lf_number = ?)',
        undef, $request->id, $request->external_id
    );
    $self->anonymise($_) for @$ids;
    return scalar @$ids;
}

=head2 anonymised_for_request

  if ( $store->anonymised_for_request($ill_supply_request_id) ) { ... }

True when any row linked to the request has been anonymised.

=cut

sub anonymised_for_request {
    my ( $self, $request_id ) = @_;
    my ($n) = C4::Context->dbh->selectrow_array(
        'SELECT COUNT(*) FROM `' . $self->_table . '` WHERE ill_supply_request_id = ? AND anonymised_on IS NOT NULL',
        undef, $request_id
    );
    return $n ? 1 : 0;
}

1;

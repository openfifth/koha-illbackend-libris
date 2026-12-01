package Koha::Plugin::Com::OpenFifth::Libris::Processor::CircStatus;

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
use Data::Dumper;
$Data::Dumper::Sortkeys = 1;

use C4::Context;
use Koha::Database;
use Koha::ILL::Comment;
use Koha::ILL::Requests;
use Koha::Plugin::Com::OpenFifth::Libris;
use parent qw(Koha::Plugin::Com::OpenFifth::Libris::Processor::Base);

=head1 NAME

Koha::Plugin::Com::OpenFifth::Libris::Processor::CircStatus - Update ILL statuses from circulation

=head1 DESCRIPTION

Moves received requests (IN_ANK) to on loan (IN_UTL) when the item has been
checked out, and on loan requests to returned (IN_RET) when it has been checked
in. Returned requests are closed (anonymised and cleaned up).

=cut

sub new {
    my ($class) = @_;
    return $class->SUPER::new('CircStatus');
}

sub known_options { return () }

sub run {
    my ( $self, $update, $options ) = @_;
    $options ||= {};
    my $verbose = $options->{verbose};

    my $dbh        = C4::Context->dbh;
    my $ill_config = Koha::Plugin::Com::OpenFifth::Libris::load_config();
    my $plugin     = Koha::Plugin::Com::OpenFifth::Libris->new( { enable_plugins => 1 } );
    my $sg         = $plugin->status_graph;

    # Close at once when returned, unless close_on_return is 0 (then staff press Avsluta)
    my $close_on_return = defined $ill_config->{close_on_return} ? $ill_config->{close_on_return} : 1;

    my $anon = C4::Context->preference('AnonymousPatron');
    die "You need to set the AnonymousPatron syspref\n" unless $anon;
    say "Anonymous patron: $anon" if $verbose;

    # Status pairs
    my %statuses = (
        'IN_ANK' => 'IN_UTL',
        'IN_UTL' => 'IN_RET',
    );

    my $schema = Koha::Database->new->schema;
    my @errors;

    # Closing a request can fail (e.g. the record can not be deleted). That must not leave it
    # half done, or stop the other requests, so each request is its own transaction.
    my $close = sub {
        my ($req) = @_;
        say "Going to anonymize and clean up" if $verbose;
        my $result = $plugin->close( { other => { stage => 'commit' }, request => $req } );
        die "$result->{message}\n" if $result && $result->{error};
    };
    my $each = sub {
        my ( $req, $work ) = @_;
        return if eval { $schema->txn_do($work); 1 };
        my $error = Koha::Plugin::Com::OpenFifth::Libris::clean_error($@);
        warn "illrequest_id=" . $req->illrequest_id . ": $error\n";
        push @errors, "illrequest_id=" . $req->illrequest_id . ": $error";
    };
    my $on_loan_sql =
        'SELECT issue_id FROM issues WHERE borrowernumber = ? AND itemnumber IN ( SELECT itemnumber FROM items WHERE biblionumber = ? )';

    # Loop over old statuses
    foreach my $old_status ( sort keys %statuses ) {

        say "Looking at $old_status" if $verbose;

        my $new_status      = $statuses{$old_status};
        my $old_status_name = $sg->{$old_status}->{'name'};
        my $new_status_name = $sg->{$new_status}->{'name'};

        my $old_requests = Koha::ILL::Requests->search( { status => $old_status, backend => 'Libris' } );
        while ( my $req = $old_requests->next ) {
            $each->(
                $req,
                sub {
                    say "Looking at request" if $verbose;

                    my $borrowernumber = $req->borrowernumber;
                    my $biblionumber   = $req->biblio_id;
                    say "borrowernumber = $borrowernumber, biblionumber = $biblionumber" if $verbose;

                    # Check if the item is still on loan. This should catch both loans that have been
                    # returned but not yet anonymized, as well as loans that have been returned and
                    # immediately anonymized
                    my $on_loan = $dbh->selectrow_hashref( $on_loan_sql, undef, $borrowernumber, $biblionumber );
                    my $updated = '';
                    if ( ( $old_status eq 'IN_ANK' && $on_loan ) || ( $old_status eq 'IN_UTL' && !$on_loan ) ) {
                        if ( $options->{dry_run} ) {
                            say "Dry run: would change $old_status to $new_status for illrequest_id="
                                . $req->illrequest_id;
                            return;
                        }

                        # Do the actual update
                        $req->status($new_status);
                        say "FROM $old_status to $new_status" if $verbose;
                        $req->store;
                        $updated = $new_status;
                        Koha::ILL::Comment->new(
                            {
                                illrequest_id  => $req->illrequest_id,
                                borrowernumber => $ill_config->{'libris_borrowernumber'},
                                comment        => "Status ändrad från $old_status_name till $new_status_name.",
                            }
                        )->store();

                        # Anonymize and clean up if this was a loan that was just returned
                        $close->($req) if $close_on_return && $req->status eq 'IN_RET' && !$on_loan;
                    } else {
                        say "NOT going to update status" if $verbose;
                    }
                    say "illrequest_id=" . $req->illrequest_id . " new_status=$updated" if $verbose;
                }
            );
        }

    }

    # Requests left at "returned" (close_on_return was 0 earlier, or they were migrated there) are
    # closed once close_on_return is on
    if ($close_on_return) {
        my $returned = Koha::ILL::Requests->search( { status => 'IN_RET', backend => 'Libris' } );
        while ( my $req = $returned->next ) {
            $each->(
                $req,
                sub {
                    return if $dbh->selectrow_hashref( $on_loan_sql, undef, $req->borrowernumber, $req->biblio_id );
                    if ( $options->{dry_run} ) {
                        say "Dry run: would close returned illrequest_id=" . $req->illrequest_id;
                        return;
                    }
                    say "Closing returned illrequest_id=" . $req->illrequest_id if $verbose;
                    $close->($req);
                }
            );
        }
    }

    die scalar(@errors) . " request(s) could not be updated:\n" . join( "\n", @errors ) . "\n" if @errors;

    return;
}

1;

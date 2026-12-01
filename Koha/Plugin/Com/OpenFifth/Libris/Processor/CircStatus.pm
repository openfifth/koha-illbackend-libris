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

sub run {
    my ( $self, $update, $options ) = @_;
    $options ||= {};
    my $verbose = $options->{verbose};

    my $dbh = C4::Context->dbh;
    my $ill_config = Koha::Plugin::Com::OpenFifth::Libris::load_config();
    my $plugin = Koha::Plugin::Com::OpenFifth::Libris->new( { enable_plugins => 1 } );
    my $sg = $plugin->status_graph;

    my $anon = C4::Context->preference( 'AnonymousPatron' );
    die "You need to set the AnonymousPatron syspref\n" unless $anon;
    say "Anonymous patron: $anon" if $verbose;

    # Status pairs
    my %statuses = (
        'IN_ANK' => 'IN_UTL',
        'IN_UTL' => 'IN_RET',
    );

    # Loop over old statuses
    STATUS: foreach my $old_status ( keys %statuses ) {

        say "Looking at $old_status" if $verbose;

        my $new_status = $statuses{ $old_status };
        my $old_status_name = $sg->{ $old_status }->{ 'name' };
        my $new_status_name = $sg->{ $new_status }->{ 'name' };

        my $old_requests = Koha::ILL::Requests->search({ status => $old_status });
        REQUEST: while ( my $req = $old_requests->next ) {

            say "Looking at request" if $verbose;

            my $borrowernumber = $req->borrowernumber;
            say "borrowernumber = $borrowernumber" if $verbose;
            my $biblionumber   = $req->biblio_id;
            say "biblionumber = $biblionumber" if $verbose;

            # Check if the item is still on loan. This should catch both loans that have been
            # returned but not yet anonymized, as well as loans that have been returned and
            # immediately anonymized
            my $on_loan = $dbh->selectrow_hashref( 'SELECT issue_id FROM issues WHERE borrowernumber = ? AND itemnumber IN ( SELECT itemnumber FROM items WHERE biblionumber = ? )', undef, $borrowernumber, $biblionumber );
            say Dumper $on_loan if $verbose;
            my $updated = '';
            if ( ( $old_status eq 'IN_ANK' && $on_loan ) || ( $old_status eq 'IN_UTL' && !$on_loan ) ) {
                say "Going to update status" if $verbose;
                if ( $options->{dry_run} ) {
                    say "Dry run: would change $old_status to $new_status for illrequest_id=" . $req->illrequest_id;
                    next REQUEST;
                }
                # Do the actual update
                $req->status( $new_status );
                say "FROM $old_status to $new_status" if $verbose;
                $req->store;
                $updated = $new_status;
                # Add a comment
                my $comment = Koha::ILL::Comment->new({
                    illrequest_id  => $req->illrequest_id,
                    borrowernumber => $ill_config->{ 'libris_borrowernumber' },
                    comment        => "Status ändrad från $old_status_name till $new_status_name.",
                });
                $comment->store();
                # Anonymize and clean up if this was a loan that was just returned
                if ( $req->status eq 'IN_RET' && !$on_loan ) {
                    say "Going to anonymize and clean up" if $verbose;
                    my $params = {
                        'other'   => { 'stage' => 'commit' },
                        'request' => $req,
                    };
                    $plugin->close( $params );
                }
            } else {
                say "NOT going to update status" if $verbose;
            }
            say "illrequest_id=" . $req->illrequest_id . " borrowernumber=$borrowernumber biblionumber=$biblionumber new_status=$updated" if $verbose;

        }

    }

    return;
}

1;

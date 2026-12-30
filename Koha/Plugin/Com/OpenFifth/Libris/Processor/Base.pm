package Koha::Plugin::Com::OpenFifth::Libris::Processor::Base;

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
use C4::Reserves qw( AddReserve );
use Koha::Database;
use Koha::Holds;
use Koha::ILL::Comment;
use Koha::ILL::Request;
use Koha::ILL::Requests;
use Koha::Patrons;
use Koha::Plugin::Com::OpenFifth::Libris;

use parent qw(Koha::ILL::Request::SupplierUpdateProcessor);

=head1 NAME

Koha::Plugin::Com::OpenFifth::Libris::Processor::Base - Base class of the Libris backend-wide processors

=head1 DESCRIPTION

A processor is run with C<run( $update, $options )> (C<$update> is always undef
for backend-wide processors) by F<process_ill_backend_wide_processors.pl> or by
the plugin's C<cronjob_nightly>. Options common to all processors:

=over 4

=item * C<dry_run> - do not save anything

=item * C<verbose> - print what is done

=item * C<debug> - print more

=item * C<direction> - C<IN> or C<OUT>: treat the requests as ones we placed (IN) or received (OUT), instead of working it out from the data

=back

=head1 METHODS

=head2 new

=cut

sub new {
    my ( $class, $name ) = @_;
    my $self = $class->SUPER::new( 'backend', 'Libris', $name );
    return bless $self, $class;
}

=head2 config_for_sigil

  my $config = $self->config_for_sigil( $sigil );

The plugin configuration with C<libris_sigil> and C<libris_key> set for the
given sigil. Dies if that is not enough to talk to Libris and create requests.

=cut

sub config_for_sigil {
    my ( $self, $sigil, $config ) = @_;
    $config ||= Koha::Plugin::Com::OpenFifth::Libris::load_config();
    $sigil or die "No sigil given\n";
    my %c = %{ Koha::Plugin::Com::OpenFifth::Libris::config_for_sigil( $config, $sigil ) };
    foreach my $key (qw( libris_sigil libris_key unknown_patron unknown_biblio )) {
        die "You need to define '$key' in the Libris plugin configuration! See 'docs/config.pod' for details.\n"
            unless $c{$key};
    }
    return \%c;
}

=head2 process_requests

  $self->process_requests( $config, $data, { mode => 'outgoing', dry_run => 0, verbose => 1 } );

Creates or updates Koha ILL requests (with records, items and holds) from the
C<ill_requests> in C<$data>, as returned by the Libris API. C<$config> must be
the result of C<config_for_sigil>.

=cut

sub process_requests {
    my ( $self, $ill_config, $data, $opts ) = @_;
    $opts ||= {};
    my $mode    = $opts->{mode};
    my $test    = $opts->{dry_run} || $opts->{test};
    my $verbose = $opts->{verbose};
    my $debug   = $opts->{debug};
    local $ENV{LIBRIS_DEBUG} = 1 if $verbose || $debug;    # chatter from the module's functions

    # One request that can not be saved must not stop the others, and must not leave a
    # record or item behind without its request, so each one is its own transaction
    my $schema = Koha::Database->new->schema;
    my @errors;
    my $total = 0;
    foreach my $req ( @{ $data->{'ill_requests'} || [] } ) {
        $total++;
        my $ok = eval {
            $schema->txn_do( sub { $self->_process_request( $ill_config, $req, $opts ) } );
            1;
        };
        next if $ok;
        my $error = Koha::Plugin::Com::OpenFifth::Libris::clean_error($@);
        my $order = $req->{'lf_number'} // '?';
        warn "Libris order $order could not be saved: $error\n";
        push @errors, "order $order: $error";
    }
    die scalar(@errors) . " of $total requests could not be saved:\n" . join( "\n", @errors ) . "\n" if @errors;

    return;
}

# Everything for one request from Libris. Returns when there is nothing (more) to do for it.
sub _process_request {
    my ( $self, $ill_config, $req, $opts ) = @_;
    my $mode    = $opts->{mode};
    my $test    = $opts->{dry_run} || $opts->{test};
    my $verbose = $opts->{verbose};
    my $debug   = $opts->{debug};

    # If this request is marked with a "local" status we skip to the next request. OUT_MIGRATED was set by the 2.0
    # line, where the request is a supply request now: this import must not touch the legacy copy
    if ( Koha::ILL::Requests->find( { orderid => $req->{'lf_number'} } ) ) {
        my $old_stat = Koha::ILL::Requests->find( { orderid => $req->{'lf_number'} } )->status;
        return if ( $old_stat && ( $old_stat eq 'IN_UTL' || $old_stat eq 'IN_RET' || $old_stat eq 'IN_AVSL' || $old_stat eq 'OUT_AVSL' || $old_stat eq 'OUT_MIGRATED' ) );
    }

    return unless $req->{'request_id'};

## Output details about the request

    say "-----------------------------------------------------------------"                     if $verbose;
    say "* $req->{'request_id'} / $req->{'lf_number'}:  $req->{'title'} ($req->{'year'})"       if $verbose;
    say "\tAuthor:       $req->{'author'} / $req->{'imprint'} / $req->{'place_of_publication'}" if $verbose;
    say "\tISBN/ISSN:    $req->{'isbn_issn'}"                                                   if $verbose;
    say "\tRequest type: $req->{'request_type'}"                                                if $verbose;
    say "\tProc. time:   $req->{'processing_time'} ($req->{'processing_time_code'})"            if $verbose;
    say "\tDeliv. type:  $req->{'delivery_type'} ($req->{'delivery_type_code'})"                if $verbose;
    say "\tStatus:       $req->{'status'}"                                                      if $verbose;
    say "\tXstatus:      $req->{'xstatus'}"                                                     if $verbose;
    say "\tMessage:      $req->{'message'}"                                                     if $verbose;
    say "\tbib_id:       $req->{'bib_id'}"                                                      if $verbose;
    say "\tUser ID:      $req->{'user_id'}"                                                     if $verbose;

    my $receiving_library = $req->{'receiving_library'};
    say "\tReceiving library: $receiving_library->{'name'} ($receiving_library->{'library_code'})" if $verbose;

    say "\tRecipients:" if $verbose;
    my @recipients = @{ $req->{'recipients'} };
    foreach my $recip (@recipients) {
        print "\t\t$recip->{'library_code'} ($recip->{'library_id'}) | " if $verbose;
        print "Location: $recip->{'location'} | "                        if $verbose;
        if ( $recip->{'response'} ) {
            print "Response: $recip->{'response'} ($recip->{'response_date'}) | " if $verbose;
        }
        print "Active: $recip->{'is_active_library'}" if $verbose;
        print "\n"                                    if $verbose;
    }

    # Bail out if we are only testing
    if ($test) {
        say "We are in testing mode, so not saving any data" if $verbose;
        return;
    }

    my $biblionumber = 0;
    my $itemnumber;
    my $borrower = 0;
    my $status   = '';
    my $is_inlan = 0;

## Inlån (outgoing request) - We are requesting things from others, so we do not have a record for it

    # Direction: Refresh passes the direction the request already has. Otherwise outgoing
    # mode, or another library being the active one, means we are the requesting library.
    my $direction = $opts->{direction} || '';
    if (
        $direction eq 'IN'
        || ( !$direction
            && ( ( $mode && $mode eq 'outgoing' ) || ( $req->{'active_library'} ne $ill_config->{'libris_sigil'} ) ) )
        )
    {

        # The loan is requested by one of our own patrons, so we look up the borrowernumber from the cardnumber
        if ( $req->{'user_id'} && $req->{'user_id'} ne '' ) {
            my $userid = $req->{'user_id'};
            $userid =~ s/ //g;

            # FIXME Do more checking of the user_id?
            say "Looking for user_id=$userid" if $verbose;
            $borrower = Koha::Plugin::Com::OpenFifth::Libris::userid2borrower($userid);
        } else {

            # There is no userid, so use the unknown_patron
            $borrower = Koha::Patrons->find( { 'borrowernumber' => $ill_config->{'unknown_patron'} } );
            say "Borrower not found, using unknown_patron" if $verbose;
        }
        if ($borrower) {
            say "Borrower found:"           if $debug;
            say Dumper $borrower->unblessed if $debug;
        } else {

            # There is a user_id, but we could not find a borrower, so use unknown_patron
            say "Borrower not found, using unknown_patron" if $verbose;
            $borrower = Koha::Patrons->find( { 'borrowernumber' => $ill_config->{'unknown_patron'} } );
        }

        # Set the prefix
        $status   = 'IN_';
        $is_inlan = 1;

    } else {

## Utlån (incoming requests) - Others are requesting things from us, so we should have a record for it

        # Do we have a record identifier?
        if ( $req->{'bib_id'} && $req->{'bib_id'} ne '' ) {
            if ( $req->{'bib_id'} =~ m/^BIB/i ) {

                # We only have a made up biblio identifier (starting with BIB), so we use the dummy record
                $biblionumber = $ill_config->{'unknown_biblio'};
            } else {

                # Look for an actual bib record based on bib_id and MARC field 001
                $biblionumber = Koha::Plugin::Com::OpenFifth::Libris::recordid2biblionumber( $req->{'bib_id'} );
            }
        }

        # The loan was requested by another library, so we save or update data (from Libris) about the receiving library
        say "Looking for library_code=" . $receiving_library->{'library_code'} if $verbose;
        $borrower = Koha::Plugin::Com::OpenFifth::Libris::upsert_receiving_library(
            $ill_config,
            $receiving_library->{'library_code'}
        );
        say "Found borrowernumber=" . $borrower->borrowernumber if $verbose;

        # Set the prefix
        $status = 'OUT_';

    }

    # Translate from the literal status to a code
    my $status_code = Koha::Plugin::Com::OpenFifth::Libris::translate_status( $req->{'status'} );
    unless ( defined $status_code ) {
        warn "Libris order $req->{'lf_number'}: unknown status '" . ( $req->{'status'} // '' ) . "', skipping it\n";
        return;
    }
    $status .= $status_code;

## Save or update the request in Koha

    # Look for the Libris order number
    my $old_illrequest = Koha::ILL::Requests->find( { orderid => $req->{'lf_number'} } );
    if ( $old_illrequest and defined $old_illrequest->borrowernumber ) {

        # Patron is already connected to an old ill request
        $borrower = Koha::Patrons->find( $old_illrequest->borrowernumber );
    }

    # Home branch of created items
    my $homebranch;
    my $holdingbranch;
    if ( defined $ill_config->{'item_homebranch_equals_ill_branch'}
        && $ill_config->{'item_homebranch_equals_ill_branch'} == 1 )
    {
        $homebranch    = defined $ill_config->{'ill_branch'} ? $ill_config->{'ill_branch'} : $borrower->branchcode;
        $holdingbranch = defined $ill_config->{'ill_branch'} ? $ill_config->{'ill_branch'} : $borrower->branchcode;
    } else {
        $homebranch    = $borrower->branchcode;
        $holdingbranch = $borrower->branchcode;
    }

    # We have an old request, so we update it
    if ($old_illrequest) {
        say "Found an existing request with illrequest_id = " . $old_illrequest->illrequest_id if $verbose;

        # Check if we should skip this request
        if ( $old_illrequest->status eq 'IN_ANK' ) {
            warn "Request is already received";
            return;
        }

        # Update the record
        ( $biblionumber, $itemnumber ) = Koha::Plugin::Com::OpenFifth::Libris::upsert_record(
            $ill_config,    'update', $req, $homebranch,
            $holdingbranch, $old_illrequest
        );

        # Make a comment if the status changed
        if ( $status ne $old_illrequest->status ) {
            my $sg         = Koha::Plugin::Com::OpenFifth::Libris::status_graph();
            my $old_status = $sg->{ $old_illrequest->status }->{'name'};
            my $new_status = $sg->{$status}->{'name'};
            my $comment    = Koha::ILL::Comment->new(
                {
                    illrequest_id  => $old_illrequest->illrequest_id,
                    borrowernumber => $ill_config->{'libris_borrowernumber'},
                    comment        => "Status ändrad från $old_status till $new_status.",
                }
            );
            $comment->store();
            say "New status: $status" if $debug;
        }

        # Update the request
        $old_illrequest->status($status);
        $old_illrequest->medium( $req->{'media_type'} );
        $old_illrequest->orderid( $req->{'lf_number'} );    # Temporary fix for updating old requests
        $old_illrequest->biblio_id($biblionumber);
        say "Saving borrowernumber=" . $borrower->borrowernumber if $verbose;
        $old_illrequest->borrowernumber( $borrower->borrowernumber );

        # $old_illrequest->branchcode( $borrower->branchcode ); Could be edited manually
        $old_illrequest->store;
        say "Connected to biblionumber=$biblionumber" if $verbose;

        # Update the attributes
        Koha::Plugin::Com::OpenFifth::Libris::insert_or_update_attributes( $old_illrequest, $req );
        _record_sigil( $old_illrequest, $ill_config );

        # Check if there is a reserve, if not add one (only for Inlån and loans, not copies)
        if ( ( $is_inlan && $is_inlan == 1 ) && $req->{'media_type'} eq 'Lån' ) {
            my $res =
                Koha::Holds->find( { borrowernumber => $borrower->borrowernumber, biblionumber => $biblionumber } );
            if ($res) {
                say "Found an old reserve with reserve_id=", $res->reserve_id if $verbose;
            } else {
                say "Reserve NOT FOUND! Going to add one for branchcode=", $borrower->branchcode, " borrowernumber=",
                    $borrower->borrowernumber, " biblionumber=$biblionumber"
                    if $verbose;
                my $reserve_id;
                if ( C4::Context->preference("Version") > 20 ) {
                    if ( defined $ill_config->{'item_level_holds'} && $ill_config->{'item_level_holds'} == 1 ) {
                        $reserve_id = AddReserve(
                            {
                                branchcode     => $borrower->branchcode,
                                borrowernumber => $borrower->borrowernumber,
                                biblionumber   => $biblionumber,
                                itemnumber     => $itemnumber,
                            }
                        );
                    } else {
                        $reserve_id = AddReserve(
                            {
                                branchcode     => $borrower->branchcode,
                                borrowernumber => $borrower->borrowernumber,
                                biblionumber   => $biblionumber,
                            }
                        );
                    }
                } else {
                    $reserve_id = AddReserve( $borrower->branchcode, $borrower->borrowernumber, $biblionumber );
                }
                say "Reserve added with reserve_id=$reserve_id" if $verbose;
            }
        }

        # We do not have an old request, so we create a new one
    } else {

        # Create a record
        my $borrower_branchcode = '';
        if ($borrower) {
            $borrower_branchcode = $borrower->branchcode;
        }
        ( $biblionumber, $itemnumber ) = Koha::Plugin::Com::OpenFifth::Libris::upsert_record(
            $ill_config, 'insert', $req, $homebranch,
            $holdingbranch
        );

        # Create the request
        say "Going to create a new request" if $verbose;
        my $illrequest = Koha::ILL::Request->new;
        $illrequest->load_backend('Libris');
        my $backend_result = $illrequest->backend_create(
            {
                'orderid'        => $req->{'lf_number'},
                'borrowernumber' => $borrower->borrowernumber,
                'biblio_id'      => $biblionumber,
                'branchcode'     => $borrower->branchcode,
                'status'         => $status,
                'placed'         => '',
                'replied'        => '',
                'completed'      => '',
                'medium'         => $req->{'media_type'},
                'accessurl'      => '',
                'cost'           => '',
                'notesopac'      => '',
                'notesstaff'     => '',
                'backend'        => 'Libris',
                'stage'          => 'from_api',
            }
        );
        say Dumper $backend_result if $verbose;
        die "Could not create the request for order $req->{'lf_number'}: "
            . ( $backend_result->{message} || $backend_result->{status} || 'unknown error' ) . "\n"
            if $backend_result->{error};
        say "Created new request with illrequest_id = " . $illrequest->illrequest_id if $verbose;

        # Add attributes
        Koha::Plugin::Com::OpenFifth::Libris::insert_or_update_attributes( $illrequest, $req );
        _record_sigil( $illrequest, $ill_config );

        # Add a hold, but only for Inlån and for loans, not copies
        if ( $is_inlan && $is_inlan == 1 && $req->{'media_type'} eq 'Lån' ) {
            my $reserve_id;
            if ( C4::Context->preference("Version") > 20 ) {
                if ( defined $ill_config->{'item_level_holds'} && $ill_config->{'item_level_holds'} == 1 ) {
                    $reserve_id = AddReserve(
                        {
                            branchcode     => $borrower->branchcode,
                            borrowernumber => $borrower->borrowernumber,
                            biblionumber   => $biblionumber,
                            itemnumber     => $itemnumber,
                        }
                    );
                } else {
                    $reserve_id = AddReserve(
                        {
                            branchcode     => $borrower->branchcode,
                            borrowernumber => $borrower->borrowernumber,
                            biblionumber   => $biblionumber,
                        }
                    );
                }
            } else {
                $reserve_id = AddReserve( $borrower->branchcode, $borrower->borrowernumber, $biblionumber );
            }
            say "Reserve added with reserve_id=$reserve_id" if $verbose;
        }
    }

    return;
}

# Which of our libraries the request belongs to, for its settings later on. Kept as it was
# first recorded
sub _record_sigil {
    my ( $request, $ill_config ) = @_;
    return if $request->extended_attributes->find( { type => 'libris_sigil' } );
    Koha::Plugin::Com::OpenFifth::Libris::insert_or_update_attribute( $request, 'libris_sigil', $ill_config->{libris_sigil} );
    return;
}

1;

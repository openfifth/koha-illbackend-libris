package Koha::Plugin::Com::OpenFifth::Libris::Processor::Reminders;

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

use Koha::Checkouts;
use Koha::DateUtils qw( dt_from_string );
use Koha::ILL::Requests;
use Koha::ILL::Request::Attribute;
use Koha::ILL::Request::Attributes;
use Koha::Items;
use Koha::Notice::Messages;
use Koha::Notice::Templates;
use Koha::Patrons;
use C4::Context;
use C4::Letters;
use Koha::Plugin::Com::OpenFifth::Libris;
use parent qw(Koha::Plugin::Com::OpenFifth::Libris::Processor::Base);

=head1 NAME

Koha::Plugin::Com::OpenFifth::Libris::Processor::Reminders - Send reminders about received requests

=head1 DESCRIPTION

Sends the letters configured in C<reminders> (see F<docs/config.pod>) for
received requests (IN_ANK) that have not been checked out.

Options: C<skip_issues_check> - send reminders even if the item is checked out.

=cut

sub new {
    my ($class) = @_;
    return $class->SUPER::new('Reminders');
}

sub known_options { return qw( skip_issues_check ) }

sub run {
    my ( $self, $update, $options ) = @_;
    $options ||= {};
    my $verbose           = $options->{verbose};
    my $skip_issues_check = $options->{skip_issues_check};
    my $dry_run           = $options->{dry_run};

    print "Execution started at " . DateTime->now->iso8601 . "\n" if $verbose;

    my $ill_config = Koha::Plugin::Com::OpenFifth::Libris::load_config();
    my $reminders  = $ill_config->{'reminders'};

    # find received inter library loans
    my $receiveds = Koha::ILL::Requests->search(
        {
            status  => 'IN_ANK',
            backend => 'Libris',
        }
    );

    my $now = DateTime->now;

    my @errors;
    my $handle = sub {
        my ($received) = @_;
        my $type = Koha::ILL::Request::Attributes->find(
            {
                illrequest_id => $received->illrequest_id,
                type          => 'type'
            }
        );
        return unless $type;

        # Both this and the keys of the reminders setting are character strings
        $type = $type->value;

        return unless exists $reminders->{$type};

        # check if issued to patron
        my $item = Koha::Items->find( { biblionumber => $received->biblio_id } );
        unless ($item) {
            warn "illrequest_id="
                . $received->illrequest_id
                . ": no item on record "
                . ( $received->biblio_id // '' )
                . ", no reminder sent\n";
            return;
        }
        unless ($skip_issues_check) {
            my $issues = Koha::Checkouts->search(
                {
                    itemnumber     => $item->itemnumber,
                    borrowernumber => $received->borrowernumber,
                }
            );
            return if $issues->count;
        }

        # When was the request received? Letters configured in $illconfig->{'reminders}
        # will be based on this date
        my $date_received = Koha::ILL::Request::Attributes->search(
            {
                illrequest_id => $received->illrequest_id,
                type          => 'date_received'
            }
        )->next;
        return unless $date_received;

        $date_received = $date_received->value;

        # How many reminders have we sent so far? This will determine which letter
        # will be used.
        my $reminder_count = Koha::ILL::Request::Attributes->find(
            {
                illrequest_id => $received->illrequest_id,
                type          => 'notified_reminder_count'
            }
        );
        $reminder_count = $reminder_count ? $reminder_count->value : 0;

        my $sent_reminder = 0;

        # check if next reminder is defined
        if ( ref( $reminders->{$type} ) eq 'ARRAY'
            and scalar @{ $reminders->{$type} } > ($reminder_count) )
        {
            my $reminder = $reminders->{$type}->[$reminder_count];

            # has enough time passed to send next reminder?
            my $days_passed = dt_from_string($date_received)->delta_days($now)->in_units('days');

            if ( $days_passed >= $reminder->{'days_after'} ) {
                my $patron = Koha::Patrons->find( $received->borrowernumber );
                unless ($patron) {
                    warn "illrequest_id="
                        . $received->illrequest_id
                        . ": no patron "
                        . ( $received->borrowernumber // '' )
                        . ", no reminder sent\n";
                    return;
                }
                my $letter_code = $reminder->{'letter_code'};

                my $mtts = _find_effective_template(
                    {
                        module     => 'ill',
                        code       => $letter_code,
                        branchcode => $patron->branchcode,
                        lang       => $patron->lang,
                    }
                );

                unless ( $mtts->count ) {
                    warn 'No supported message transport types for ' . "letter '$letter_code'";
                }

                foreach my $mtt ( $mtts->as_list ) {
                    my $mtt_ok = eval {
                        my $absolute_mtt = $mtt->message_transport_type;
                        $absolute_mtt =~ s/notified_mtt_//g;

                        my $letter = C4::Letters::GetPreparedLetter(
                            module                 => 'ill',
                            letter_code            => $letter_code,
                            message_transport_type => $absolute_mtt,
                            branchcode             => $patron->branchcode,
                            lang                   => $patron->lang,
                            tables                 => {
                                'biblio',      $item->biblionumber,
                                'biblioitems', $item->biblionumber,
                                'borrowers',   $patron->borrowernumber,
                            },
                        );

                        unless ($dry_run) {
                            C4::Letters::EnqueueLetter(
                                {
                                    letter                 => $letter,
                                    borrowernumber         => $patron->borrowernumber,
                                    message_transport_type => $absolute_mtt,
                                }
                            );
                        }

                        $sent_reminder = 1;
                        print "sent '$letter_code' with '$absolute_mtt' to " . $patron->borrowernumber . "\n"
                            if $verbose;
                        1;
                    };
                    warn "illrequest_id="
                        . $received->illrequest_id
                        . ": reminder '$letter_code' could not be sent by "
                        . $mtt->message_transport_type . ": $@"
                        unless $mtt_ok;
                }

            }
        }
        if ( $sent_reminder && !$dry_run ) {
            my $notified_reminder_count = Koha::ILL::Request::Attributes->find(
                {
                    illrequest_id => $received->illrequest_id,
                    type          => 'notified_reminder_count'
                }
            );
            if ($notified_reminder_count) {
                Koha::ILL::Request::Attributes->find(
                    {
                        illrequest_id => $received->illrequest_id,
                        type          => 'notified_reminder_count'
                    }
                )->update( { value => ++$reminder_count } )->store;
            } else {
                Koha::ILL::Request::Attribute->new(
                    {
                        illrequest_id => $received->illrequest_id,
                        type          => 'notified_reminder_count',
                        value         => ++$reminder_count
                    }
                )->store;
            }
        }
    };
    foreach my $received ( $receiveds->as_list ) {
        next if eval { $handle->($received); 1 };
        my $error = $@;
        $error =~ s/\s+\z//;
        warn "illrequest_id=" . $received->illrequest_id . ": $error\n";
        push @errors, "illrequest_id=" . $received->illrequest_id . ": $error";
    }

    print "Execution ended at " . DateTime->now->iso8601 . "\n"                   if $verbose;
    die scalar(@errors) . " reminder(s) failed:\n" . join( "\n", @errors ) . "\n" if @errors;
    return;
}

# from Koha::Notice::Templates return all templates instead of first found
sub _find_effective_template {
    my ($params) = @_;

    $params = {%$params};    # don't modify original

    $params->{lang} = 'default'
        unless C4::Context->preference('TranslateNotices') && $params->{lang};

    my $only_my_library = C4::Context->only_my_library;
    if ( $only_my_library and $params->{branchcode} ) {
        $params->{branchcode} = C4::Context::mybranch();
    }
    $params->{branchcode} //= '';
    $params->{branchcode} = [ $params->{branchcode}, '' ];

    my $template = Koha::Notice::Templates->search( $params, { order_by => { -desc => 'branchcode' } } );

    if (   !$template->count
        && C4::Context->preference('TranslateNotices')
        && $params->{lang} ne 'default' )
    {
        $params->{lang} = 'default';
        $template = Koha::Notice::Templates->search( $params, { order_by => { -desc => 'branchcode' } } );
    }

    return $template;
}

1;

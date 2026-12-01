#!/usr/bin/perl

=pod

=head1 reminders

The Reminders processor: who gets which letter, when.

=cut

use Modern::Perl;
use utf8;
use DateTime;
use Test::More;

use t::lib::TestBuilder;
use Koha::Database;
use Koha::DateUtils qw( dt_from_string );
use Koha::ILL::Request::Attribute;
use Koha::Notice::Messages;
use Koha::Notice::Templates;
use lib 't/lib';
use LibrisTestHelper qw( libris_config reset_plugin_state );

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;
reset_plugin_state();

use_ok('Koha::Plugin::Com::OpenFifth::Libris::Processor::Reminders');
my $processor = Koha::Plugin::Com::OpenFifth::Libris::Processor::Reminders->new;

my $letter_code = 'LIBTESTREM';
Koha::Notice::Templates->search( { module => 'ill', code => $letter_code } )->delete;
$builder->build_object(
    {
        class => 'Koha::Notice::Templates',
        value => {
            module                 => 'ill',   code    => $letter_code,     branchcode => '', lang => 'default',
            message_transport_type => 'email', content => 'Lämna tillbaka', title      => 'Påminnelse', is_html => 0
        },
    }
);

libris_config(
    {
        reminders => {
            Lån =>
                [ { days_after => 7, letter_code => $letter_code }, { days_after => 14, letter_code => $letter_code } ]
        }
    }
);

my $item    = $builder->build_sample_item;
my $patron  = $builder->build_object( { class => 'Koha::Patrons', value => { email => 'patron@example.org' } } );
my $request = $builder->build_object(
    {
        class => 'Koha::ILL::Requests',
        value => {
            backend   => 'Libris', status => 'IN_ANK', borrowernumber => $patron->borrowernumber,
            biblio_id => $item->biblionumber
        }
    }
);

sub set_attr {
    my ( $t, $v ) = @_;
    my $a = $request->extended_attributes->find( { type => $t } );
    $a
        ? $a->value($v)->store
        : Koha::ILL::Request::Attribute->new( { illrequest_id => $request->id, type => $t, value => $v } )->store;
}

sub messages {
    Koha::Notice::Messages->search( { borrowernumber => $patron->borrowernumber, letter_code => $letter_code } )->count;
}

sub count_attr {
    my $a = $request->extended_attributes->find( { type => 'notified_reminder_count' } );
    $a ? $a->value : 0;
}

set_attr( type => 'Lån' );
my $now = DateTime->now;
set_attr( date_received => $now->clone->subtract( days => 3 )->ymd );

$processor->run( undef, {} );
is( messages(), 0, 'No reminder before days_after has passed' );

set_attr( date_received => $now->clone->subtract( days => 8 )->ymd );
$processor->run( undef, { dry_run => 1 } );
is( messages(),   0, 'dry_run sends nothing' );
is( count_attr(), 0, '... and does not count a reminder' );

$processor->run( undef, {} );
is( messages(),   1, 'The first reminder is sent when days_after has passed' );
is( count_attr(), 1, '... and counted' );

$processor->run( undef, {} );
is( messages(), 1, 'It is not sent again before the second reminder is due' );

set_attr( date_received => $now->clone->subtract( days => 15 )->ymd );
$processor->run( undef, {} );
is( messages(),   2, 'The second reminder is sent when its time has come' );
is( count_attr(), 2, '... and counted' );

$processor->run( undef, {} );
is( messages(), 2, 'No more reminders than configured' );

# A checked out item is not reminded about, unless asked
set_attr( notified_reminder_count => 0 );
$builder->build_object(
    {
        class => 'Koha::Checkouts',
        value => { borrowernumber => $patron->borrowernumber, itemnumber => $item->itemnumber }
    }
);
$processor->run( undef, {} );
is( messages(), 2, 'Nothing is sent for an item that is checked out to the patron' );
$processor->run( undef, { skip_issues_check => 1 } );
is( messages(), 3, '... unless skip_issues_check is set' );

# Types without reminders
set_attr( type                    => 'Kopia' );
set_attr( notified_reminder_count => 0 );
$processor->run( undef, { skip_issues_check => 1 } );
is( messages(), 3, 'A type with no reminders configured gets none' );

# A request whose record has no item is reported, and does not stop the others
{
    my $no_item = $builder->build_object(
        {
            class => 'Koha::ILL::Requests',
            value => {
                backend   => 'Libris', status => 'IN_ANK', borrowernumber => $patron->borrowernumber,
                biblio_id => $builder->build_sample_biblio->biblionumber
            }
        }
    );
    Koha::Items->search( { biblionumber => $no_item->biblio_id } )->delete;
    Koha::ILL::Request::Attribute->new( { illrequest_id => $no_item->id, type => $_->[0], value => $_->[1] } )->store
        for ( [ type => 'Lån' ], [ date_received => $now->clone->subtract( days => 30 )->ymd ] );
    my @w;
    local $SIG{__WARN__} = sub { push @w, @_ };
    set_attr( type                    => 'Lån' );
    set_attr( notified_reminder_count => 0 );
    $request->extended_attributes->find( { type => 'date_received' } )
        ->value( $now->clone->subtract( days => 8 )->ymd )->store;
    Koha::Checkouts->search( { itemnumber => $item->itemnumber } )->delete;
    my $before = messages();
    $processor->run( undef, {} );
    like( "@w", qr/illrequest_id=@{[ $no_item->id ]}: no item on record/, 'A request without an item is reported' );
    is( messages(), $before + 1, '... and the other request still gets its reminder' );
}

# Requests of other ILL backends are not reminded about
{
    my $foreign = $builder->build_object(
        {
            class => 'Koha::ILL::Requests',
            value => {
                backend   => 'SomeOtherBackend', status => 'IN_ANK', borrowernumber => $patron->borrowernumber,
                biblio_id => $item->biblionumber
            }
        }
    );
    Koha::ILL::Request::Attribute->new( { illrequest_id => $foreign->id, type => $_->[0], value => $_->[1] } )->store
        for ( [ type => 'Lån' ], [ date_received => $now->clone->subtract( days => 30 )->ymd ] );
    my $before = messages();
    $processor->run( undef, {} );
    is( messages(), $before, 'A request of another backend with the same status gets no reminder' );
}

$schema->storage->txn_rollback;
done_testing();

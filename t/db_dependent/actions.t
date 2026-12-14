#!/usr/bin/perl

=pod

=head1 actions

The staff actions Koha's ILL module calls on the backend: set_status_read,
respond, confirm, cancel, status, receive and renew.

=cut

use Modern::Perl;
use utf8;
use DateTime;
use HTTP::Response;
use Test::More;
use Test::MockModule;

use t::lib::TestBuilder;
use t::lib::Mocks;
use C4::Context;
use Koha::Account::Lines;
use Koha::Biblios;
use Koha::Checkout;
use Koha::Database;
use Koha::ILL::Comments;
use Koha::ILL::Request::Attribute;
use Koha::ILL::Requests;
use Koha::Items;
use Koha::Notice::Messages;
use lib 't/lib';
use LibrisTestHelper qw( plugin libris_config reset_plugin_state );

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;
reset_plugin_state();

my $ns        = 'Koha::Plugin::Com::OpenFifth::Libris';
my $plugin    = plugin();
my $config    = libris_config();
my $librarian = $builder->build_object( { class => 'Koha::Patrons', value => { flags => 1 } } );
t::lib::Mocks::mock_userenv( { patron => $librarian } );

sub make_request {
    my ( $status, $attr, $extra ) = @_;
    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
    my $biblio = $builder->build_sample_biblio;
    my $item   = $builder->build_sample_item(
        {
            biblionumber => $biblio->biblionumber, barcode => undef, itype => $config->{ill_itemtype},
            library      => $config->{ill_branch}
        }
    );
    $item->barcode(undef)->store;
    my $request = $builder->build_object(
        {
            class => 'Koha::ILL::Requests',
            value => {
                backend   => 'Libris',              status     => $status, borrowernumber => $patron->borrowernumber,
                biblio_id => $biblio->biblionumber, branchcode => $config->{ill_branch}, %{ $extra || {} }
            },
        }
    );
    my %a = (
        title          => 'Räkna med Åsa', author => 'Öberg',       lf_number => '5001', media_type => 'Lån',
        active_library => 'Zzz',           status => 'Uteliggande', %{ $attr || {} }
    );
    Koha::ILL::Request::Attribute->new( { illrequest_id => $request->id, type => $_, value => $a{$_} } )->store
        for sort keys %a;
    return ( $request, $patron, $biblio, $item );
}
sub attr { my ( $r, $t ) = @_; my $a = $r->extended_attributes->find( { type => $t } ); $a ? $a->value : undef }

# --- Libris calls are mocked
my $libris = Test::MockModule->new($ns);
my ( @updates, $outcome );
$outcome = HTTP::Response->new( 200, 'OK' );
$libris->redefine( _update_libris =>
        sub { my ( $request, $action, $extra ) = @_; push @updates, [ $action, $extra // '' ]; return $outcome } );

# --- set_status_read
my ($req) = make_request('IN_UTEL');
my $r = $plugin->set_status_read( { request => $req } );
is_deeply( \@updates, [ [ 'read', '' ] ], 'set_status_read tells Libris the request is read' );
is( $r->{error}, 0, '... and reports success' );
$outcome = HTTP::Response->new( 500, 'Server Error' );
$r       = $plugin->set_status_read( { request => $req } );
is( $r->{error}, 1, 'A Libris error is reported' );
like( $r->{message}, qr/500/, '... with the status line' );
is( $r->{stage}, 'error', '... at stage error' );
$outcome = HTTP::Response->new( 200, 'OK' );

# --- requests to us are refused: they are supply requests
{
    my ($to_us) = make_request('OUT_UTEL');
    @updates = ();
    foreach my $call ( [ set_status_read => {} ], [ respond => { stage => 'response', response_id => 2 } ] ) {
        my ( $method, $other ) = @$call;
        my $res = $plugin->$method( { request => $to_us, other => $other } );
        is( $res->{error}, 1, "$method refuses a request to us" );
        is( $res->{message}, 'Requests to us are handled under Supply requests', '... saying where they are handled' );
    }
    is_deeply( \@updates, [], '... and does not talk to Libris' );
}

# --- respond
$r = $plugin->respond( { request => $req, other => {} } );
is( $r->{stage}, 'form', 'respond shows the form first' );
is_deeply(
    [ @$r{qw( title author lf_number )} ], [ 'Räkna med Åsa', 'Öberg', '5001' ],
    '... with the request details'
);

@updates = ();
$r       = $plugin->respond(
    {
        request => $req,
        other   => { stage => 'response', response_id => 2, added_response => 'Hej & hå = ok', may_reserve => 0 }
    }
);
is( $r->{error},    0,          'A response is sent' );
is( $updates[0][0], 'response', '... as the response action' );
is(
    $updates[0][1], '&response_id=2&added_response=Hej%20%26%20h%C3%A5%20%3D%20ok&may_reserve=0',
    '... with the free text URL-encoded'
);
$outcome = HTTP::Response->new( 500, 'Server Error' );
is(
    $plugin->respond( { request => $req, other => { stage => 'response' } } )->{error}, 1,
    'A Libris error when responding is reported'
);
$outcome = HTTP::Response->new( 200, 'OK' );

# --- Libris errors (a die, not just a bad HTTP status) become an error result, not a 500
{
    my $dies = Test::MockModule->new($ns);
    $dies->redefine( _update_libris => sub { die "Libris GET http://x failed: 503 Unavailable\n" } );
    local $SIG{__WARN__} = sub { };
    my $res = $plugin->set_status_read( { request => $req } );
    is( $res->{error}, 1, 'set_status_read reports a Libris failure as an error' );
    like( $res->{message}, qr/503 Unavailable/, '... with the reason' );
    $res = $plugin->respond( { request => $req, other => { stage => 'response' } } );
    is( $res->{error}, 1, 'respond reports a Libris failure as an error' );
    like( $res->{message}, qr/503 Unavailable/, '... with the reason' );
}

# --- confirm
is( $plugin->confirm( { other => {} } )->{stage},                      'form',     'confirm shows a form' );
is( $plugin->confirm( { other => { stage => 'response' } } )->{stage}, 'response', '... then answers' );

# --- cancel
my ($no_status) = make_request( 'IN_UTEL', { status => '' } );
$no_status->extended_attributes->find( { type => 'status' } )->delete;
$r = $plugin->cancel( { request => $no_status } );
is( $r->{status}, 'unknown_request', 'A request without a status can not be cancelled' );
$r = $plugin->cancel( { request => $req } );
is( $r->{error},                                   0,          'A request with a status can be cancelled' );
is( Koha::ILL::Requests->find( $req->id )->status, 'REQREV',   '... and is marked reverted' );
is( attr( $req, 'status' ),                        'Reverted', '... also in its attributes' );

# --- status
$r = $plugin->status( { request => $no_status, other => {} } );
is( $r->{status}, 'unknown_request', 'status of a request without a status is an error' );
($req) = make_request('IN_UTEL');
$r = $plugin->status( { request => $req, other => { stage => 'init' } } );
is( $r->{value}{lf_number}, '5001', 'status shows the request attributes' );
is(
    $plugin->status( { request => $req, other => { stage => 'status' } } )->{next}, 'illlist',
    '... then returns to the list'
);
is(
    $plugin->status( { request => $req, other => { stage => 'nonsense' } } )->{status}, 'unknown_stage',
    'An invalid stage is an error'
);

# --- receive: the form
my ( $request, $patron, $biblio, $item ) = make_request('IN_UTEL');
$r = $plugin->receive( { request => $request, other => {} } );
is( $r->{stage},       'form',        'receive shows the form first' );
is( $r->{letter_code}, 'ILL_ANK_LAN', '... with the loan letter' );
is( $r->{type},        'Lån',         '... and the request type' );
my ($copy_form) = make_request( 'IN_UTEL', { media_type => 'Kopia' } );
is(
    $plugin->receive( { request => $copy_form, other => {} } )->{letter_code}, 'ILL_ANK_KOPIA',
    'A copy gets the copy letter'
);

# --- receive and renew forms: the default fee type and description come from the configuration
libris_config( { ill_charge_type => 'LOST', ill_charge_description => 'Fjärrlånsavgift' } );
$r = $plugin->receive( { request => $request, other => {} } );
is( $r->{ill_charge_type},        'LOST',            'receive preselects the default fee type' );
is( $r->{ill_charge_description}, 'Fjärrlånsavgift', '... and fills in the default fee description' );

# --- receive: a loan
my $other_patron = $builder->build_object( { class => 'Koha::Patrons' } );
$config  = libris_config( { date_due_period => 'due_date_max' } );
@updates = ();
$r       = $plugin->receive(
    {
        request => $request,
        other   => {
            stage => 'receive', type => 'Lån', borrowernumber => $other_patron->borrowernumber, active_library => 'Tst',
            due_date_guar          => '2026-12-24', due_date_max => '2027-01-24', ill_barcode => 'LIBBARCODE1',
            ill_charge             => '25.50',
            ill_charge_type        => $builder->build_object( { class => 'Koha::Account::DebitTypes' } )->code,
            ill_charge_description => 'Avgift',
            send_email             => 1, letter_code => 'ILL_ANK_LAN', email_title => 'Fjärrlån är här',
            email_content          => 'Hämta det',
        },
    }
);
my $received = Koha::ILL::Requests->find( $request->id );
is( $r->{stage},                         'commit',                      'Receiving a loan commits' );
is( $received->status,                   'IN_ANK',                      'The loan is received (IN_ANK)' );
is( $received->borrowernumber,           $other_patron->borrowernumber, '... for the patron chosen on the form' );
is( attr( $received, 'active_library' ), 'Tst',                         '... with the new active library' );
is( attr( $received, 'due_date_guar' ),  '2026-12-24',                  'The guaranteed due date is saved' );
is( attr( $received, 'due_date_max' ),   '2027-01-24',                  '... and the maximum one' );
like( $received->due_date, qr/^2027-01-24/, 'date_due_period decides which one is the due date of the request' );
ok( attr( $received, 'date_received' ), 'The date received is saved' );
is( Koha::Items->find( $item->itemnumber )->barcode, 'LIBBARCODE1', 'The barcode is put on the item' );
my $fee =
    Koha::Account::Lines->search( { borrowernumber => $other_patron->borrowernumber, note => $request->id } )->next;
is( $fee && $fee->amount + 0, 25.5, 'The fee is charged' );
is( Koha::Notice::Messages->search( { borrowernumber => $other_patron->borrowernumber, subject => 'Fjärrlån är här' } )
        ->count, 1, 'The email is queued' );

# a barcode already on the item is kept
my ( $request2, undef, undef, $item2 ) = make_request('IN_UTEL');
$item2->barcode('KEEPME')->store;
$plugin->receive(
    {
        request => $request2,
        other   => {
            stage => 'receive', type => 'Lån', borrowernumber => $request2->borrowernumber, active_library => 'Tst',
            ill_barcode => 'NEWONE'
        }
    }
);
is( Koha::Items->find( $item2->itemnumber )->barcode, 'KEEPME', 'An existing barcode is not replaced' );

# --- receive: a copy
my ($copy) = make_request( 'IN_UTEL', { media_type => 'Kopia' }, { medium => 'Kopia' } );
$plugin->receive(
    {
        request => $copy,
        other   =>
            { stage => 'receive', type => 'Kopia', borrowernumber => $copy->borrowernumber, active_library => 'Tst' }
    }
);
is( Koha::ILL::Requests->find( $copy->id )->status, 'IN_ANK', 'A received copy is IN_ANK (it is closed later)' );

# The patron's "last seen" for article copies, when the library asks for it
{
    my @seen;
    my $patrons = Test::MockModule->new('Koha::Patron');
    $patrons->redefine( update_lastseen => sub { push @seen, [ $_[0]->borrowernumber, $_[1] ] } );

    my $receive = sub {
        my ( $setting, $type ) = @_;
        libris_config( { close_article_request_on_receive => 0, update_lastseen_for_articlecopies => $setting } );
        @seen = ();
        my ( $request ) = make_request( 'IN_UTEL', { media_type => $type }, { medium => $type } );
        $plugin->receive(
            {
                request => $request,
                other   => { stage => 'receive', type => $type, borrowernumber => $request->borrowernumber, active_library => 'Tst' }
            }
        );
        return $request;
    };

    my $seen_request = $receive->( 1, 'Kopia' );
    is_deeply( \@seen, [ [ $seen_request->borrowernumber, 'article' ] ], 'Receiving a copy records the patron as active' );
    $receive->( 0, 'Kopia' );
    is_deeply( \@seen, [], '... unless that is switched off' );
    $receive->( 1, 'Lån' );
    is_deeply( \@seen, [], '... and not for a loan' );
}

$config = libris_config( { close_article_request_on_receive => 1 } );
my ( $copy2, undef, $copy2_biblio ) = make_request( 'IN_UTEL', { media_type => 'Kopia' }, { medium => 'Kopia' } );
t::lib::Mocks::mock_preference(
    'AnonymousPatron',
    $builder->build_object( { class => 'Koha::Patrons' } )->borrowernumber
);
$plugin->receive(
    {
        request => $copy2,
        other   =>
            { stage => 'receive', type => 'Kopia', borrowernumber => $copy2->borrowernumber, active_library => 'Tst' }
    }
);
is(
    Koha::ILL::Requests->find( $copy2->id )->status, 'IN_AVSL',
    'close_article_request_on_receive closes a received copy'
);
ok( !Koha::Biblios->find( $copy2_biblio->biblionumber ), '... and removes its record' );

# --- renew
$config = libris_config( { date_due_period => 'due_date_guar' } );
my ($no_stat) = make_request( 'IN_UTL', { status => '' } );
$no_stat->extended_attributes->find( { type => 'status' } )->delete;
is(
    $plugin->renew( { request => $no_stat, other => {} } )->{status}, 'not_renewed',
    'A request without a status can not be renewed'
);
my ( $loan, $loan_patron, undef, $loan_item ) = make_request('IN_UTL');
$r = $plugin->renew( { request => $loan, other => {} } );
is( $r->{stage},     'form', 'renew shows the form first' );
is( $r->{lf_number}, '5001', '... with the request details' );
my $checkout = Koha::Checkout->new(
    {
        borrowernumber => $loan_patron->borrowernumber, itemnumber => $loan_item->itemnumber,
        branchcode => $config->{ill_branch}, issuedate => DateTime->now, date_due => DateTime->now->add( days => 14 )
    }
)->store;
my $renewals = Test::MockModule->new('C4::Circulation');
my @renewed;
$renewals->redefine( AddRenewal => sub { push @renewed, $_[0] } );
$r = $plugin->renew(
    { request => $loan, other => { stage => 'renew', due_date_guar => '2027-02-01', comment => 'Förnyat' } } );
is( $r->{stage},               'commit',     'Renewing commits' );
is( scalar(@renewed),          1,            '... and renews the checkout' );
is( $renewed[0]{datedue}->ymd, '2027-02-01', '... to the guaranteed due date' );
is( Koha::ILL::Comments->search( { illrequest_id => $loan->id } )->next->comment, 'Förnyat', 'A comment is saved' );

# --- _save_due_date
my $save = $ns->can('_save_due_date');
my ($sd) = make_request('IN_ANK');
is( $save->( $sd, {}, 'due_date_guar', '' ), undef, 'An empty date is ignored' );
$save->( $sd, {}, 'due_date_guar', '2027-03-01' );
$save->( $sd, {}, 'due_date_guar', '2027-03-05' );
is( $sd->extended_attributes->search( { type => 'due_date_guar' } )->count, 1, 'Saving a date again updates it' );
is( attr( $sd, 'due_date_guar' ),                                           '2027-03-05', '... to the new value' );

$schema->storage->txn_rollback;
done_testing();

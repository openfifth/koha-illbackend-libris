#!/usr/bin/perl

=pod

=head1 process_requests

Creating and updating Koha ILL requests from the data the Libris API returns:
requests we place (IN_). Requests we receive (OUT_) are the supply driver's and are skipped.

=cut

use Modern::Perl;
use utf8;
use Test::More;
use Test::MockModule;

use t::lib::TestBuilder;
use Koha::Database;
use Koha::Holds;
use Koha::ILL::Comments;
use Koha::ILL::Request::Attribute;
use Koha::ILL::Requests;
use Koha::Items;
use Koha::Patrons;
use lib 't/lib';
use LibrisTestHelper qw( libris_config sample_request reset_plugin_state );

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;
reset_plugin_state();

use_ok('Koha::Plugin::Com::OpenFifth::Libris::Processor::Base');
my $processor = Koha::Plugin::Com::OpenFifth::Libris::Processor::Base->new('Test');

my $patron = $builder->build_object( { class => 'Koha::Patrons', value => { cardnumber => 'LIBTESTCARD2' } } );
libris_config( { subfields_for_942 => { n => 1 } } );
my $config = $processor->config_for_sigil('Tst');

sub process {
    my ( $req, $opts ) = @_;
    $processor->process_requests( $config, { count => 1, ill_requests => [$req] }, $opts );
}
sub request { Koha::ILL::Requests->find( { orderid => shift } ) }
sub attr    { my ( $r, $t ) = @_; my $a = $r->extended_attributes->find( { type => $t } ); $a ? $a->value : undef }

# --- A request we placed: new
process( sample_request( { user_id => 'LIBTESTCARD2' } ), { mode => 'outgoing' } );
my $request = request('9001');
ok( $request, 'A request is created' );
is( $request->status,         'IN_UTEL',               'Status is IN_ plus the translated Libris status' );
is( $request->backend,        'Libris',                'Backend is Libris' );
is( $request->borrowernumber, $patron->borrowernumber, 'The patron is found from user_id (cardnumber)' );
is( $request->medium,         'Lån',                   'Medium is the media type' );

my $items = Koha::Items->search( { biblionumber => $request->biblio_id } );
is( $items->count, 1, 'An item is created' );
my $item = $items->next;
is( $item->itype,          $config->{ill_itemtype}, '... with the ILL item type' );
is( $item->itemcallnumber, 'Fjärrlån',              '... and the ILL call number' );
is(
    Koha::Holds->search( { biblionumber => $request->biblio_id, borrowernumber => $patron->borrowernumber } )->count,
    1, 'A hold is placed for the patron'
);
like( $request->biblio->metadata->record->subfield( '942', 'n' ), qr/^1$/, 'subfields_for_942 are added to 942' );

is( attr( $request, 'lf_number' ),                 '9001',     'lf_number is saved as an attribute' );
is( attr( $request, 'requesting_library' ),        'Tst',      '... and requesting_library' );
is( attr( $request, 'type' ),                      'Lån',      'media_type is also saved as "type"' );
is( attr( $request, 'receiving_library_name' ),    'Testbib',  'receiving_library is flattened into attributes' );
is( attr( $request, 'recipients_1_library_code' ), 'Zzz',      'recipients are flattened into attributes' );
is( attr( $request, 'author' ),                    'Öberg, Ä', 'Non-ASCII attribute values are kept' );

# --- The same request again, with a new status: updated, not duplicated
process( sample_request( { user_id => 'LIBTESTCARD2', status => 'Levererad' } ), { mode => 'outgoing' } );
is( Koha::ILL::Requests->search( { orderid => '9001' } )->count, 1, 'The same order does not create a second request' );
is( request('9001')->status,                                               'IN_LEV', 'The status is updated' );
is( Koha::Holds->search( { biblionumber => $request->biblio_id } )->count, 1,        'No second hold is placed' );
my $comments = Koha::ILL::Comments->search( { illrequest_id => $request->illrequest_id } );
is( $comments->count, 1, 'A comment is added when the status changes' );
like( $comments->next->comment, qr/Status ändrad från .* till .*/, '... naming both statuses' );

# --- Finished requests are left alone
request('9001')->status('IN_AVSL')->store;
process( sample_request( { user_id => 'LIBTESTCARD2', status => 'Uteliggande' } ), { mode => 'outgoing' } );
is( request('9001')->status, 'IN_AVSL', 'A closed request (IN_AVSL) is not touched' );

# --- Dry run, and requests without a request_id
process(
    sample_request( { lf_number => '9002', request_id => 'Tst-9002', user_id => 'LIBTESTCARD2' } ),
    { mode => 'outgoing', dry_run => 1 }
);
ok( !request('9002'), 'dry_run saves nothing' );
process( sample_request( { lf_number => '9003', request_id => '' } ), { mode => 'outgoing' } );
ok( !request('9003'), 'A request without request_id is skipped' );

# --- Direction: another library being active makes it ours (IN_) without outgoing mode
process(
    sample_request(
        { lf_number => '9004', request_id => 'Tst-9004', user_id => 'LIBTESTCARD2', active_library => 'Zzz' }
    ),
    { mode => 'recent' }
);
is( request('9004')->status, 'IN_UTEL', 'Another active library means we placed the request (IN_)' );

# ... and the direction can be forced, as Refresh does
process(
    sample_request(
        { lf_number => '9005', request_id => 'Tst-9005', user_id => 'LIBTESTCARD2', active_library => 'Tst' }
    ),
    { mode => 'recent', direction => 'IN' }
);
is( request('9005')->status, 'IN_UTEL', 'direction => IN overrides what the data says' );

# --- A request to us (OUT_) is the supply driver's: nothing is written here
my @library_lookups;
my $libris = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris');
$libris->redefine(
    get_data => sub {
        push @library_lookups, [@_];
        return {
            libraries => [
                { name => 'Testbib', address1 => 'Gatan 1', address2 => 'Hus', city => 'Stad', zip_code => '12345' }
            ]
        };
    }
);
my $lib_code = 'LIBTESTZ' . int( rand(100000) );    # not a library that is in the database already
my $to_us    = sub {
    sample_request(
        {
            lf_number         => '9006', request_id => 'Tst-9006', active_library => 'Tst', bib_id => '',
            receiving_library => { name => 'Testbib', library_code => $lib_code }
        }
    );
};
my ( $requests_before, $biblios_before_out, $patrons_before ) =
    ( Koha::ILL::Requests->search->count, Koha::Biblios->search->count, Koha::Patrons->search->count );
process( $to_us->(), { mode => 'recent' } );
ok( !request('9006'), 'A request to us does not become an ILL request' );
is( Koha::ILL::Requests->search->count, $requests_before,   '... no request is written' );
is( Koha::Biblios->search->count,       $biblios_before_out, '... no record is written' );
is( Koha::Patrons->search->count,       $patrons_before,     '... and no patron' );
ok( !Koha::Patrons->find( { cardnumber => $lib_code } ), 'The receiving library is not added as a patron' );
is( scalar @library_lookups, 0, '... Libris is not asked about it' );

# The direction can be forced too, and Remitterad is no different
my $remitted = sample_request(
    {
        lf_number         => '9007', request_id => 'Tst-9007', active_library => 'Tst', bib_id => '', status => 'Remitterad',
        receiving_library => { name => 'Testbib', library_code => $lib_code }
    }
);
process( $remitted, { mode => 'outgoing', direction => 'OUT' } );
ok( !request('9007'), 'direction => OUT is skipped too' );
is( $processor->_process_request( $config, $to_us->(), { mode => 'recent' } ), 'supply', 'the answer is supply' );
{
    my $out = '';
    open my $fh, '>', \$out or die $!;
    my $old = select $fh;
    process( $to_us->(),                         { mode => 'recent', verbose => 1 } ) for 1;
    process( $remitted,                          { mode => 'recent' } );
    select $old;
    close $fh;
    like( $out, qr/^1 request\(s\) to us skipped: handled by the supply driver$/m, 'verbose says how many were skipped' );
}
is( scalar @library_lookups, 0, '... still without asking Libris' );

# A legacy row that was not migrated is left alone, whatever its status
{
    my $legacy = $builder->build_object(
        { class => 'Koha::ILL::Requests', value => { backend => 'Libris', status => 'OUT_UTEL', orderid => '9008' } } );
    process( { %$remitted, lf_number => '9008', status => 'Levererad', title => 'Annan titel' }, { mode => 'recent' } );
    is( request('9008')->status, 'OUT_UTEL', 'An unmigrated legacy request to us is not updated' );
}

# A request that was migrated to a supply request (OUT_MIGRATED) is never touched by the import
{
    my $r = $builder->build_object(
        { class => 'Koha::ILL::Requests', value => { backend => 'Libris', status => 'OUT_MIGRATED', orderid => '9007' } } );
    Koha::ILL::Request::Attribute->new( { illrequest_id => $r->id, type => 'title', value => 'Titel' } )->store;
    my $snapshot = sub {
        my $row = request('9007');
        return {
            status     => $row->status,
            borrower   => $row->borrowernumber,
            biblio     => $row->biblio_id,
            attributes => { map { $_->type => $_->value } $row->extended_attributes->as_list },
            comments   => Koha::ILL::Comments->search( { illrequest_id => $row->illrequest_id } )->count,
        };
    };
    my $before = $snapshot->();
    process( { %$remitted, status => 'Levererad', title => 'Annan titel' }, { mode => 'recent' } );
    is_deeply( $snapshot->(), $before, 'A migrated request (OUT_MIGRATED) is not touched: status, attributes and comments are unchanged' );
}

# The receiving library helper itself is unchanged: not added twice, and only changed if update_library_data is 1
my $library = Koha::Plugin::Com::OpenFifth::Libris::upsert_receiving_library( $config, $lib_code );
$libris->redefine( get_data => sub { return { libraries => [ { name => 'Nytt namn', address1 => 'Gatan 2' } ] } } );
my $call = sub { Koha::Plugin::Com::OpenFifth::Libris::upsert_receiving_library( $config, $lib_code ) };
is( $call->()->borrowernumber, $library->borrowernumber, 'An existing library is found, not added again' );
is( $call->()->surname,        'Testbib',                '... and left alone when update_library_data is not set' );
$config->{update_library_data} = 1;
is( $call->()->surname, 'Nytt namn', '... but updated when update_library_data is 1' );

# --- A status Koha does not know is skipped with a warning, not stored as a broken status
{
    my @w;
    local $SIG{__WARN__} = sub { push @w, @_ };
    process(
        sample_request(
            { lf_number => '9010', request_id => 'Tst-9010', user_id => 'LIBTESTCARD2', status => 'Helt ny status' }
        ),
        { mode => 'outgoing' }
    );
    ok( !request('9010'), 'A request with a status Koha does not know is not created' );
    like(
        "@w", qr/Libris order 9010: unknown status 'Helt ny status'/,
        '... and the warning names the order and the status'
    );
}

# --- One request that fails does not stop the others, and leaves nothing behind
{
    my $fail = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris');
    my $real = Koha::Plugin::Com::OpenFifth::Libris->can('upsert_record');
    $fail->redefine(
        upsert_record => sub {
            my ( $c, $action, $req ) = @_;
            die "no space left\n" if $req->{lf_number} eq '9011';
            return $real->(@_);
        }
    );
    my $biblios_before = Koha::Biblios->search->count;
    my $good           = sample_request( { lf_number => '9012', request_id => 'Tst-9012', user_id => 'LIBTESTCARD2' } );
    my $bad            = sample_request( { lf_number => '9011', request_id => 'Tst-9011', user_id => 'LIBTESTCARD2' } );
    my @w;
    local $SIG{__WARN__} = sub { push @w, @_ };
    eval {
        $processor->process_requests(
            $config, { count => 2, ill_requests => [ $bad, $good ] },
            { mode => 'outgoing' }
        );
    };
    like(
        $@, qr/1 of 2 requests could not be saved:\norder 9011: no space left/,
        'The failure is reported at the end, with the order'
    );
    ok( request('9012'),  'The request after the failing one is still saved' );
    ok( !request('9011'), 'The failing request is not saved' );
    is(
        Koha::Biblios->search->count, $biblios_before + 1,
        'No record is left behind for the failing request (only the good one added one)'
    );
    like( "@w", qr/Libris order 9011 could not be saved/, 'It is also warned about as it happens' );
}

# --- A request whose request fails to be created rolls back its record and item
{
    my $m = Test::MockModule->new('Koha::ILL::Request');
    $m->redefine( backend_create => sub { return { error => 1, status => 'x', message => 'Cannot create' } } );
    my ( $biblios, $items ) = ( Koha::Biblios->search->count, Koha::Items->search->count );
    local $SIG{__WARN__} = sub { };
    eval {
        process(
            sample_request( { lf_number => '9013', request_id => 'Tst-9013', user_id => 'LIBTESTCARD2' } ),
            { mode => 'outgoing' }
        );
    };
    like(
        $@, qr/Could not create the request for order 9013: Cannot create/,
        'A failed backend_create is an error, not ignored'
    );
    is_deeply(
        [ Koha::Biblios->search->count, Koha::Items->search->count ], [ $biblios, $items ],
        '... and the record and item made for it are rolled back'
    );
}

$schema->storage->txn_rollback;
done_testing();

package LibrisTestHelper;

# Shared setup for the database dependent tests. Everything created here
# lives in the caller's transaction (txn_begin/txn_rollback).

use Modern::Perl;
use utf8;
use Exporter 'import';
our @EXPORT_OK = qw(
    plugin libris_config sample_request reset_plugin_state
    fixture supply_framework_or_skip mock_client ensure_supply_tables supply_driver unregister_supply_driver
);

use File::Basename qw( dirname );
use JSON qw( decode_json );
use Test::MockModule;
use Test::More ();

use Koha::Database;
use t::lib::TestBuilder;
use Koha::Plugin::Com::OpenFifth::Libris;

# The tests must never reach the real Libris. Anything that is not mocked fails loudly here;
# the tests that need a response mock LWP::UserAgent::request themselves, which replaces this.
{
    require LWP::UserAgent;
    no warnings 'redefine';
    *LWP::UserAgent::request = sub {
        die "A test tried to call the network ($_[1]->{_uri}): mock LWP::UserAgent::request or the plugin function\n";
    };
}

my $builder = t::lib::TestBuilder->new;

# Leak guard: a test must leave the database as it found it. The row counts are taken when
# the helper is loaded and compared when the test ends; a difference (a test that wrote
# outside its transaction, for example because DDL committed it) fails the test file.
my @GUARDED = qw( borrowers illrequests illrequestattributes ill_supply_requests ill_supply_partners );
my %rows_before = _row_counts();

sub _row_counts {
    my $dbh = Koha::Database->new->schema->storage->dbh;
    my %n;
    foreach my $table ( @GUARDED, eval { plugin()->get_qualified_table_name('libris_requests') } // () ) {
        local $dbh->{PrintError} = 0;
        local $dbh->{RaiseError} = 1;
        my ($count) = eval { $dbh->selectrow_array("SELECT COUNT(*) FROM `$table`") };
        $n{$table} = $count if defined $count;    # a table this Koha does not have is not guarded
    }
    return %n;
}

END {
    my $storage = eval { Koha::Database->new->schema->storage };
    # only when the test rolled back: inside an open transaction the counts mean nothing
    if ( $storage && !$storage->transaction_depth && !$ENV{LIBRIS_NO_LEAK_GUARD} ) {
        my %after  = eval { _row_counts() };
        my @leaked = grep { exists $after{$_} && $after{$_} != $rows_before{$_} } sort keys %rows_before;
        if (@leaked) {
            Test::More::diag( "The test left rows behind: " . join( ', ', map { "$_ $rows_before{$_} -> $after{$_}" } @leaked ) );
            $? ||= 1;
        }
    }
}

=head2 reset_plugin_state

Removes any saved Libris configuration and any bm_librisill settings, so a test
does not depend on what is in the database it runs against. Call it after
txn_begin.

=cut

sub reset_plugin_state {
    my $schema = Koha::Database->new->schema;
    $schema->resultset('PluginData')
        ->search( { plugin_class => 'Koha::Plugin::Com::OpenFifth::Libris', plugin_key => 'config' } )
        ->delete;
    $schema->resultset('PluginData')->search( { plugin_class => 'Koha::Plugin::Com::BM::BM_librisill' } )->delete;
    return;
}

sub plugin {
    return Koha::Plugin::Com::OpenFifth::Libris->new( { enable_plugins => 1 } );
}

=head2 libris_config

  my $config = libris_config( \%overrides );

Saves a complete configuration (with real patrons, a record, a branch and item
types to point at) as the plugin configuration and returns it.

=cut

sub libris_config {
    my ($overrides) = @_;

    my $branch      = $builder->build_object( { class => 'Koha::Libraries' } );
    my $itemtype    = $builder->build_object( { class => 'Koha::ItemTypes' } );
    my $closed      = $builder->build_object( { class => 'Koha::ItemTypes' } );
    my $unknown     = $builder->build_object( { class => 'Koha::Patrons' } );
    my $libris_user = $builder->build_object( { class => 'Koha::Patrons' } );
    my $partner_cat = $builder->build_object( { class => 'Koha::Patron::Categories' } );
    my $unknown_bib = $builder->build_sample_biblio;

    my $config = {
        libraries             => { Tst => { libris_key => 'testkey' } },
        unknown_patron        => $unknown->borrowernumber,
        unknown_biblio        => $unknown_bib->biblionumber,
        libris_borrowernumber => $libris_user->borrowernumber,
        ill_branch            => $branch->branchcode,
        ill_itemtype          => $itemtype->itemtype,
        ill_closed_itemtype   => $closed->itemtype,
        ill_callnumber        => 'Fjärrlån',
        partner_code          => $partner_cat->categorycode,
        %{ $overrides || {} },
    };
    plugin()->save_config($config);
    return $config;
}

=head2 sample_request

  my $req = sample_request( \%overrides );

A request as the Libris API returns it. The bib_id starts with BIB, so no
lookup of a record at Libris is needed.

=cut

sub sample_request {
    my ($overrides) = @_;
    return {
        lf_number            => '9001',
        request_id           => 'Tst-9001',
        title                => 'Räkna med Åsa',
        author               => 'Öberg, Ä',
        year                 => '2020',
        imprint              => '',
        place_of_publication => '',
        isbn_issn            => '9780000000001',
        request_type         => 'Lån',
        processing_time      => '',
        processing_time_code => '',
        delivery_type        => '',
        delivery_type_code   => '',
        bib_id               => 'BIB9001',
        user_id              => '',
        status               => 'Uteliggande',
        xstatus              => 'Ny',
        message              => '',
        media_type           => 'Lån',
        active_library       => 'Zzz',
        requesting_library   => 'Tst',
        last_modified        => '2026-11-30 10:00:00',
        receiving_library    => { name => 'Testbib', library_code => 'Zzz' },
        recipients => [ { library_code => 'Zzz', library_id => 1, location => 'Hylla', is_active_library => 1 } ],
        %{ $overrides || {} },
    };
}

=head2 fixture

  my $data = fixture('incoming');

The decoded C<t/fixtures/libris/$name.json>. A fresh copy on every call, so a test
may change it. Dies if there is no such fixture.

=cut

sub fixture {
    my ($name) = @_;
    my $file = dirname(__FILE__) . "/../fixtures/libris/$name.json";
    open my $fh, '<:raw', $file or die "No Libris fixture '$name' ($file): $!\n";
    my $json = do { local $/; <$fh> };
    close $fh;
    return decode_json($json);
}

=head2 supply_framework_or_skip

  supply_framework_or_skip();

Call it first in every supply test: skips the whole file (C<skip_all>) unless the
core has the supply drivers, that is C<Koha::ILL::Supply::Driver> can C<poll_scope>
and C<status_changed> is one of the C<Koha::ILL::Supply::Event> types.

=cut

sub supply_framework_or_skip {
    my $ok = eval {
        require Koha::ILL::Supply::Driver;
        require Koha::ILL::Supply::Event;
        Koha::ILL::Supply::Driver->can('poll_scope')
            && grep { $_ eq 'status_changed' } Koha::ILL::Supply::Event::TYPES();
    };
    Test::More::plan( skip_all => 'needs Koha supply drivers (Bugs 44444/44483)' ) unless $ok;
    return;
}

=head2 mock_client

  my ( $mock, $calls ) = mock_client( \%opt );

Mocks C<get> and C<update> of Koha::Plugin::Com::OpenFifth::Libris::Supply::Client
(C<requests>, C<request> and C<library> go through C<get>, so they are covered).
Keep C<$mock> in scope for as long as the mock should last.

C<get> serves C<fixture(MODE)> for C<illrequests/__sigil__/MODE> when MODE is in
C<< $opt->{modes} >> (an arrayref), an empty C<< { count => 0, ill_requests => [] } >>
for any other mode, and C<fixture('library_Zzz')> for C<libraries/...>. Pass
C<< $opt->{get} >> (called as C<< ->($self, $sigil, $fragment) >>) to replace it.
C<update> calls C<< $opt->{update} >> (as C<< ->($self, $sigil, $orderid, $action, $params) >>)
and dies with 'unexpected POST' if there is none.

Every call is pushed onto C<@$calls> as C<[ 'get' | 'update', @args ]> (without the object).

=cut

sub mock_client {
    my ($opt) = @_;
    $opt ||= {};
    require Koha::Plugin::Com::OpenFifth::Libris::Supply::Client;

    my %served = map { $_ => 1 } @{ $opt->{modes} || [] };
    my @calls;
    my $mock = Test::MockModule->new('Koha::Plugin::Com::OpenFifth::Libris::Supply::Client');

    $mock->mock(
        get => sub {
            my ( $self, @args ) = @_;
            push @calls, [ 'get', @args ];
            return $opt->{get}->( $self, @args ) if $opt->{get};

            my $fragment = $args[1];
            return fixture('library_Zzz') if $fragment =~ m{^libraries/};
            if ( $fragment =~ m{^illrequests/__sigil__/(\w+)} ) {
                return $served{$1} ? fixture($1) : { count => 0, ill_requests => [] };
            }
            die "mock_client: no default answer for GET $fragment\n";
        }
    );
    $mock->mock(
        update => sub {
            my ( $self, @args ) = @_;
            push @calls, [ 'update', @args ];
            die "unexpected POST\n" unless $opt->{update};
            return $opt->{update}->( $self, @args );
        }
    );

    return ( $mock, \@calls );
}

=head2 ensure_supply_tables

  ensure_supply_tables();

Creates the plugin's supply tables by calling
C<Koha::Plugin::Com::OpenFifth::Libris::Supply::Store-E<gt>install> when that
module can be loaded, and does nothing otherwise, so tests that call it keep working
before the Store exists. C<CREATE TABLE> commits implicitly: call it before C<txn_begin>.

=cut

sub ensure_supply_tables {
    my $store = 'Koha::Plugin::Com::OpenFifth::Libris::Supply::Store';
    return unless eval "require $store; 1";    ## no critic (ProhibitStringyEval)
    $store->new( { plugin => plugin() } )->install;
    return;
}

=head2 supply_driver

  my $driver = supply_driver();

Builds the Libris supply driver for C<plugin()> and registers it with
C<Koha::ILL::Supply::Registry>, so C<process_event> accepts it whether or not the
plugin is installed. Returns the driver.

=cut

sub supply_driver {
    require Koha::ILL::Supply::Registry;
    require Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver;
    my $driver = Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver->new( { plugin => plugin() } );
    Koha::ILL::Supply::Registry->register($driver);
    return $driver;
}

=head2 unregister_supply_driver

  unregister_supply_driver();

Takes back what C<supply_driver> registered: removes C<Libris> from the process-wide
C<%Koha::ILL::Supply::Registry::REGISTERED>, so it does not leak into later tests of
the same process. Call it at the end of a test that called C<supply_driver>.
Drivers the plugin offers through the C<ill_supply_driver> hook are not affected.

=cut

sub unregister_supply_driver {
    require Koha::ILL::Supply::Registry;
    delete $Koha::ILL::Supply::Registry::REGISTERED{Libris};
    return;
}

1;

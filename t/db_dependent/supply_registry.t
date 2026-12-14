#!/usr/bin/perl

=pod

=head1 supply_registry

The ill_supply_driver plugin hook, the registry and request_metadata.

=cut

use Modern::Perl;
use utf8;
use Test::More;
use Test::MockModule;

use Koha::Database;
use Koha::ILL::Supply::Registry;
use Koha::Plugins;
use t::lib::TestBuilder;
use lib 't/lib';
use LibrisTestHelper qw( plugin fixture supply_framework_or_skip ensure_supply_tables supply_driver unregister_supply_driver );

supply_framework_or_skip();

# CREATE TABLE commits implicitly, so it happens before the transaction starts
ensure_supply_tables();

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;

my $NS = 'Koha::Plugin::Com::OpenFifth::Libris';

subtest 'the hook' => sub {
    my @offered = Koha::Plugins->new->GetPlugins( { method => 'ill_supply_driver' } );
    plan skip_all => 'the Libris plugin is not installed in this database (no ill_supply_driver plugin)' unless @offered;
    plan tests => 4;
    my @drivers = grep { ref $_ && $_->can('name') && $_->name eq 'Libris' } Koha::Plugins->call('ill_supply_driver');
    is( scalar @drivers, 1, 'the plugin offers one Libris driver' );
    isa_ok( $drivers[0], "${NS}::Supply::Driver" );
    isa_ok( Koha::ILL::Supply::Registry->driver('Libris'), "${NS}::Supply::Driver", 'the registry finds it' );

    my $mock = Test::MockModule->new($NS);
    $mock->mock( get_config => sub { die "get_config must not be called\n" } );
    ok( exists Koha::ILL::Supply::Registry->drivers->{Libris}, 'listing the drivers needs no config' );
};

subtest 'request_metadata' => sub {
    plan tests => 4;
    my $driver = supply_driver();
    my $store  = $driver->store;
    my $data   = fixture('incoming')->{ill_requests}[0];
    $data->{imprint} = 'Testförlaget';
    $store->upsert( { sigil => 'Tst', lf_number => '9101', data => $data } );

    my $request = $builder->build_object(
        { class => 'Koha::ILL::Supply::Requests', value => { driver => 'Libris', external_id => '9101' } } );
    my $meta = $driver->request_metadata($request);
    is_deeply(
        $meta,
        { title => 'Testtitel 9101', author => 'Testsson, Test', publisher => 'Testförlaget', publication_date => '2020' },
        'title, author, publisher and publication_date'
    );
    unlike( join( ' ', %$meta ), qr/TESTCARD1|test\@example/, 'no end-user data' );

    $store->upsert( { sigil => 'Tst', lf_number => '9101', data => { %$data, imprint => '', year => undef } } );
    is_deeply( $driver->request_metadata($request), { title => 'Testtitel 9101', author => 'Testsson, Test' }, 'only keys with a value' );

    my $other = $builder->build_object(
        { class => 'Koha::ILL::Supply::Requests', value => { driver => 'Libris', external_id => '9999' } } );
    is_deeply( $driver->request_metadata($other), {}, 'no row, no metadata' );
};

# supply_driver() registered the driver in this process: take it out again
unregister_supply_driver();
ok( !exists $Koha::ILL::Supply::Registry::REGISTERED{Libris}, 'the driver is no longer registered' );
$schema->storage->txn_rollback;
done_testing;

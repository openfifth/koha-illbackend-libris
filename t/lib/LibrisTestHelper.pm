package LibrisTestHelper;

# Shared setup for the database dependent tests. Everything created here
# lives in the caller's transaction (txn_begin/txn_rollback).

use Modern::Perl;
use utf8;
use Exporter 'import';
our @EXPORT_OK = qw( plugin libris_config sample_request reset_plugin_state );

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

1;

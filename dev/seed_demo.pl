#!/usr/bin/perl

# Seeds a disposable KTD instance so the Libris supply driver can be tried by hand:
# enables plugins and the ILL module, sets an anonymous patron, and saves a plugin
# configuration that points at dev/fake_libris.pl (sigil Tst, key testkey).
#
#   perl dev/seed_demo.pl
#   perl dev/fake_libris.pl daemon -l http://127.0.0.1:3999 &
#   perl /kohadevbox/koha/misc/cronjobs/ill_supply_poll.pl --driver Libris --confirm -v
#
# It COMMITS data (patron, preferences, plugin config, and, after the poll, supply
# requests). The db_dependent tests assume a database without that data, so run
# dev/clean_demo.pl before running them.

use Modern::Perl;
use C4::Context;
use Koha::Patrons;
use Koha::Biblios;
use Koha::Plugin::Com::OpenFifth::Libris;

C4::Context->set_preference( 'UseKohaPlugins', 1 );
C4::Context->set_preference( 'ILLModule',      1 );

my $anon = Koha::Patrons->find( { cardnumber => 'ANONPATRON' } )
    // Koha::Patron->new(
    {
        cardnumber   => 'ANONPATRON',
        surname      => 'Anonymous',
        firstname    => 'Patron',
        categorycode => 'S',
        branchcode   => 'CPL',
        userid       => 'anonpatron',
    }
)->store;
C4::Context->set_preference( 'AnonymousPatron', $anon->borrowernumber );

my $bib    = Koha::Biblios->search( {}, { rows => 1, order_by => 'biblionumber' } )->next;
my $plugin = Koha::Plugin::Com::OpenFifth::Libris->new( { enable_plugins => 1 } );
$plugin->enable if $plugin->can('enable');
$plugin->save_config(
    {
        libraries             => { Tst => { libris_key => 'testkey' } },
        unknown_patron        => 1,
        unknown_biblio        => $bib->biblionumber,
        libris_borrowernumber => 1,
        ill_branch            => 'CPL',
        ill_itemtype          => 'CR',
        ill_closed_itemtype   => 'MX',
        ill_callnumber        => 'Fjärrlån',
        partner_code          => 'IL',
        libris_api_url        => 'http://127.0.0.1:3999',
    }
);
say 'Seeded: anonymous patron ', $anon->borrowernumber, ', plugin configured for the fake Libris on 127.0.0.1:3999.';

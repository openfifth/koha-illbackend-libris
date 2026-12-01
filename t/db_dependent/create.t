#!/usr/bin/perl

=pod

=head1 create

The create action: the empty form, saving a request from the form (staff or OPAC),
and creating one from API data (the cron import).

=cut

use Modern::Perl;
use utf8;
use Test::More;

use t::lib::TestBuilder;
use Koha::Database;
use Koha::ILL::Request;
use Koha::ILL::Requests;
use lib 't/lib';
use LibrisTestHelper qw( plugin libris_config reset_plugin_state );

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;
reset_plugin_state();

my $plugin = plugin();
my $config = libris_config();
my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
my $biblio = $builder->build_sample_biblio;

sub new_request { my $r = Koha::ILL::Request->new; $r->load_backend('Libris'); return $r }
sub attr { my ( $r, $t ) = @_; my $a = $r->extended_attributes->find( { type => $t } ); $a ? $a->value : undef }

# --- The empty form
my $r = $plugin->create( { other => {} } );
is( $r->{stage}, 'form', 'create with no stage shows the form' );
is( $r->{next},  'save', '... which is saved at the next stage' );

# --- Saving a request from the form
my $request = new_request();
$r = $plugin->create(
    {
        request => $request,
        other   => {
            stage     => 'save', orderid => 'FORM-1', borrowernumber => $patron->borrowernumber,
            biblio_id => $biblio->biblionumber,
            medium  => 'Kopia', illtitle => 'Tidskriften', author => 'Öberg', year => '2021', isbn_issn => '1234-5678',
            message => 'Snabbt',
            active_library => 'Zzz', due_date_guar => '2026-12-24', due_date_max => '2027-01-24', volume => '12',
            pages          => '1-9',
            arttitle       => 'Artikeln', artauthor => 'Åsa', librarian => 'staff',
        },
    }
);
is( $r->{stage}, 'commit',  'Saving the form commits' );
is( $r->{next},  'illview', '... and shows the request' );
my $saved = Koha::ILL::Requests->find( $request->illrequest_id );
is( $saved->backend,        'Libris',                'The backend is Libris' );
is( $saved->status,         'IN_UTEL',               'A request made from the form starts as IN_UTEL' );
is( $saved->branchcode,     $config->{ill_branch},   '... at the ILL branch from the configuration' );
is( $saved->borrowernumber, $patron->borrowernumber, '... for the chosen patron' );
is( $saved->medium,         'Kopia',                 'The medium is saved' );

# One form field is saved as more than one attribute type (a hash with duplicate keys would drop these)
is( attr( $saved, 'type' ),               'Kopia',       'medium is saved as "type" ...' );
is( attr( $saved, 'media_type' ),         'Kopia',       '... and as "media_type"' );
is( attr( $saved, 'volume_designation' ), '12',          'volume is saved as "volume_designation" ...' );
is( attr( $saved, 'volume' ),             '12',          '... and as "volume"' );
is( attr( $saved, 'title_of_article' ),   'Artikeln',    'arttitle is saved as "title_of_article" ...' );
is( attr( $saved, 'article_title' ),      'Artikeln',    '... and as "article_title"' );
is( attr( $saved, 'title' ),              'Tidskriften', 'illtitle is saved as "title"' );
is( attr( $saved, 'author' ),             'Öberg',       'Non-ASCII values are kept' );
is( attr( $saved, 'author_of_article' ),  'Åsa',         'artauthor is saved as "author_of_article"' );
is( attr( $saved, 'operator' ),           'staff',       'librarian is saved as "operator"' );
is( attr( $saved, 'due_date_max' ),       '2027-01-24',  'The due dates are saved' );

is(
    attr( $saved, 'requesting_library' ), 'Tst',
    'With one sigil configured the request gets it as requesting_library, so later Libris calls work'
);

# Optional fields may be missing
my $minimal = new_request();
$r = $plugin->create(
    {
        request => $minimal,
        other   => {
            stage     => 'save',                orderid => 'FORM-2', borrowernumber => $patron->borrowernumber,
            biblio_id => $biblio->biblionumber, medium  => 'Lån',    illtitle       => 'Boken'
        }
    }
);
is( $r->{error}, 0, 'A form with only the required fields is saved' );
my $min = Koha::ILL::Requests->find( $minimal->illrequest_id );
is( attr( $min, 'title' ), 'Boken', '... with its attributes' );
ok( !defined attr( $min, 'pages' ), '... and no attribute for a field that was not filled in' );

# --- Creating from API data (the import)
my $api = new_request();
$r = $plugin->create(
    {
        request => $api,
        other   => {
            stage      => 'from_api', orderid => 'API-1', borrowernumber => $patron->borrowernumber,
            biblio_id  => $biblio->biblionumber,
            branchcode => $config->{ill_branch}, status => 'IN_LEV', medium => 'Lån', backend => 'Libris',
            attr       => { title => 'Från API', lf_number => 'API-1' },
        },
    }
);
is( $r->{next}, 'illview', 'from_api commits' );
my $from_api = Koha::ILL::Requests->find( $api->illrequest_id );
is( $from_api->status,          'IN_LEV',   'The status comes from the data, not a default' );
is( $from_api->orderid,         'API-1',    '... and so does the order id' );
is( attr( $from_api, 'title' ), 'Från API', 'The attributes in attr are saved' );

my $no_attr = new_request();
$r = $plugin->create(
    {
        request => $no_attr,
        other   => {
            stage     => 'from_api',            orderid    => 'API-2', borrowernumber       => $patron->borrowernumber,
            biblio_id => $biblio->biblionumber, branchcode => $config->{ill_branch}, status => 'IN_UTEL',
            medium    => 'Lån',                 backend    => 'Libris'
        }
    }
);
is( $r->{error}, 0, 'from_api without any attributes is fine' );

$schema->storage->txn_rollback;
done_testing();

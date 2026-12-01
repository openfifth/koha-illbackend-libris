#!/usr/bin/perl

=pod

=head1 upsert_record

Creating the record and item for a request.

=cut

use Modern::Perl;
use utf8;
use MARC::Record;
use MARC::Field;
use Test::More;
use Test::MockModule;
use Test::Exception;

use Koha::Database;
use Koha::Items;
use lib 't/lib';
use LibrisTestHelper qw( libris_config sample_request reset_plugin_state );

my $schema = Koha::Database->new->schema;
$schema->storage->txn_begin;
reset_plugin_state();

my $class  = 'Koha::Plugin::Com::OpenFifth::Libris';
my $upsert = $class->can('upsert_record');
my $config = libris_config();
my $branch = $config->{ill_branch};

my $libris = Test::MockModule->new($class);
my $count  = 0;
my $record_from_libris;
$libris->redefine( count_recordid         => sub { $count } );
$libris->redefine( get_record_from_libris => sub { $record_from_libris } );

# A made-up identifier (BIB...) gives a minimal record from the request data
my ( $biblionumber, $itemnumber ) = $upsert->( $config, 'insert', sample_request(), $branch, $branch );
ok( $biblionumber && $itemnumber, 'A record and an item are created' );
my $biblio = Koha::Biblios->find($biblionumber);
is( $biblio->title,                             'Räkna med Åsa', 'The minimal record has the title' );
is( Koha::Items->find($itemnumber)->homebranch, $branch,         'The item has the given home branch' );
is( Koha::Items->find($itemnumber)->notforloan, 0,               'ill_notforloan defaults to 0' );

# ill_notforloan
my $nfl = libris_config( { ill_notforloan => 1 } );
( $biblionumber, $itemnumber ) =
    $upsert->( $nfl, 'insert', sample_request( { lf_number => '9100', bib_id => 'BIB9100' } ), $branch, $branch );
is( Koha::Items->find($itemnumber)->notforloan, 1, 'ill_notforloan is set on the item' );

# A real Libris record: fetched, with 942$c, and the article title appended for copies
$record_from_libris = MARC::Record->new;
$record_from_libris->encoding('UTF-8');
$record_from_libris->append_fields( MARC::Field->new( '245', ' ', ' ', a => 'Tidskrift' ) );
( $biblionumber, $itemnumber ) = $upsert->(
    $config, 'insert',
    sample_request( { lf_number => '9101', bib_id => '12345', media_type => 'Kopia', title_of_article => 'Artikeln' } ),
    $branch, $branch
);
my $marc = Koha::Biblios->find($biblionumber)->metadata->record;
is( $marc->subfield( '942', 'c' ), $config->{ill_itemtype}, 'The ILL item type is put in 942$c' );
like( $marc->subfield( '245', 'a' ), qr/Tidskrift.*Artikeln/, 'The article title is appended to 245$a for copies' );

# No record at Libris: fall back to the request data
$record_from_libris = undef;
( $biblionumber, undef ) =
    $upsert->( $config, 'insert', sample_request( { lf_number => '9102', bib_id => '99999' } ), $branch, $branch );
is(
    Koha::Biblios->find($biblionumber)->title, 'Räkna med Åsa',
    'A missing Libris record falls back to a minimal record'
);

# Too many copies of the record already
$count = 100;
throws_ok { $upsert->( $config, 'insert', sample_request( { bib_id => '12345' } ), $branch, $branch ) }
qr/Too many copies of recordid=12345/, 'recordid_limit stops runaway copies (default 100)';
$count = 5;
my $limited = libris_config( { recordid_limit => 5 } );
throws_ok { $upsert->( $limited, 'insert', sample_request( { bib_id => '12345' } ), $branch, $branch ) }
qr/Too many copies/, 'recordid_limit can be set';

# Update: the record is changed, no new item
my $before = Koha::Items->search( { biblionumber => $biblionumber } )->count;
my $saved  = bless { biblio_id => $biblionumber }, 'MockSavedRequest';
{
    no strict 'refs';
    *{'MockSavedRequest::biblio_id'} = sub { $_[0]{biblio_id} };
}
$count = 0;
$upsert->(
    $config, 'update', sample_request( { bib_id => 'BIB9102', title => 'Ny titel' } ), $branch, $branch,
    $saved
);
is( Koha::Items->search( { biblionumber => $biblionumber } )->count, $before, 'An update does not add an item' );

$schema->storage->txn_rollback;
done_testing();

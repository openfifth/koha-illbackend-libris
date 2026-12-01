#!/usr/bin/perl

=pod

=head1 userid2borrower

How a patron is found from the user_id in the Libris data.

=cut

use Modern::Perl;
use Test::More tests => 8;

use t::lib::TestBuilder;
use Koha::Database;
use Koha::Patron::Attribute::Types;
use lib 't/lib';
use LibrisTestHelper qw( libris_config reset_plugin_state );

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
$schema->storage->txn_begin;
reset_plugin_state();

my $lookup  = Koha::Plugin::Com::OpenFifth::Libris->can('userid2borrower');
my $by_card = $builder->build_object( { class => 'Koha::Patrons', value => { cardnumber => 'LIBTESTCARD1' } } );

my $config = libris_config();
is( $lookup->('LIBTESTCARD1')->borrowernumber,   $by_card->borrowernumber,  'Found on cardnumber by default' );
is( $lookup->("LIBTESTCARD1\n")->borrowernumber, $by_card->borrowernumber,  '... ignoring a trailing newline' );
is( $lookup->('NOSUCHCARD')->borrowernumber,     $config->{unknown_patron}, 'An unknown user_id gives unknown_patron' );
is( $lookup->('')->borrowernumber,               $config->{unknown_patron}, 'An empty user_id gives unknown_patron' );

# patron_id_field, with an alternative
my $by_userid = $builder->build_object(
    { class => 'Koha::Patrons', value => { userid => 'libtestuser1', cardnumber => 'OTHERCARD1' } } );
libris_config( { patron_id_field => 'userid' } );
is(
    $lookup->('libtestuser1')->borrowernumber, $by_userid->borrowernumber,
    'patron_id_field makes it look in another column'
);

libris_config( { patron_id_field => 'userid', patron_id_field_alt => 'cardnumber' } );
is(
    $lookup->('LIBTESTCARD1')->borrowernumber, $by_card->borrowernumber,
    'patron_id_field_alt is tried when the first field does not match'
);

# patron_id_attributes
my $type    = $builder->build_object( { class => 'Koha::Patron::Attribute::Types', value => { code => 'LIBXTRA' } } );
my $by_attr = $builder->build_object( { class => 'Koha::Patrons' } );
$by_attr->extended_attributes( [ { code => $type->code, attribute => 'EXTRA-123' } ] );
libris_config( { patron_id_attributes => [ $type->code ] } );
is(
    $lookup->('EXTRA-123')->borrowernumber, $by_attr->borrowernumber,
    'A patron is found through an extended patron attribute'
);

# The attribute code is not interpolated into the SQL
my $injection = libris_config( { patron_id_attributes => ["X' OR '1'='1"] } );
is(
    $lookup->('EXTRA-123')->borrowernumber, $injection->{unknown_patron},
    'A malicious attribute code matches nothing'
);

$schema->storage->txn_rollback;

#!/usr/bin/perl

# Undoes dev/seed_demo.pl and everything a demo run committed: supply requests,
# partners, the plugin's own table, ILL requests, the plugin configuration, the
# anonymous patron and the library patrons the poll created. Run it on a
# DISPOSABLE KTD instance only, and before running the db_dependent tests.
#
#   perl dev/clean_demo.pl

use Modern::Perl;
use C4::Context;
use Koha::Patrons;

my $dbh = C4::Context->dbh;
$dbh->do('DELETE FROM ill_supply_request_attributes');
$dbh->do('DELETE FROM ill_supply_requests');
$dbh->do('DELETE FROM ill_supply_partners');
my ($table) = $dbh->selectrow_array(q{SHOW TABLES LIKE '%libris_requests'});
$dbh->do("DELETE FROM `$table`") if $table;
$dbh->do('DELETE FROM illrequestattributes');
$dbh->do('DELETE FROM illrequests');
$dbh->do(q{DELETE FROM plugin_data WHERE plugin_class LIKE '%Libris%' AND plugin_key IN ('config','last_supply_migration')});
C4::Context->set_preference( 'AnonymousPatron', 0 );    # first: the anonymous patron cannot be deleted while it is set

foreach my $cardnumber (qw( Zzz ANONPATRON )) {
    my $patron = Koha::Patrons->find( { cardnumber => $cardnumber } ) or next;
    eval { $patron->delete };
    say "patron $cardnumber: ", $@ ? 'kept' : 'deleted';
}
say 'Demo data removed.';

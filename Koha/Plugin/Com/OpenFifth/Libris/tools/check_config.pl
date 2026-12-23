#!/usr/bin/perl

# TODO Tip about:
# INSERT INTO borrowers SELECT * FROM deletedborrowers WHERE borrowernumber = 12886;
# DELETE FROM deletedborrowers WHERE borrowernumber = 12886;

use Modern::Perl;
use Koha::Plugin::Com::OpenFifth::Libris;
use Data::Dumper;
$Data::Dumper::Sortkeys = 1;
use Term::ANSIColor qw( :constants );

use C4::Context;
use Koha::Patrons;

# Get the path to, and read in, the Libris ILL config file
my $config = Koha::Plugin::Com::OpenFifth::Libris::load_config();
my $checked_config = { %$config };    # a copy, since checked keys are deleted from it

# The API keys are not printed
my $shown = { %$config, libraries => { map { $_ => { %{ $config->{libraries}{$_} }, libris_key => '********' } } keys %{ $config->{libraries} || {} } } };
say Dumper $shown;

# Patrons
foreach my $var ( qw( unknown_patron libris_borrowernumber ) ) {

    if ( defined $config->{ $var } ) {
        my $patron = Koha::Patrons->find({ 'borrowernumber' => $config->{ $var } });
        if ( $patron ) {
            say GREEN, "OK, $var found: ", $patron->userid, RESET;
        } else {
            say RED, "$var not found!", RESET;
        }
    } else {
        say RED, "$var not defined!";
    }
    delete $checked_config->{ $var };

}

# Patron ID fields
foreach my $field ( qw( patron_id_field patron_id_field_alt ) ) {

    next unless defined $config->{ $field };
    if ( $config->{ $field } =~ m/^(?:userid|cardnumber|borrowernumber)$/ ) {
        say GREEN, "OK, $field looks ok ($config->{ $field })", RESET;
    } else {
        say RED, "$field contains an illegal value: $config->{ $field }", RESET;
    }
    delete $checked_config->{ $field };

}

delete $checked_config->{libraries};
say "Not checked:";
say Dumper $checked_config;

#!/usr/bin/perl

=pod

=head1 processors

Tests that the backend-wide processors load and are named as the wrapper script
and the cronjob_nightly hook expect.

=cut

use Modern::Perl;
use Test::More tests => 10;
use lib ".";

my @names = qw( Import Refresh CircStatus Reminders );

BEGIN { use_ok('Koha::Plugin::Com::OpenFifth::Libris'); }

foreach my $name (@names) {
    my $class = "Koha::Plugin::Com::OpenFifth::Libris::Processor::$name";
    use_ok($class);
    my $p = $class->new;
    is( $p->{name}, $name, "$name processor has its name" );
}

can_ok( 'Koha::Plugin::Com::OpenFifth::Libris', qw( cronjob_nightly new_ill_backend ) );

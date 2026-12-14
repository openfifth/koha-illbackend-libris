#!/usr/bin/perl

=pod

=head1 status

Tests for translate_status and the status graph.

=cut

use Modern::Perl;
use utf8;
use Test::More;
use lib ".";

BEGIN { use_ok('Koha::Plugin::Com::OpenFifth::Libris'); }

my $class = 'Koha::Plugin::Com::OpenFifth::Libris';

my %expected = (
    'Kan reserveras' => 'KANRES',
    'Reservation'    => 'RES',
    'Negativt svar'  => 'NEG',
    'Levererad'      => 'LEV',
    'Läst'           => 'LAST',
    'Reserverad'     => 'RESAD',
    'Uteliggande'    => 'UTEL',
    'Remitterad'     => 'REM',
    'Avbeställd'     => 'AVBEST',
    'Makulerad'      => 'MAK',
    'Ej avbeställd!' => 'EJAVB',
);
foreach my $raw ( sort keys %expected ) {
    is( $class->can('translate_status')->($raw), $expected{$raw}, "translate_status('$raw')" );
}
is( $class->can('translate_status')->('Okänd'), undef, 'An unknown status is undef' );

my $graph = $class->status_graph;
ok( scalar keys %$graph > 0, 'status_graph returns statuses' );

# Every status a request can get from the API (the IN_ ones, for requests we placed) has a node
foreach my $code ( values %expected ) {
    ok( exists $graph->{"IN_$code"}, "IN_$code is in the status graph" );
}

# Requests to us can be Remitterad too, and can be closed like the ones we placed
ok( exists $graph->{OUT_REM},  'OUT_REM is in the status graph' );
ok( exists $graph->{OUT_AVSL}, 'OUT_AVSL is in the status graph' );
is( $graph->{OUT_AVSL}{method}, 'close', 'OUT_AVSL is reached with close' );
my @no_close = grep { /^OUT_/ && $_ ne 'OUT_AVSL' && $_ ne 'OUT_MIGRATED' && !grep { $_ eq 'OUT_AVSL' } @{ $graph->{$_}{next_actions} } } keys %$graph;
is_deeply( \@no_close, [], 'Every status of a request to us can be closed (but a migrated one, which is a supply request now)' );
is_deeply( $graph->{OUT_UTEL}{next_actions}, ['OUT_AVSL'], 'A legacy request to us can only be closed: it is not marked as read here any more' );
is_deeply( $graph->{OUT_REM}{next_actions},  ['OUT_AVSL'], '... also a Remitterad one' );

# A request moved to the supply framework has no actions left here
ok( exists $graph->{OUT_MIGRATED}, 'OUT_MIGRATED is in the status graph' );
is_deeply( $graph->{OUT_MIGRATED}{next_actions}, [], 'OUT_MIGRATED has no next actions' );
is_deeply( $graph->{OUT_MIGRATED}{prev_actions}, [], '... and no previous actions' );
is( $graph->{OUT_MIGRATED}{name}, 'Utlån Flyttad till Supply requests', '... and its name' );

# The graph hangs together
my @problems;
foreach my $key ( sort keys %$graph ) {
    my $status = $graph->{$key};
    push @problems, "$key has no name" unless length( $status->{name} // '' );
    push @problems, "$key has no id"   unless length( $status->{id}   // '' );
    foreach my $link (qw( next_actions prev_actions )) {
        foreach my $other ( @{ $status->{$link} || [] } ) {
            push @problems, "$key $link points at unknown status $other" unless exists $graph->{$other};
        }
    }
}
is_deeply( \@problems, [], 'Every status has a name and id, and every action points at a known status' );

# Statuses only exist in one direction
ok( !grep( { !/^(IN|OUT)_/ } keys %$graph ), 'Every status is IN_ or OUT_' );

done_testing();

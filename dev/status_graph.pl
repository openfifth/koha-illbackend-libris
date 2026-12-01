#!/usr/bin/perl

use Modern::Perl;
use Data::Dumper;
use Koha::Plugin::Com::OpenFifth::Libris;

my $sg = Koha::Plugin::Com::OpenFifth::Libris::status_graph();

say Dumper $sg;

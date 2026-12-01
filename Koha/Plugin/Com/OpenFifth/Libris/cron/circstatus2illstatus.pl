#!/usr/bin/perl

=head1 NAME

circstatus2illstatus.pl - Update ILL statuses from circulation (wrapper for the CircStatus processor)

=cut

use Modern::Perl;
use Koha::Script -cron;
use Try::Tiny;
my $script = Koha::Script->new({ script => $0 });
try {
    $script->lock_exec;
} catch {
    die "$0 is already running\n";
};

use utf8;
binmode STDOUT, ":encoding(UTF-8)";
$| = 1; # Don't buffer output

use Koha::Plugin::Com::OpenFifth::Libris::Processor::CircStatus;

Koha::Plugin::Com::OpenFifth::Libris::Processor::CircStatus->new->run( undef, { verbose => 1 } );

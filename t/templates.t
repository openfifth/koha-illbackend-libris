#!/usr/bin/perl

=pod

=head1 templates

The plugin's own pages (configure and the documentation viewer) must use the
layout of Koha's staff client: header and breadcrumbs in WRAPPER blocks and the
content in main-container.inc. A page that does not renders its content above the
header, which no other test would notice.

=cut

use Modern::Perl;
use Test::More;
use Path::Tiny qw( path );

my $dir = 'Koha/Plugin/Com/OpenFifth/Libris';

foreach my $file (qw( configure.tt docs.tt )) {
    my $tt = path("$dir/$file")->slurp_utf8;
    like( $tt, qr/WRAPPER 'header\.inc'/,          "$file: the header is a WRAPPER" );
    like( $tt, qr/WRAPPER 'sub-header\.inc'/,      "$file: the breadcrumbs are in sub-header.inc" );
    like( $tt, qr/WRAPPER breadcrumbs/,            "$file: with breadcrumbs" );
    like( $tt, qr/WRAPPER 'main-container\.inc'/,  "$file: the content is in main-container.inc" );
    like( $tt, qr/INCLUDE 'intranet-bottom\.inc'/, "$file: it ends with the staff client footer" );
    unlike( $tt, qr/<div id="doc3"|<div id="breadcrumbs">/, "$file: it does not use the old layout" );
    unlike(
        $tt, qr/\[%\s*content\b/,
        "$file: it does not print a variable called content (main-container.inc owns it)"
    );
    my $wrappers = () = $tt =~ /\[%-?\s*WRAPPER\b/g;
    my $ends     = () = $tt =~ /\[%-?\s*END\b/g;
    cmp_ok( $ends, '>=', $wrappers, "$file: every WRAPPER is closed" );
}

like( path("$dir/configure.tt")->slurp_utf8, qr/\[% IF supply_migration %\].*\[% supply_migration \| html %\]/s, 'configure.tt shows the last supply migration, escaped' );

# Every output in the include templates is escaped (they show data from Libris)
foreach my $file ( glob("$dir/intra-includes/*.inc"), glob("$dir/opac-includes/*.inc") ) {
    my $tt = path($file)->slurp_utf8;
    my @bad;
    while ( $tt =~ /\[%-?\s*(.*?)\s*-?%\]/gs ) {
        my $inner = $1;
        next
            if $inner =~
            /^(?:IF|ELSE|ELSIF|END|FOREACH|INCLUDE|PROCESS|USE|SET|UNLESS|NEXT|LAST|CALL|DEFAULT|WRAPPER|FILTER|SWITCH|CASE|BLOCK|MACRO|\#)\b/;
        next if $inner =~ /^[A-Za-z_][\w.]*\s*=[^=]/s;           # an assignment
        next if $inner =~ /\|\s*(?:html|uri|url|\$raw|raw)\b/;
        push @bad, $inner;
    }
    is_deeply( \@bad, [], "$file: every output has an escaping filter" );
}

done_testing();

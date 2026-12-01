#!/usr/bin/perl

=head1 NAME

check_request.pl - Show what Libris says about a request

=head1 SYNOPSIS

  perl check_request.pl <SIGIL>-<order>
  perl check_request.pl <SIGIL> <order>

The sigil must be one with a key in the plugin configuration. Run as the Koha
user, with the plugin directory in PERL5LIB.

=cut

use Koha::Script;
use Modern::Perl;
use Data::Dumper;
$Data::Dumper::Sortkeys = 1;

use Koha::Plugin::Com::OpenFifth::Libris;

my ( $sigil, $order ) = @ARGV == 2 ? @ARGV : ( ( $ARGV[0] // '' ) =~ m/^([^-]+)-(.+)$/ );
die "Usage: $0 <SIGIL>-<order>   or   $0 <SIGIL> <order>\n" unless $sigil && $order;
say "Looking up order $order as $sigil";

my $config = Koha::Plugin::Com::OpenFifth::Libris::load_config();
die "No Libris API key is configured for sigil $sigil\n" unless $config->{libraries}{$sigil}{libris_key};

my $request = Koha::Plugin::Com::OpenFifth::Libris::fetch_request( $config, $sigil, $order );
if ($request) {
    say Dumper $request;
} else {
    say "Libris does not have order $order for $sigil";
    exit 1;
}

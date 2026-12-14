#!/usr/bin/perl

=pod

=head1 supply_fixtures

The Libris fixtures are well formed and synthetic, and the helper functions that
serve them work.

=cut

use Modern::Perl;
use utf8;
use Test::More;
use Test::Exception;
use File::Basename qw( dirname );
use JSON qw( decode_json );
use lib ".", "t/lib";

use LibrisTestHelper qw( fixture mock_client ensure_supply_tables );

my $dir   = dirname(__FILE__) . '/fixtures/libris';
my @files = sort glob("$dir/*.json");
my @modes = qw( recent incoming may_reserve notfullfilled delivered );

cmp_ok( scalar @files, '>=', 8, 'all fixture files are there' );

subtest 'every fixture is well formed and synthetic' => sub {
    for my $file (@files) {
        open my $fh, '<:raw', $file or die "$file: $!";
        my $text = do { local $/; <$fh> };
        close $fh;

        my $data = eval { decode_json($text) };
        ok( ref $data eq 'HASH', "$file decodes" ) or next;
        unlike( $text, qr/@(?!example\.org)/, "$file has only example.org addresses" );
    }
};

subtest 'mode files' => sub {
    for my $mode (@modes) {
        my $data = fixture($mode);
        is( $data->{count}, scalar @{ $data->{ill_requests} }, "$mode: count matches" );
        for my $req ( @{ $data->{ill_requests} } ) {
            for my $field (qw( lf_number request_id status last_modified )) {
                ok( length( $req->{$field} // '' ), "$mode $req->{lf_number}: $field" );
            }
            is( $req->{receiving_library}{library_code}, 'Zzz', "$mode $req->{lf_number}: receiving library" );
            is( $req->{active_library},                  'Tst', "$mode $req->{lf_number}: active library" );
            is( $req->{user_id},                         'TESTCARD1', "$mode $req->{lf_number}: user_id" );
            is( $req->{end_user}{email},                 'test@example.org', "$mode $req->{lf_number}: end user" );
        }
    }
    is_deeply( [ map { $_->{lf_number} } @{ fixture('recent')->{ill_requests} } ], [ 9101, 9103, 9104 ], 'recent' );
    is( fixture('delivered')->{ill_requests}[0]{media_type}, 'Kopia', 'delivered is a copy' );
};

subtest 'update fixtures' => sub {
    for my $name (qw( update_read update_response_neg )) {
        my $data = fixture($name);
        is( $data->{ill_requests}[0]{lf_number}, 9101, "$name: request 9101" );
    }
    is( fixture('update_read')->{ill_requests}[0]{status}, 'Läst', 'update_read status' );
    is( fixture('update_response_neg')->{ill_requests}[0]{status}, 'Negativt svar', 'update_response_neg status' );
};

subtest 'fixture() returns a fresh copy' => sub {
    my $one = fixture('incoming');
    $one->{count} = 99;
    is( fixture('incoming')->{count}, 2, 'not shared' );
    throws_ok { fixture('nope') } qr/nope/, 'unknown fixture dies';
};

subtest 'mock_client' => sub {
    require Koha::Plugin::Com::OpenFifth::Libris::Supply::Client;
    my $class = 'Koha::Plugin::Com::OpenFifth::Libris::Supply::Client';

    my ( $mock, $calls ) = mock_client( { modes => ['incoming'] } );
    my $client = $class->new( { config => {} } );

    is( $client->requests( 'Tst', 'incoming' )->{count}, 2, 'a listed mode serves its fixture' );
    is( $client->requests( 'Tst', 'recent' )->{count},   0, 'an unlisted mode is empty' );
    is( $client->library( 'Tst', 'Zzz' )->{library_code}, 'Zzz', 'library is served' );
    throws_ok { $client->update( 'Tst', '9101', 'read' ) } qr/unexpected POST/, 'update dies by default';
    is_deeply(
        [ map { $_->[0] } @$calls ],
        [qw( get get get update )],
        'calls recorded'
    );
    is_deeply( $calls->[3], [ 'update', 'Tst', '9101', 'read' ], 'update args recorded' );

    undef $mock;    # the old mock must be gone before the new one is made
    ( $mock, $calls ) = mock_client(
        { get => sub { { count => 0, ill_requests => [] } }, update => sub { { status => 'Läst' } } } );
    is( $client->update( 'Tst', '9101', 'read' )->{status}, 'Läst', 'update override' );
    is( $client->request( 'Tst', '1' ), undef, 'get override' );
};

subtest 'ensure_supply_tables' => sub {
    lives_ok { ensure_supply_tables() } 'safe to call before the Store exists';
};

done_testing;

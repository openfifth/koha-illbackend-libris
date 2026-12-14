#!/usr/bin/perl

=pod

=head1 docs

The documentation viewer: which pages there are, that each one renders, that
the pages link to each other, and that nothing but the listed pages can be
read. The template and the output are mocked.

=cut

use Modern::Perl;
use utf8;
use CGI;
use Test::More;
use Test::MockModule;
use HTML::Entities ();

use Koha::Database;
use lib 't/lib';
use LibrisTestHelper qw( plugin reset_plugin_state );

my $schema = Koha::Database->new->schema;
$schema->storage->txn_begin;
reset_plugin_state();

{

    package FakeTemplate;
    sub new    { bless { params => {} }, shift }
    sub param  { my ( $self, %p ) = @_; @{ $self->{params} }{ keys %p } = values %p; return }
    sub output { 'html' }
}
my ( $template, $html, $template_file );
my $base = Test::MockModule->new('Koha::Plugins::Base');
$base->redefine( get_template => sub { $template_file = $_[1]->{file}; $template = FakeTemplate->new } );
$base->redefine( output_html  => sub { $html          = $_[1] } );

my $plugin = plugin();

sub view {
    my ($page) = @_;
    my $cgi = CGI->new;
    $cgi->param( page => $page ) if defined $page;
    $plugin->{cgi} = $cgi;
    $html = undef;
    $plugin->tool;
    return $template->{params};
}

# --- The pages
my @pages = $plugin->docs_pages;
is_deeply(
    [ map { $_->{name} } @pages ], [qw( config cron migration flow supply reports )],
    'The pages are listed, in reading order'
);
ok( !( grep { !length( $_->{title} ) || !length( $_->{summary} ) } @pages ), 'Each has a title and a summary' );
ok(
    !( grep { !-r $plugin->bundle_path . '/docs/' . $_->{file} } @pages ),
    'Each is a file in the docs directory of the plugin'
);

# --- The index
my $p = view();
ok(
    !exists $p->{content},
    'No template variable called content: Koha\'s own templates print it (main-container.inc), which showed the page twice'
);
is( $template_file,          'docs.tt', 'The viewer uses its template' );
is( $html,                   'html',    'The page is output' );
is( scalar @{ $p->{pages} }, 6,         'The index lists every page' );
ok( !$p->{current} && !$p->{doc_html} && !$p->{error}, '... and shows no page and no error' );

# --- Each page renders
foreach my $page (@pages) {
    my $rendered = view( $page->{name} );
    is( $rendered->{current}{name}, $page->{name}, "$page->{name}: the page is the current one" );
    ok( length( $rendered->{doc_html} // '' ) > 200, "$page->{name}: it has content" );
    unlike( $rendered->{doc_html}, qr/<html|<body|<\/body>/, "$page->{name}: it is a fragment, not a whole page" );
    unlike(
        $rendered->{doc_html}, qr/^=(?:head|over|item|pod)|(?<![A-Za-z])[CFLIBESX]<[^\/\s]/m,
        "$page->{name}: no POD markup is left"
    );
}

# --- What the pages say
my $config = $plugin->render_doc('config');
like( $config, qr/<h2[^>]*>.*CONFIGURATION/, 'Headings start at h2, since the page has its own h1' );
like( $config, qr/disable_cron_hook/,        'A setting is documented' );
like(
    $config, qr/<a href="[^"]*page=cron"><i>docs\/cron\.pod<\/i><\/a>/,
    'A reference to docs/cron.pod is a link to the cronjob page'
);
like( $config, qr/page=migration/, '... and to the migration page' );
is(
    HTML::Entities::decode( $plugin->render_doc('flow') ) =~ /Läst/ ? 1 : 0, 1,
    'Non-ASCII text is kept (as entities in the HTML)'
);
like( $plugin->render_doc('cron'), qr/<pre>/, 'Preformatted examples are kept' );
my ($supply) = grep { $_->{name} eq 'supply' } @pages;
ok( $supply && length( $supply->{title} ) && length( $supply->{summary} ), 'The supply page is listed with a title and a summary' );
like( $plugin->render_doc('supply'), qr/Avsluta/, 'The supply page documents the actions' );
like( $plugin->render_doc('cron'), qr/ill_supply_poll\.pl --driver Libris --confirm/, 'The cron page has the supply poll line' );
like(
    $config,
    qr{href="/cgi-bin/koha/plugins/run\.pl\?class=Koha::Plugin::Com::OpenFifth::Libris&amp;method=tool&amp;page=cron"},
    'The links go to this plugin\'s viewer'
);

# --- Nothing else can be read
foreach my $bad (
    '../../../etc/passwd', '../Libris.pm', 'config.pod', 'CONFIG', 'config/../cron', "config\0",
    '/etc/passwd'
    )
{
    my $r = view($bad);
    ok( !$r->{current} && !defined $r->{doc_html}, "A request for '" . ( $bad =~ s/\0/\\0/r ) . "' shows no page" );
    is( $r->{error}, 'There is no such documentation page.', '... and says so' );
}
ok( !defined $plugin->render_doc('../../../etc/passwd'), 'render_doc only accepts the listed names' );
ok( !defined $plugin->render_doc(undef),                 '... and not undef' );
is( view('')->{error}, undef, 'An empty page parameter is just the index' );

$schema->storage->txn_rollback;
done_testing();

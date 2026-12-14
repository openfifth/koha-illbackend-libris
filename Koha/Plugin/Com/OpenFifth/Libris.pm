package Koha::Plugin::Com::OpenFifth::Libris;

# Copyright Libriotech 2017
#
# This file is part of Koha.
#
# Koha is free software; you can redistribute it and/or modify it under the
# terms of the GNU General Public License as published by the Free Software
# Foundation; either version 3 of the License, or (at your option) any later
# version.
#
# Koha is distributed in the hope that it will be useful, but WITHOUT ANY
# WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR
# A PARTICULAR PURPOSE.  See the GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License along
# with Koha; if not, write to the Free Software Foundation, Inc.,
# 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.

use Modern::Perl;
use base qw(Koha::Plugins::Base);
use DateTime;
use JSON qw( decode_json encode_json );
use LWP::UserAgent;
use LWP::Simple;
use HTTP::Request;
use Data::Dumper;
use File::Basename qw( dirname );
use URI::Escape qw( uri_escape_utf8 );
use Koha::AuthorisedValues;
use Koha::ItemTypes;
use Koha::Libraries;
use Koha::Notice::Templates;
use List::Util qw( uniq );
use Koha::Patron::Categories;
use Koha::Plugin::Com::OpenFifth::Libris::Supply::Client;
use Koha::Plugin::Com::OpenFifth::Libris::Supply::Store;

use C4::Biblio qw( AddBiblio ModBiblio DelBiblio );
use C4::Context;
use C4::Letters;
use C4::Message;
use C4::Circulation qw( AddRenewal );
use MARC::Field;
use MARC::Record;
use Koha::Account::DebitTypes;
use Koha::Account::Line;
use Koha::Checkouts;
use Koha::ILL::Comment;
use Koha::ILL::Request::Attributes;
use Koha::DateUtils qw( dt_from_string );
use Koha::ILL::Request::Attribute;
use Koha::Patrons;
use Koha::Item;
use Koha::Biblios;
use Koha::Database;
use Koha::Items;
use Koha::Holds;
use Koha::Old::Checkouts;
use Koha::ILL::Request;
use Koha::ILL::Requests;
use utf8;
require Koha::SearchEngine::Search;

our $VERSION         = '1.0.1';

# Settings that are too structured for a simple form field; edited as JSON
our @ADVANCED_KEYS = qw( subfields_for_942 reminders );

# Settings a library (sigil) can have its own value for
our @SIGIL_SETTINGS = qw( ill_branch ill_itemtype ill_closed_itemtype ill_callnumber );

our $metadata = {
    # NOTE: 'name' must match the backend name stored in illrequests.backend
    # ('Libris'), as Koha::ILL::Request looks the backend plugin up by it, so it can not be
    # renamed without also changing every saved request. The description says what it is.
    name            => 'Libris',
    author          => 'Open Fifth',
    date_authored   => '2017-01-01',
    date_updated    => '2026-12-14',
    minimum_version => '27.05.00.000',
    maximum_version => undef,
    version         => $VERSION,
    # Koha's plugin management screen only renders some fields, not 'license', so the licence is
    # also stated in the description.
    description     => 'ILL backend for Koha\'s interlibrary loans module: borrowing and lending through Libris ILL (Libris fjärrlån, used in Sweden). Not for the other Libris services. Licensed under GPL-3.0-or-later.',
    license         => 'GPL-3.0-or-later',
    license_url     => 'https://www.gnu.org/licenses/gpl-3.0.html',
};

=pod

=encoding UTF8

=head1 NAME

Koha::Plugin::Com::OpenFifth::Libris - Koha ILL Backend for Libris ILL (used in Sweden)

=head1 SYNOPSIS

Koha ILL implementation for the "Libris" backend.

=head1 DESCRIPTION

=head2 Overview

We will be providing the Abstract interface which requires we implement the
following methods:
- create        -> initial placement of the request for an ILL order
- confirm       -> confirm placement of the ILL order
- renew         -> request a currently borrowed ILL be renewed in the backend
- update_status -> ILL module update hook: custom actions on status update
- cancel        -> request an already 'confirm'ed ILL order be cancelled
- status        -> request the current status of a confirmed ILL order
- status_graph  -> return a hashref of additional statuses

Each of the above methods will receive the following parameter from
ILL::Request.pm:

  {
      request    => $request,
      other      => $other,
  }

where:

- $REQUEST is the Illrequest object in Koha.  It's associated
  ILL::Request::Attributes can be accessed through the `illrequestattributes`
  method.
- $OTHER is any further data, generally provided through templates .INCs

Each of the above methods should return a hashref of the following format:

    return {
        error   => 0,
        # ^------- 0|1 to indicate an error
        status  => 'result_code',
        # ^------- Summary of the result of the operation
        message => 'Human readable message.',
        # ^------- Message, possibly to be displayed
        #          Normally messages are derived from status in INCLUDE.
        #          But can be used to pass API messages to the INCLUDE.
        method  => 'status',
        # ^------- Name of the current method invoked.
        #          Used to load the appropriate INCLUDE.
        stage   => 'commit',
        # ^------- The current stage of this method
        #          Used by INCLUDE to determine HTML to generate.
        #          'commit' will result in final processing by ILL::Request.pm.
        next    => 'illview'|'illlist',
        # ^------- When stage is 'commit', should we move on to ILLVIEW the
        #          current request or ILLLIST all requests.
        value   => {},
        # ^------- A hashref containing an arbitrary return value that this
        #          backend wants to supply to its INCLUDE.
    };

=head1 API

=head2 Class Methods

=cut

=head3 new

  my $backend = Koha::Plugin::Com::OpenFifth::Libris->new;

=cut

sub new {
    my ( $class, $args ) = @_;

    # Our base class needs the metadata
    $args->{'metadata'} = $metadata;
    $args->{'metadata'}->{'class'} = $class;

    return $class->SUPER::new($args);
}

=head2 Plugin methods

=head3 install

=head3 upgrade

Does nothing (returns 0, with a warning) on a Koha without the ILL supply drivers.
Otherwise it creates the supply tables, then moves the open requests to us into the
supply framework (L<Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate>), and warns
one summary line without personal data:

  Libris ILL backend: migrated N requests to supply requests, skipped N, errors N

C<migrated> counts the requests that were migrated or linked to an existing supply request
(C<migrated>, C<linked>, C<linked_closed>); C<skipped> are the ones that need an operator,
for example while C<AnonymousPatron> is not set; C<errors> failed and were left as they were.
When something was skipped or failed the line ends with C<; run tools/migrate_supply.pl -v
for details>. The counts and the time are kept in the plugin data (C<last_supply_migration>,
shown on the configuration page). It runs on every upgrade and is idempotent. A failing
migration only warns (a line with "migration") and logs a safe reason (never the text of the
error); the upgrade still succeeds and F<tools/migrate_supply.pl> can be run again.

The migration is skipped when the environment variable C<LIBRIS_SKIP_UPGRADE_MIGRATION> is
set: F<tools/migrate_supply.pl> sets it, because Koha runs C<upgrade> from the plugin's
constructor when a newer version was installed, and the tool must not migrate before the
operator said C<--confirm>. Upgrading the plugin through the tool therefore does not
auto-migrate: the operator runs the tool.

The migration runs once however the upgrade is started. Koha builds the plugin again while
the migration runs (each event asks for the drivers, which constructs every enabled plugin)
and the new version is not recorded yet: such a nested C<upgrade> returns 1 and does nothing
(C<$MIGRATING>). Across processes (every Plack worker runs the upgrade when it first builds
the plugin) a MySQL user lock (C<GET_LOCK>, waited for one second) lets one of them migrate;
the others upgrade without migrating and without a summary line, and log that at info.

C<install> does not migrate. A fresh install on a site that still has requests of the 1.x
backend needs F<tools/migrate_supply.pl --confirm> once.

=head3 uninstall

=cut

sub uninstall {
    my ($self) = @_;
    $self->_supply_store->uninstall;
    return 1;
}

sub install {
    my ( $self, $args ) = @_;
    warn "Libris ILL backend: $_\n" for @{ $self->environment_warnings };
    return 0 unless $self->_supply_framework_available;
    $self->_supply_store->install;
    return 1;
}

# True while an upgrade of this process runs. The migration makes Koha build the plugin
# again (process_event asks the registry for the drivers, which constructs every enabled
# plugin), and the version is not recorded until the upgrade returns.
our $MIGRATING = 0;

sub upgrade {
    my ( $self, $args ) = @_;
    return 1 if $MIGRATING;
    local $MIGRATING = 1;
    warn "Libris ILL backend: $_\n" for @{ $self->environment_warnings };
    return 0 unless $self->_supply_framework_available;
    $self->_supply_store->install;
    $self->_migrate_to_supply unless $ENV{LIBRIS_SKIP_UPGRADE_MIGRATION};
    my $dt = dt_from_string();
    $self->store_data( { last_upgraded => $dt->ymd('-') . ' ' . $dt->hms(':') } );
    return 1;
}

# Moves the open requests to us into the supply framework (see Supply::Migrate), warns one
# summary line without personal data and keeps the counts as last_supply_migration. A failure
# only warns and logs a safe reason: the tool migrate_supply.pl can be run again, and so can the upgrade.
sub _migrate_to_supply {
    my ($self) = @_;

    # One process at a time: every Plack worker that starts on the new version runs the upgrade.
    my $dbh  = C4::Context->dbh;
    my $lock = _migration_lock_name();
    my ($locked) = eval { $dbh->selectrow_array( 'SELECT GET_LOCK(?, 1)', undef, $lock ) };
    unless ($locked) {
        eval { Koha::Logger->get( { interface => 'intranet' } )->info('Libris migration on upgrade: another process is migrating, nothing done here') };
        return;
    }

    my $ok = eval {
        require Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate;
        my $report = Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate->new( { plugin => $self } )->run( { dry_run => 0 } );
        my %n;
        $n{ $_->{result} }++ for @$report;
        my $migrated = ( $n{migrated} // 0 ) + ( $n{linked} // 0 ) + ( $n{linked_closed} // 0 );
        my ( $skipped, $errors ) = ( $n{skipped} // 0, $n{error} // 0 );
        warn sprintf( "Libris ILL backend: migrated %d requests to supply requests, skipped %d, errors %d%s\n",
            $migrated, $skipped, $errors, $skipped || $errors ? '; run tools/migrate_supply.pl -v for details' : '' );
        my $dt = dt_from_string();
        $self->store_data(
            {
                last_supply_migration => sprintf( '%s %s: migrated %d, skipped %d, errors %d',
                    $dt->ymd('-'), $dt->hms(':'), $migrated, $skipped, $errors )
            }
        );
        1;
    };
    unless ($ok) {
        my $error  = $@;
        my $reason = eval {
            require Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver;
            my $driver = Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver->new( { plugin => $self } );
            Koha::Plugin::Com::OpenFifth::Libris::Supply::Migrate::_safe_error( $driver, $error );
        } // 'error';
        eval { Koha::Logger->get( { interface => 'intranet' } )->error("Libris migration on upgrade failed: $reason") };
        warn "Libris ILL backend: the migration to supply requests failed, run tools/migrate_supply.pl -v to retry\n";
    }
    eval { $dbh->selectrow_array( 'SELECT RELEASE_LOCK(?)', undef, $lock ) };
    return;
}

# The name of the MySQL user lock (GET_LOCK) that keeps two processes from migrating at the
# same time. User locks are server-wide, so the name carries the database.
sub _migration_lock_name {
    return substr( 'libris_supply_migration.' . ( C4::Context->config('database') // '' ), 0, 64 );
}

sub _supply_store {
    my ($self) = @_;
    return Koha::Plugin::Com::OpenFifth::Libris::Supply::Store->new( { plugin => $self } );
}

# 1 when this Koha has the ILL supply drivers (Koha 27.05, or Bugs 44444/44483)
sub _supply_framework_available {
    return eval { require Koha::ILL::Supply::Driver; 1 } ? 1 : 0;
}

=head3 configure

Plugin configuration page. The settings are edited as form fields (see
C<config_fields>) and stored as JSON in the plugin data under the key
C<config>. The same page can import the settings of the legacy backend and of
the C<bm_librisill> plugin, and warns about leftovers of either.

=cut

sub configure {
    my ( $self, $args ) = @_;
    my $cgi = $self->{'cgi'};

    my $op = $cgi->param('op') // '';
    my ( @messages, @errors );
    my $before = $op =~ /^cud-import/ ? eval { $self->get_config } || {} : undef;

    if ( $op eq 'cud-save' ) {
        my $config = $self->_config_from_cgi( $cgi, $self->get_config );
        if ( my $err = $config->{_error} ) {
            push @errors, $err;
        } else {
            $self->save_config($config);
            push @messages, 'Configuration saved.';
        }
    } elsif ( $op eq 'cud-import-legacy' ) {
        my $config = eval { $self->import_legacy_config };
        push @errors, "Could not import the legacy configuration: $@" if $@ || !$config;
        push @messages, 'Imported and saved the settings from the legacy backend configuration file. Review the values below.' if $config;
    } elsif ( $op eq 'cud-import-bm' ) {
        my $config = eval { $self->import_bm_config };
        push @errors, "Could not import from the bm_librisill plugin: $@" if $@ || !$config;
        push @messages, 'Imported and saved the settings from the bm_librisill plugin. Review the values below.' if $config;
    }

    # Keys saved before they were encrypted are encrypted now
    if ( $self->_stored_keys_plain ) {
        if ( eval { $self->save_config( $self->get_config ); 1 } ) {
            push @messages, 'The saved Libris API keys have been encrypted.';
        } else {
            push @errors, 'The saved Libris API keys could not be encrypted: ' . clean_error($@);
        }
    }

    my $config = $self->get_config;

    # After an import: what it changed, to highlight
    my $changed = $before ? $self->changed_settings( $before, $config ) : { fields => {}, libraries => {}, other => [] };
    if ($before) {
        my $n = scalar( keys %{ $changed->{fields} } ) + scalar( keys %{ $changed->{libraries} } ) + scalar( @{ $changed->{other} } );
        push @messages, $n
            ? "$n setting" . ( $n == 1 ? '' : 's' ) . ' changed by the import, highlighted below'
                . ( @{ $changed->{other} } ? ' (and in the advanced box: ' . join( ', ', @{ $changed->{other} } ) . ')' : '' ) . '.'
            : 'The import changed nothing.';
    }

    my $template = $self->get_template( { file => 'configure.tt' } );
    my @fields   = map { +{ %$_, value => $self->_field_value( $_, $config ) } } @{ $self->config_fields };
    # The keys are never sent to the browser
    my @libs;
    foreach my $sigil ( sort keys %{ $config->{libraries} || {} } ) {
        my %library = %{ $config->{libraries}{$sigil} };
        delete $library{libris_key};
        push @libs, { %library, sigil => $sigil, changed => $changed->{libraries}{$sigil} };
    }

    $template->param(
        fields      => \@fields,
        changed     => $changed->{fields},
        cron_hook_disabled => $config->{disable_cron_hook} ? 1 : 0,
        libraries   => \@libs,
        advanced    => encode_json_pretty( { map { $_ => $config->{$_} } grep { defined $config->{$_} } @ADVANCED_KEYS } ),
        messages    => \@messages,
        errors      => \@errors,
        warnings    => $self->environment_warnings,
        supply_migration => scalar $self->retrieve_data('last_supply_migration'),
        itemtypes   => [ Koha::ItemTypes->search( {}, { order_by => 'itemtype' } )->as_list ],
        branches    => [ Koha::Libraries->search( {}, { order_by => 'branchcode' } )->as_list ],
        categories  => scalar Koha::Patron::Categories->search( {}, { order_by => 'categorycode' } ),
        notforloans => [ Koha::AuthorisedValues->search( { category => 'NOT_LOAN' } )->as_list ],
        debit_types => scalar Koha::Account::DebitTypes->search( { archived => 0 }, { order_by => 'code' } ),
    );
    $self->output_html( $template->output() );
}

=head2 Documentation viewer

The documentation is POD files in the plugin's F<docs> directory (so it is
installed with the .kpz). The plugin has a C<tool> method, which gives it a "Run
tool" action in Koha's plugin list, that shows it as HTML.

=cut

# The pages that can be viewed: name used in the URL, title, file in docs/, what it is about
our @DOC_PAGES = (
    [ config     => 'Configuration', 'config.pod',     'The preferences and every setting, notices and OPAC tips.' ],
    [ cron       => 'Cronjobs',      'cron.pod',       'Running the import, refresh, circulation sync and reminders.' ],
    [ migration  => 'Migration',     'migration.pod',  'Moving from the old backend or from bm_librisill.' ],
    [ flow       => 'Workflow',      'flow.pod',       'The Libris ILL workflow and how it maps to statuses.' ],
    [ supply     => 'Supply requests', 'supply.pod',   'Requests to us as supply requests: statuses, actions, closing and what is not done.' ],
    [ reports    => 'Reports',       'reports.pod',    'Reports to save in the Reports module.' ],
);

=head3 docs_pages

The list of viewable documentation pages, each a hashref with C<name>, C<title>,
C<file> and C<summary>.

=cut

sub docs_pages {
    return map { +{ name => $_->[0], title => $_->[1], file => $_->[2], summary => $_->[3] } } @DOC_PAGES;
}

=head3 render_doc

  my $html = $plugin->render_doc('cron');

The named documentation page as an HTML fragment (headings start at h2), or
undef if there is no such page. Only the names in C<docs_pages> are accepted, so
a request can not read any other file. References to the other pages, like
F<docs/cron.pod>, become links to them.

=cut

sub render_doc {
    my ( $self, $name ) = @_;
    return unless defined $name;
    my ($page) = grep { $_->{name} eq $name } docs_pages();
    return unless $page;

    my $file = $self->bundle_path . '/docs/' . $page->{file};
    return unless -r $file;

    require Pod::Simple::XHTML;
    my $pod = Pod::Simple::XHTML->new;
    $pod->html_header('');
    $pod->html_footer('');
    $pod->html_h_level(2);
    $pod->index(0);
    $pod->output_string( \my $html );
    $pod->parse_file($file);

    # "F<docs/cron.pod>" is how the pages refer to each other: make those links
    my $url = '/cgi-bin/koha/plugins/run.pl?class=' . ref($self) . '&amp;method=tool&amp;page=';
    my $names = join '|', map { quotemeta $_->{name} } docs_pages();
    my %file_to_name = map { $_->{file} => $_->{name} } docs_pages();
    $html =~ s{<i>(?:docs/)?(\w+\.pod)</i>}{ exists $file_to_name{$1} ? qq{<a href="$url$file_to_name{$1}"><i>docs/$1</i></a>} : "<i>docs/$1</i>" }ge;

    return $html;
}

=head3 tool

The documentation viewer, run from the plugin list (Actions, Run tool). Shows an
index of the pages, or the page named by the C<page> parameter.

=cut

sub tool {
    my ( $self, $args ) = @_;
    my $cgi = $self->{cgi};

    my $requested = $cgi->param('page');
    my ($current) = defined $requested ? grep { $_->{name} eq $requested } docs_pages() : ();
    my $error     = ( defined $requested && length $requested && !$current ) ? 'There is no such documentation page.' : undef;

    my $template = $self->get_template( { file => 'docs.tt' } );
    $template->param(
        pages   => [ docs_pages() ],
        current => $current,
        doc_html => $current ? $self->render_doc( $current->{name} ) : undef,
        error   => $error,
    );
    $self->output_html( $template->output() );
}

=head3 config_fields

Returns the list of simple settings shown on the configuration page. Each is a
hashref with C<name>, C<type> (text, int, bool, itemtype, branch, category,
notforloan, choice, list), C<label> and C<help>.

=cut

sub config_fields {
    return [
        { name => 'ill_branch',            type => 'branch',   label => 'ILL branch',                  help => 'Library that data about partner libraries is tied to.' },
        { name => 'ill_itemtype',          type => 'itemtype', label => 'ILL item type',               help => 'Item type for items created for ILL documents.' },
        { name => 'ill_closed_itemtype',   type => 'itemtype', label => 'Closed ILL item type',        help => 'Item type used when an ILL is done. Use the same as the ILL item type to not differentiate.' },
        { name => 'ill_callnumber',        type => 'text',     label => 'Call number',                 help => 'Call number added to all items created by ILL.' },
        { name => 'ill_notforloan',        type => 'notforloan', default => 0, label => 'Not for loan status',       help => 'Must exist in the NOT_LOAN authorised value category. Default 0.' },
        { name => 'unknown_patron',        type => 'int',      label => 'Unknown patron (borrowernumber)', help => 'Dummy patron used when a real patron can not be found.' },
        { name => 'unknown_biblio',        type => 'int',      label => 'Unknown biblio (biblionumber)',   help => 'Dummy record used when a real record can not be found.' },
        { name => 'libris_borrowernumber', type => 'int',      label => 'Libris patron (borrowernumber)',  help => 'Patron that automatic ILL comments are added as.' },
        { name => 'partner_code',          type => 'category', label => 'Partner library category',    help => 'Patron category that lending libraries are added to.' },
        { name => 'update_library_data',   type => 'bool', default => 0,     label => 'Update library data',         help => 'Update saved partner library patrons when data is fetched again.' },
        { name => 'close_article_request_on_receive', type => 'bool', default => 0, label => 'Close article requests on receive', help => 'Close (delete record and item, anonymise request) immediately when an article/copy is received.' },
        { name => 'update_lastseen_for_articlecopies', type => 'bool', default => 0, label => 'Article copies update "last seen"', help => 'Record the patron as active when an article/copy is received for them. Koha only does so if "article" is selected in the TrackLastPatronActivityTriggers preference.' },
        { name => 'delete_article_request_on_close',  type => 'bool', default => 0, label => 'Delete article requests on close',  help => 'Delete the whole request when a Kopia request is closed. Irreversible.' },
        { name => 'close_on_return',       type => 'bool', default => 1,     label => 'Close requests when returned', help => 'Yes (the default when not set): when the patron returns a loan the request is closed at once (anonymised, item and record deleted). No: it stops at Återlämnad and stays in the ILL list, with the item in the catalogue, until staff press Avsluta. Use No if items must be sent back to the lending library before they are removed.' },
        { name => 'patron_id_field',       type => 'text', default => 'cardnumber',     label => 'Patron identifier field',     help => 'Borrower field matched against the Libris user_id (default: cardnumber).' },
        { name => 'patron_id_field_alt',   type => 'text',     label => 'Alternative patron field',    help => 'Checked if no patron is found with the main field.' },
        { name => 'patron_id_attributes',  type => 'list',     label => 'Patron identifier attributes', help => 'Comma separated extended patron attribute codes to also look in.' },
        { name => 'ill_charge_type',       type => 'debittype', label => 'Default fee type',            help => 'Preselected as the type when a fee is charged on receiving or renewing. Staff can still choose another.' },
        { name => 'ill_charge_description', type => 'text',    label => 'Default fee description',     help => 'Filled in as the fee description when receiving or renewing. Staff can still change it.' },
        { name => 'item_level_holds',      type => 'bool', default => 0,     label => 'Item level holds',            help => 'Place holds on the item rather than the record.' },
        { name => 'item_homebranch_equals_ill_branch', type => 'bool', default => 0, label => 'Item homebranch is the ILL branch', help => 'Otherwise the patron\'s library is used.' },
        { name => 'recordid_limit',        type => 'int', default => 100,      label => 'Record ID limit',             help => 'Die if more than this many copies of a record already exist (default 100).' },
        { name => 'date_due_period',       type => 'choice',   label => 'Due date source',             help => 'Which Libris loan period becomes the due date.', options => [ 'due_date_guar', 'due_date_max' ] },
        { name => 'disable_cron_hook',     type => 'bool', default => 0,     section => 'cron', label => 'Disable the plugin cron hook', help => 'Yes if you run the processors from your own crontab lines (process_ill_backend_wide_processors.pl), so plugins_nightly.pl does not run them a second time. Default: No (the hook runs).' },
        { name => 'cron_modes',            type => 'list', default => ['outgoing'],     section => 'cron', label => 'Modes fetched by the cron hook', help => 'outgoing is the nightly import of our own requests. The supply poll reads the other modes (recent, incoming, may_reserve, notfullfilled, delivered) for requests to us: those named here, or all five when none is.' },
        { name => 'libris_api_url',        type => 'text',     label => 'Libris API URL (optional)',   help => 'Override the Libris ILL API base URL, e.g. for testing.' },
    ];
}

sub _field_value {
    my ( $self, $field, $config ) = @_;
    my $v = $config->{ $field->{name} } // $field->{default};
    return '' unless defined $v;
    return join( ', ', @$v ) if ref $v eq 'ARRAY';
    return $v;
}

# What the settings are in effect: the saved value, or else the default the code uses
sub _effective_value {
    my ( $self, $field, $config ) = @_;
    return $self->_field_value( $field, $config );
}

=head3 changed_settings

  my $changed = $plugin->changed_settings( $before, $after );

Compares two configurations as the configuration page shows them (a setting that
is not saved counts as its default) and returns C<< { fields => { name => 1 },
libraries => { sigil => 'new' | 'key' }, other => [ names ] } >>: the settings
whose value changed, the libraries that were added or got another key, and any
other (structured) settings that changed. Used to highlight what an import did.

=cut

sub changed_settings {
    my ( $self, $before, $after ) = @_;
    my $changed = { fields => {}, libraries => {}, other => [] };
    my %known = map { $_->{name} => 1 } @{ $self->config_fields };
    foreach my $f ( @{ $self->config_fields } ) {
        $changed->{fields}{ $f->{name} } = 1
            if $self->_effective_value( $f, $before ) ne $self->_effective_value( $f, $after );
    }
    foreach my $sigil ( keys %{ $after->{libraries} || {} } ) {
        my $old = $before->{libraries}{$sigil};
        if ( !$old ) { $changed->{libraries}{$sigil} = 'new' }
        elsif ( ( $old->{libris_key} // '' ) ne ( $after->{libraries}{$sigil}{libris_key} // '' ) ) {
            $changed->{libraries}{$sigil} = 'key';
        } elsif ( grep { ( $old->{$_} // '' ) ne ( $after->{libraries}{$sigil}{$_} // '' ) } @SIGIL_SETTINGS ) {
            $changed->{libraries}{$sigil} = 'settings';
        }
    }
    my $json = JSON->new->canonical;
    foreach my $k ( sort keys %$after ) {
        next if $known{$k} || $k eq 'libraries';
        push @{ $changed->{other} }, $k
            if $json->encode( $before->{$k} // undef ) ne $json->encode( $after->{$k} );
    }
    return $changed;
}

# Settings from an import go over the saved ones, but only the settings the import has: what it
# does not mention stays as it is (a saved value, or else the default)
sub _merge_config {
    my ( $existing, $incoming ) = @_;
    my $merged = { %$existing, libraries => { %{ $existing->{libraries} || {} } } };
    foreach my $k ( keys %$incoming ) {
        next unless defined $incoming->{$k};
        if ( $k eq 'libraries' ) {
            next unless ref $incoming->{$k} eq 'HASH';
            foreach my $sigil ( keys %{ $incoming->{libraries} } ) {
                $merged->{libraries}{$sigil} = { %{ $merged->{libraries}{$sigil} || {} }, %{ $incoming->{libraries}{$sigil} } };
            }
        } else {
            $merged->{$k} = $incoming->{$k};
        }
    }
    return $merged;
}

# Build a config hash from the submitted form. Empty values are left out, so
# that "not set" and "set" can be told apart by the code (it uses `defined`).
sub _config_from_cgi {
    my ( $self, $cgi, $existing ) = @_;
    $existing ||= {};
    my $config = {};

    foreach my $f ( @{ $self->config_fields } ) {
        my $v = $cgi->param( 'cfg_' . $f->{name} );
        next unless defined $v && $v ne '';
        $v =~ s/^\s+|\s+$//g;
        if ( $f->{type} eq 'list' ) {
            $config->{ $f->{name} } = [ grep { $_ ne '' } map { s/^\s+|\s+$//gr } split /,/, $v ];
        } elsif ( $f->{type} eq 'int' || $f->{type} eq 'bool' ) {
            return { _error => "$f->{label} must be a number" } unless $v =~ /^\d+$/;
            $config->{ $f->{name} } = $v + 0;
        } else {
            $config->{ $f->{name} } = $v;
        }
    }

    my @sigils = $cgi->multi_param('lib_sigil');
    my @keys   = $cgi->multi_param('lib_key');
    my %values = map { $_ => [ $cgi->multi_param("lib_$_") ] } @SIGIL_SETTINGS;
    foreach my $i ( 0 .. $#sigils ) {
        my ( $sigil, $key ) = ( $sigils[$i] // '', $keys[$i] // '' );
        $sigil =~ s/^\s+|\s+$//g;
        $key   =~ s/^\s+|\s+$//g;
        next if $sigil eq '' && $key eq '';
        # The saved keys are never shown, so an empty key for a saved sigil means "keep it"
        $key = $existing->{libraries}{$sigil}{libris_key} // '' if $key eq '' && $sigil ne '';
        return { _error => 'Every library needs both a sigil and a Libris API key' } if $sigil eq '' || $key eq '';
        my $library = { libris_key => $key };
        foreach my $setting (@SIGIL_SETTINGS) {
            # A setting that is not on the form at all keeps its saved value
            my $value =
                  @{ $values{$setting} }
                ? $values{$setting}[$i]
                : $existing->{libraries}{$sigil}{$setting};
            $value //= '';
            $value =~ s/^\s+|\s+$//g;
            $library->{$setting} = $value if $value ne '';
        }
        $config->{libraries}{$sigil} = $library;
    }
    return { _error => 'At least one library (sigil and key) is required' } unless $config->{libraries};

    my $adv = $cgi->param('advanced');
    if ( defined $adv && $adv =~ /\S/ ) {
        my $parsed = eval { decode_json( _to_bytes($adv) ) };
        return { _error => "Advanced options are not valid JSON: $@" } if $@ || ref $parsed ne 'HASH';
        foreach my $k (@ADVANCED_KEYS) { $config->{$k} = $parsed->{$k} if defined $parsed->{$k} }
        if ( my $problem = validate_reminders( $config->{reminders} ) ) {
            return { _error => $problem };
        }
    }
    return $config;
}

=head3 validate_reminders

  my $problem = validate_reminders( $config->{reminders} );

Returns a text that says what is wrong with the C<reminders> setting, or undef
if it is fine (or not set). The keys must be the types of request that the
Reminders processor looks for, C<Lån> and C<Kopia>, each a list of
C<days_after> (a number of days) and C<letter_code>. A misspelt key would
otherwise silently mean no reminders.

=cut

sub validate_reminders {
    my ($reminders) = @_;
    return undef unless defined $reminders;
    return 'reminders must be an object with the keys Lån and Kopia' unless ref $reminders eq 'HASH';
    my %known = map { $_ => 1 } ( 'Lån', 'Kopia' );
    foreach my $type ( sort keys %$reminders ) {
        return "reminders: unknown type '$type', it must be Lån or Kopia" unless $known{$type};
        my $list = $reminders->{$type};
        return "reminders: $type must be a list" unless ref $list eq 'ARRAY';
        foreach my $i ( 0 .. $#$list ) {
            my $r = $list->[$i];
            return "reminders: $type number " . ( $i + 1 ) . ' must have days_after and letter_code'
                unless ref $r eq 'HASH';
            return "reminders: $type number " . ( $i + 1 ) . ': days_after must be a number of days'
                unless defined $r->{days_after} && $r->{days_after} =~ /^\d+$/;
            return "reminders: $type number " . ( $i + 1 ) . ': letter_code is missing'
                unless defined $r->{letter_code} && length $r->{letter_code};
        }
    }
    return undef;
}

sub _to_bytes { my ($s) = @_; utf8::encode($s) if utf8::is_utf8($s); return $s }

sub encode_json_pretty { return JSON->new->canonical->pretty->encode( $_[0] ) }

=head3 get_config

  my $config = $plugin->get_config;

The configuration saved on the configuration page, as a hashref (empty if
nothing has been saved). The API keys are stored encrypted (see
C<save_config>) and returned decrypted here, so the result must never be shown
or logged.

=head3 save_config

=cut

sub get_config {
    my ($self) = @_;
    my $config = $self->_raw_config;
    foreach my $lib ( values %{ $config->{libraries} || {} } ) {
        $lib->{libris_key} = _decrypt_secret( $lib->{libris_key} ) if defined $lib->{libris_key};
    }
    return $config;
}

sub _raw_config {
    my ($self) = @_;
    my $json = $self->retrieve_data('config');
    return {} unless $json;
    my $config = eval { decode_json( _to_bytes($json) ) };
    die "The saved Libris configuration is not valid JSON, save the configuration page again: $@" if $@ || ref $config ne 'HASH';
    return $config;
}

# True if a saved API key is not encrypted yet (saved by an earlier version)
sub _stored_keys_plain {
    my ($self) = @_;
    my $config = eval { $self->_raw_config } or return 0;
    return scalar grep { defined $_->{libris_key} && $_->{libris_key} !~ /^enc1:/ } values %{ $config->{libraries} || {} };
}

sub save_config {
    my ( $self, $config ) = @_;
    my $copy = { %$config, libraries => { map { $_ => { %{ $config->{libraries}{$_} } } } keys %{ $config->{libraries} || {} } } };
    foreach my $lib ( values %{ $copy->{libraries} } ) {
        $lib->{libris_key} = _encrypt_secret( $lib->{libris_key} ) if defined $lib->{libris_key};
    }
    $self->store_data( { config => JSON->new->canonical->encode($copy) } );
    return $config;
}

# The API keys are stored encrypted with the Koha encryption_key (koha-conf.xml), marked with
# "enc1:". An unmarked value was saved by an earlier version and is read as it is.
sub _encrypt_secret {
    my ($value) = @_;
    return $value if $value =~ /^enc1:/;
    my $hex = eval { require Koha::Encryption; Koha::Encryption->new->encrypt_hex($value) };
    die "The Libris API keys can not be stored: they are encrypted with the encryption_key of koha-conf.xml, and it is not set. "
        . "Set it (see the Koha documentation) and try again.\n"
        unless defined $hex;
    return "enc1:$hex";
}

sub _decrypt_secret {
    my ($value) = @_;
    return $value unless $value =~ s/^enc1://;
    my $plain = eval { require Koha::Encryption; Koha::Encryption->new->decrypt_hex($value) };
    die "A saved Libris API key can not be decrypted. Is the encryption_key in koha-conf.xml the same as when it was saved? "
        . "Enter the keys again on the configuration page.\n"
        unless defined $plain;
    return $plain;
}

=head3 import_legacy_config

Reads the YAML file named by C<interlibrary_loans/libris_config> in koha-conf.xml
(the configuration of the old Base.pm backend) and saves what it has into the
plugin configuration. Only the settings in the file are changed; everything else
stays as it is. This is the only place YAML is used.

=cut

sub import_legacy_config {
    my ($self) = @_;
    my $file = _legacy_config_file() or die "No libris_config in koha-conf.xml\n";
    require YAML::XS;
    my $config = YAML::XS::LoadFile($file);
    die "$file is not a YAML mapping\n" unless ref $config eq 'HASH';
    return $self->save_config( _merge_config( $self->get_config, $config ) );
}

sub _legacy_config_file {
    my $ill = C4::Context->config('interlibrary_loans');
    return ref $ill eq 'HASH' ? $ill->{libris_config} : undef;
}

=head3 import_bm_config

Copies the settings of the C<bm_librisill> plugin (API keys, item type and not
for loan status) into this plugin's configuration. Only the settings that
bm_librisill has are changed; everything else stays as it is.

=cut

sub import_bm_config {
    my ($self) = @_;
    my $bm = _bm_plugin_data() or die "The bm_librisill plugin has no saved configuration\n";
    my %incoming;
    if ( $bm->{apikeys} ) {
        require YAML::XS;
        my $keys = YAML::XS::Load( _to_bytes( $bm->{apikeys} ) );
        $incoming{libraries}{$_} = { libris_key => $keys->{$_} } for keys %$keys;
    }
    $incoming{ill_itemtype}   = $bm->{itemtype}   if $bm->{itemtype};
    $incoming{ill_notforloan} = $bm->{notforloan} if defined $bm->{notforloan} && $bm->{notforloan} ne '';
    my $config = _merge_config( $self->get_config, \%incoming );
    $config->{ill_callnumber} //= 'FJÄRRLÅN';    # hardcoded by bm_librisill, so not a setting that can overwrite one
    return $self->save_config($config);
}

sub _bm_plugin_data {
    my $class = 'Koha::Plugin::Com::BM::BM_librisill';
    my $dbh   = C4::Context->dbh;
    my $rows  = $dbh->selectall_arrayref(
        'SELECT plugin_key, plugin_value FROM plugin_data WHERE plugin_class = ?', undef, $class );
    return unless $rows && @$rows;
    return { map { $_->[0] => $_->[1] } @$rows };
}

=head3 environment_warnings

Returns a list of strings describing leftovers that should be cleaned up: the
old Base.pm backend, its koha-conf setting, and the bm_librisill plugin.

=cut

sub environment_warnings {
    my ($self) = @_;
    my @warnings;

    push @warnings, "This Koha has no ILL supply drivers (needs Koha 27.05): requests to us cannot be handled."
        unless $self->_supply_framework_available;

    my $ill = C4::Context->config('interlibrary_loans');
    my $dir = ref $ill eq 'HASH' ? $ill->{backend_directory} : undef;
    if ( $dir && -e "$dir/Libris/Base.pm" ) {
        push @warnings,
            "The old Libris backend is still installed in $dir/Libris. This plugin takes precedence over it, "
            . "but it should be removed (together with any cron jobs that run its scripts), so the two can not be mixed up.";
    }
    if ( _legacy_config_file() ) {
        push @warnings,
            "koha-conf.xml still has interlibrary_loans/libris_config (" . _legacy_config_file() . "). "
            . ( $self->retrieve_data('config')
            ? 'It is ignored now that the plugin is configured, and can be removed.'
            : 'It is used until you save a configuration here. Use "Import legacy configuration" to copy it.' );
    }
    if ( _bm_plugin_data() ) {
        push @warnings,
            "The bm_librisill plugin is installed. It imports and answers the same Libris requests. "
            . "Migrate with Koha/Plugin/Com/OpenFifth/Libris/tools/migrate_from_bm_librisill.pl, then disable the plugin.";
    }
    foreach my $type ( sort keys %{ $self->get_config->{reminders} || {} } ) {
        my $list = $self->get_config->{reminders}{$type};
        next unless ref $list eq 'ARRAY';
        foreach my $code ( uniq map { ref $_ eq 'HASH' ? ( $_->{letter_code} // () ) : () } @$list ) {
            next if Koha::Notice::Templates->search( { module => 'ill', code => $code } )->count;
            push @warnings,
                "The reminder letter $code (for $type) does not exist in the module Interlibrary loans, so no such reminder can be sent. "
                . "Add it under Tools > Notices and slips.";
        }
    }
    return \@warnings;
}

=head3 ill_supply_driver

Hook for the C<ill_supply_driver> plugin category (Koha 27.05, or Bugs
44444/44483): returns the Libris supply driver, or nothing when this Koha has no
supply drivers. Cheap on purpose, the registry calls it often: the driver does
not load the configuration until it needs it.

=cut

sub ill_supply_driver {
    my ($self) = @_;
    return unless _supply_framework_available();
    require Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver;
    return Koha::Plugin::Com::OpenFifth::Libris::Supply::Driver->new( { plugin => $self } );
}

=head3 ill_backend

Required method for the C<ill_backend> plugin category. Returns the backend
name, which is also stored in illrequests.backend.

=cut

sub ill_backend {
    my ( $class, $args ) = @_;
    return 'Libris';
}

=head2 Functions

=head3 load_config

  my $config = Koha::Plugin::Com::OpenFifth::Libris::load_config();

Returns the Libris configuration as a hashref. It can be called as a plain
function (the cron scripts do). The configuration saved on the plugin
configuration page is used. If none is saved, the legacy YAML file named by
C<interlibrary_loans/libris_config> in koha-conf.xml is read, to ease migration
from the old backend.

=cut

sub load_config {
    my $plugin = __PACKAGE__->new( { enable_plugins => 1 } );
    my $config = $plugin ? $plugin->get_config : {};
    return $config if %$config;

    if ( my $file = _legacy_config_file() ) {
        require YAML::XS;
        return YAML::XS::LoadFile($file);
    }
    die "No Libris configuration found. Configure the plugin first.\n";
}

=head3 clean_error

  my $text = clean_error($@);

An exception as one trimmed line of text. DBIx::Class wraps what dies inside a
transaction as C<{UNKNOWN}: message at file line N>, where the location is that
of the transaction code and not of the problem, so that is removed.

=cut

sub clean_error {
    my ($error) = @_;
    $error = "$error";
    if ( $error =~ s/\A\{UNKNOWN\}: // ) {
        $error =~ s/ at \S+ line \d+\.?\s*\z//;
    }
    $error =~ s/\s+\z//;
    return $error;
}

=head3 api_base_url

The Libris ILL API base URL, overridable with C<libris_api_url> in the config.

=cut

sub api_base_url {
    my ($config) = @_;
    return ( $config && $config->{libris_api_url} ) || 'https://iller.libris.kb.se/librisfjarrlan/api';
}


=head2 Request data helpers

=head3 insert_or_update_attributes

  insert_or_update_attributes( $illrequest, $libris_request_hashref );

Saves the data of a request from the Libris API as ILL request attributes
(flattening recipients, receiving_library and end_user), adding the aliases
Koha's ILL table expects, and removing attributes that are no longer present.

=cut

# Special treatment for some metadata elements, to make them show up in the main ILL table
# Libris metadata elements on the left, Koha ILL metadata elements on the right
my %metadata_map = (
    'media_type' => 'type',
    'title_of_article' => 'article_title',
    'volume_designation' => 'volume',
);

sub insert_or_update_attributes {
    my $illrequest = shift;
    my $req = shift;

    my %existing = ();

    my $a = $illrequest->extended_attributes;
    while (my $attr = $a->next) {
    next if $attr->type eq 'libris_sigil';    # ours, not part of the data from Libris
    $existing{$attr->type} = 0;
    }

    foreach my $attr ( keys %{ $req } ) {
    if ( $attr eq 'recipients' ) {
        my @recipients = @{ $req->{ 'recipients' } };
        my $recip_count = 1;
        foreach my $recip ( @recipients ) {
        foreach my $key ( keys %{ $recip } ) {
            $existing{$attr . "_$recip_count" . "_$key"} = 1;
            insert_or_update_attribute(
            $illrequest,
            $attr . "_$recip_count" . "_$key",
            $recip->{ $key });
        }
        $recip_count++;
        }
            # receiving_library and end_user are hashes, so we need to flatten them out
    } elsif ( $attr eq 'receiving_library' || $attr eq 'end_user' ) {
        my $end_user = $req->{ $attr };
        foreach my $data ( keys %{ $end_user } ) {
        $existing{$attr . "_$data"} = 1;
        insert_or_update_attribute(
            $illrequest,
            $attr . "_$data",
            $req->{ $attr }->{ $data });
        }
    } else {
        # Add lf_number (Libris ILL request ID) at the end of the title. This is a workaround while we wait for
        # Koha Bug 21834 - Display illrequests.orderid in the table of ILL requests
        if ( $attr eq 'title' ) {
        $illrequest->{ 'title' } .= ' [' . $req->{ 'lf_number' } . ']';
        }
        $existing{$attr} = 1;
        insert_or_update_attribute(
        $illrequest,
        $attr,
        $req->{ $attr });
    }
    # Special treatment for some metadata elements, to make them show up in the main ILL table
    # Only add if we have a mapping from the Libris metadata
    if ( defined $metadata_map{ $attr } ) {
        $existing{$metadata_map{ $attr }} = 1;
        insert_or_update_attribute(
        $illrequest,
        $metadata_map{ $attr },
        $req->{ $attr });
    }
    }

    foreach my $attr (keys %existing) {
    if (!$existing{$attr}) {
        insert_or_update_attribute($illrequest, $attr, undef);
    }
    }
}

sub insert_or_update_attribute {
    my ($illrequest, $attribute, $value) = @_;


    my $existing = $illrequest->extended_attributes->find(
    {
        illrequest_id => $illrequest->illrequest_id,
        type => $attribute
    });

    if (defined $existing) {
    if (!defined $value) {
        $existing->delete;
    } else {
        $existing->value($value)->store;
    }
    } else {
    if (!defined $value) {
    } else {
        Koha::ILL::Request::Attribute->new(
        {
            illrequest_id => $illrequest->illrequest_id,
            type => $attribute,
            value => $value
        })->store;
    }
    }
}


=head3 config_for_sigil

    my $sigil_config = config_for_sigil( $config, $sigil );

A copy of the configuration as it applies to one library: C<libris_sigil> and
C<libris_key> are set, and the settings in C<@SIGIL_SETTINGS> that the library
has a value for replace the general ones.

=cut

sub config_for_sigil {
    my ( $config, $sigil ) = @_;
    my $library = $config->{libraries}{$sigil} || {};
    my %c       = ( %$config, libris_sigil => $sigil, libris_key => $library->{libris_key} );
    foreach my $key (@SIGIL_SETTINGS) {
        $c{$key} = $library->{$key} if defined $library->{$key} && $library->{$key} ne '';
    }
    return \%c;
}

=head3 sigil_for_request

The configured sigil a request belongs to, or nothing. Requests that are older
than the C<libris_sigil> attribute have our sigil in C<requesting_library>, if
we placed them.

=cut

sub sigil_for_request {
    my ( $config, $request ) = @_;
    foreach my $type (qw( libris_sigil requesting_library )) {
        my $attribute = $request->extended_attributes->find( { type => $type } ) or next;
        return $attribute->value if $config->{libraries}{ $attribute->value };
    }
    return;
}

=head3 fetch_request

  my $req = fetch_request( $config, $sigil, $orderid );

Fetches one request from the Libris API as the library with the given sigil.
Returns undef if Libris does not have it, or if the sigil has no key. Dies if
Libris can not be reached or answers with an error, so that a failure is not
mistaken for "no such request".

=cut

sub fetch_request {
    my ( $config, $sigil, $orderid ) = @_;
    return unless $config->{libraries}{$sigil}{libris_key};
    return Koha::Plugin::Com::OpenFifth::Libris::Supply::Client->new( { config => $config } )->request( $sigil, $orderid );
}

=head2 Migration from bm_librisill

=head3 migrate_from_bm

  my @report = migrate_from_bm( $config, { dry_run => 1 } );

The C<bm_librisill> plugin keeps no requests in Koha's ILL module: each
borrowed item is a biblio and an item (item type from its configuration), and
the stage it is at is only visible from the item. This finds those items, looks
each order up in Libris with the configured sigils, and creates a Libris ILL
request attached to the existing biblio and item, so the item continues its life
in the ILL module. Items already linked to a request are skipped. The item type
is changed to C<ill_itemtype>.

The order number is in the non-public item note: just the number until the item
is registered as arrived, then C<+E<lt>active libraryE<gt> E<lt>numberE<gt>>
(see C<_bm_order_id>). The status of the request comes from the item, since that
is what bm_librisill's pages were showing:

=over 4

=item * checked out - C<IN_UTL> (on loan)

=item * arrived (note starts with C<+>), not checked out, no hold - C<IN_RET>
(returned: back in the library, waiting to go back to the lending library). This
is what bm_librisill's "returned" page showed. Unless C<close_on_return> is 0, the
CircStatus processor closes it, so set that first if the item should stay until
staff press Avsluta.

=item * arrived, with a hold - C<IN_ANK> (arrived, waiting for the patron)

=item * not arrived - the status Libris reports

=back

The patron is the one with the checkout, then the hold, then the last patron to
have returned the item, then the Libris C<user_id>, then C<unknown_patron>.

Returns a list of hashrefs C<{ orderid, itemnumber, result, detail }>, where
C<result> is one of C<migrated>, C<would_migrate>, C<skipped>, C<not_found> (Libris
does not know the order) or C<error> (Libris could not be asked, or the request
could not be created; nothing is changed for that item).

=cut

sub migrate_from_bm {
    my ( $config, $opts ) = @_;
    $opts ||= {};

    my $bm       = _bm_plugin_data() || {};
    my $itemtype = $bm->{itemtype} || $config->{ill_itemtype}
        or die "No item type known for the bm_librisill items\n";

    my $items = Koha::Items->search( { itype => $itemtype, itemnotes_nonpublic => { '!=' => undef } } );
    my @report;

    while ( my $item = $items->next ) {
        my $orderid = _bm_order_id( $item->itemnotes_nonpublic );
        next unless length $orderid;
        my $row = { orderid => $orderid, itemnumber => $item->itemnumber };
        push @report, $row;

        if ( Koha::ILL::Requests->find( { orderid => $orderid } ) ) {
            @$row{qw(result detail)} = ( 'skipped', 'a request with this order number already exists' );
            next;
        }

        # A failure to reach Libris is not the same as Libris not knowing the order
        my ( $req, $sigil, @fetch_errors );
        foreach my $s ( sort keys %{ $config->{libraries} || {} } ) {
            my $found = eval { fetch_request( $config, $s, $orderid ) };
            if ($@) {
                ( my $e = $@ ) =~ s/\s+\z//;
                push @fetch_errors, "$s: $e";
                next;
            }
            ( $req, $sigil ) = ( $found, $s ) and last if $found;
        }
        if ( !$req && @fetch_errors ) {
            @$row{qw(result detail)} = ( 'error', 'could not ask Libris: ' . join( '; ', @fetch_errors ) );
            next;
        }
        unless ($req) {
            @$row{qw(result detail)} = ( 'not_found', 'not found in Libris for any configured sigil' );
            next;
        }

        # Where is the item in its life?
        my $checkout = $item->checkout;
        my $hold     = Koha::Holds->search( { biblionumber => $item->biblionumber } )->next;
        my $arrived  = ( $item->itemnotes_nonpublic // '' ) =~ /^\s*\+/ ? 1 : 0;
        my ( $stage, $status );
        if    ($checkout)         { ( $stage, $status ) = ( 'on loan', 'IN_UTL' ) }
        elsif ( $arrived && $hold ) { ( $stage, $status ) = ( 'arrived', 'IN_ANK' ) }
        elsif ($arrived)          { ( $stage, $status ) = ( 'returned', 'IN_RET' ) }
        else                      { ( $stage, $status ) = ( 'not arrived', 'IN_' . ( translate_status( $req->{status} ) // 'UTEL' ) ) }

        # Who is it for?
        my $borrowernumber;
        if    ($checkout) { $borrowernumber = $checkout->borrowernumber }
        elsif ($hold)     { $borrowernumber = $hold->borrowernumber }
        elsif ( my $old = Koha::Old::Checkouts->search( { itemnumber => $item->itemnumber }, { order_by => { -desc => 'returndate' }, rows => 1 } )->next ) {
            $borrowernumber = $old->borrowernumber;
        }
        my $borrower = $borrowernumber ? Koha::Patrons->find($borrowernumber) : undef;
        if ( !$borrower && $req->{user_id} ) {
            ( my $uid = $req->{user_id} ) =~ s/ //g;
            $borrower = userid2borrower($uid);
        }
        $borrower ||= Koha::Patrons->find( $config->{unknown_patron} );
        unless ($borrower) {
            @$row{qw(result detail)} = ( 'skipped', 'no patron found and no unknown_patron configured' );
            next;
        }

        $row->{detail} = "sigil $sigil, $stage, status $status, patron " . $borrower->borrowernumber;
        $row->{detail} .= ', will be closed by CircStatus unless close_on_return is 0'
            if $status eq 'IN_RET' && ( !defined $config->{close_on_return} || $config->{close_on_return} );

        if ( $opts->{dry_run} ) {
            $row->{result} = 'would_migrate';
            next;
        }

        # All or nothing for an item: a request without its attributes would be skipped on a re-run
        my $ok = eval {
            Koha::Database->new->schema->txn_do( sub {
            my $illrequest = Koha::ILL::Request->new;
            $illrequest->load_backend('Libris');
            my $created = $illrequest->backend_create(
                {
                    orderid        => $req->{lf_number},
                    borrowernumber => $borrower->borrowernumber,
                    biblio_id      => $item->biblionumber,
                    branchcode     => $borrower->branchcode,
                    status         => $status,
                    placed         => '',
                    replied        => '',
                    completed      => '',
                    medium         => $req->{media_type},
                    accessurl      => '',
                    cost           => '',
                    notesopac      => '',
                    notesstaff     => '',
                    backend        => 'Libris',
                    stage          => 'from_api',
                }
            );
            die( ( $created->{message} || $created->{status} || 'unknown error' ) . "\n" ) if $created->{error};
            insert_or_update_attributes( $illrequest, $req );

            # Reminders count from the date received; the item's accession date is the closest we have
            if ( $arrived && $item->dateaccessioned ) {
                insert_or_update_attribute( $illrequest, 'date_received', "" . $item->dateaccessioned );
            }

            my $wanted = config_for_sigil( $config, $sigil )->{ill_itemtype};
            $item->itype($wanted)->store if $wanted && $item->itype ne $wanted;
            } );
            1;
        };
        unless ($ok) {
            @$row{qw(result detail)} = ( 'error', 'could not create the request: ' . clean_error($@) );
            next;
        }
        $row->{result} = 'migrated';
    }
    return @report;
}

=head3 _bm_order_id

  my $orderid = _bm_order_id( $itemnotes_nonpublic );

The Libris order number from the non-public item note of a bm_librisill item:
either the number alone, or C<+E<lt>active libraryE<gt> E<lt>numberE<gt>> once the
item has been registered as arrived.

=cut

sub _bm_order_id {
    my ($note) = @_;
    $note //= '';
    $note =~ s/^\s+|\s+$//g;
    return $1 if $note =~ /^\+\S*\s+(\S+)/;
    return $note;
}

=head2 ILL backend methods

=head3 new_ill_backend

Required method used by L<Koha::ILL::Request> load_backend.

=cut

sub new_ill_backend {
    my ( $self, $params ) = @_;
    $self->{_logger} = $params->{logger} if $params->{logger};
    $self->{_config} = $params->{config} if $params->{config};

    # Run by process_ill_backend_wide_processors.pl, see Processor/*.pm
    require Koha::Plugin::Com::OpenFifth::Libris::Processor::Import;
    require Koha::Plugin::Com::OpenFifth::Libris::Processor::Refresh;
    require Koha::Plugin::Com::OpenFifth::Libris::Processor::CircStatus;
    require Koha::Plugin::Com::OpenFifth::Libris::Processor::Reminders;
    $self->{backend_wide_processors} = [
        Koha::Plugin::Com::OpenFifth::Libris::Processor::Import->new,
        Koha::Plugin::Com::OpenFifth::Libris::Processor::Refresh->new,
        Koha::Plugin::Com::OpenFifth::Libris::Processor::CircStatus->new,
        Koha::Plugin::Com::OpenFifth::Libris::Processor::Reminders->new,
    ];
    return $self;
}

=head3 after_circ_action

Hook called by Koha after a checkout or a check-in. When an item that belongs to
one of our requests is checked out or in, the request is moved on at once
(received to on loan, on loan to returned, and closed if C<close_on_return>
allows), by the same code as the CircStatus processor, which stays as a safety net
for anything this does not catch. A problem here is logged and never reaches the
circulation, so a check-in is not stopped by it.

=cut

sub after_circ_action {
    my ( $self, $params ) = @_;
    my $ok = eval {
        my $action = $params->{action} // '';
        return 1 unless $action eq 'checkout' || $action eq 'checkin';
        my $checkout = $params->{payload}{checkout} or return 1;
        my $item = Koha::Items->find( $checkout->itemnumber ) or return 1;

        # Matched on the record only: the item belongs to one request, and the patron of a returned
        # checkout may already be anonymised (privacy setting), so it can not be used. update_request
        # checks the loan against the request's own patron.
        my $requests = Koha::ILL::Requests->search(
            {
                backend   => 'Libris',
                status    => $action eq 'checkin' ? [ 'IN_UTL', 'IN_ANK' ] : 'IN_ANK',
                biblio_id => $item->biblionumber,
            }
        );
        return 1 unless $requests->count;

        require Koha::Plugin::Com::OpenFifth::Libris::Processor::CircStatus;
        my $processor  = Koha::Plugin::Com::OpenFifth::Libris::Processor::CircStatus->new;
        my $ill_config = load_config();
        my $schema     = Koha::Database->new->schema;
        while ( my $request = $requests->next ) {
            # One transaction per request, so a failed close leaves it as it was
            eval {
                $schema->txn_do(
                    sub { $processor->update_request( $request, { plugin => $self, ill_config => $ill_config } ) } );
                1;
            } or warn 'Libris ILL backend: illrequest_id=' . $request->illrequest_id . ': ' . clean_error($@) . "\n";
        }
        1;
    };
    warn 'Libris ILL backend: after_circ_action failed: ' . clean_error($@) . "\n" unless $ok;
    return;
}

=head3 cronjob_nightly

Hook run by Koha's C<plugins_nightly.pl>. Despite the name it runs as often as
the crontab says: C<plugins_nightly.pl -m name=Libris> runs only this plugin.
It runs the processors that keep requests in step with Libris, in this order:
C<Import> in mode C<outgoing> (our own requests) for every configured sigil, if
C<cron_modes> contains it (default), then C<Refresh>, then C<CircStatus>. A failing step is logged
and does not stop the next. C<Reminders> is left out because it should run once
a day; run it with C<process_ill_backend_wide_processors.pl --processor Reminders>.

A lock prevents overlapping runs. The hook does nothing if C<disable_cron_hook> is
set on the configuration page.

=cut

sub cronjob_nightly {
    my ($self) = @_;

    # Switched off on the configuration page, e.g. when the processors run from their own crontab lines
    my $switch = eval { $self->get_config };
    return if $switch && $switch->{disable_cron_hook};

    require Koha::Script;
    require Try::Tiny;
    my $script = Koha::Script->new( { script => 'libris_cronjob_nightly', lock_name => 'libris_cronjob_nightly' } );
    my $locked = eval { $script->lock_exec; 1 };
    if ( !$locked ) {
        my $error = "$@";
        # Only a lock that is held means the last run is still going; anything else (e.g. the
        # lock directory is not writable) means cron will never run, which must be seen
        if ( $error =~ /Unable to acquire the lock/ ) {
            warn "Libris ILL backend: the previous cron run is still running, skipping this one\n";
            return;
        }
        die "Libris ILL backend: could not take the cron lock: $error\n";
    }

    my $config = eval { $self->get_config };
    die "Libris ILL backend: the saved configuration can not be read: $@" unless $config;
    unless ( %$config && $config->{libraries} ) {
        warn "Libris ILL backend: not configured, nothing to do\n";
        return;
    }
    my @modes = grep { $_ eq 'outgoing' } @{ $config->{cron_modes} || ['outgoing'] };

    my @processors = @{ ( $self->new_ill_backend( {} ) )->{backend_wide_processors} };
    my %processor  = map { $_->{name} => $_ } @processors;

    my @steps = ( ( map { [ Import => { mode => $_ } ] } @modes ), [ Refresh => {} ], [ CircStatus => {} ] );
    foreach my $step (@steps) {
        my ( $name, $options ) = @$step;
        eval { $processor{$name}->run( undef, $options ); 1 }
            or warn "Libris ILL backend: $name" . ( $options->{mode} ? " ($options->{mode})" : '' ) . " failed: $@";
    }
    return;
}

sub name {
    return "Libris";
}

=head3 capabilities

Query for optional capabilities.

The parameter $name is the name of the capability.

The return value should be the subroutine that implements the capability, or
false to indicate that capability is not implemented.

=cut

sub capabilities {
    my ( $self, $name ) = @_;

    return 0;
}

=head3 backend_metadata

Return a hashref containing canonical values from the key/value
illrequestattributes store.

=cut

sub backend_metadata {
    my ( $self, $request ) = @_;
    my $attrs = $request->extended_attributes;

    my $return;
    $return->{'Title'}
        = $attrs->find({type => 'title'})
        ? $attrs->find({type => 'title'})->value
        : '';
    $return->{'Author'}
        = $attrs->find({type => 'author'})
        ? $attrs->find({type => 'author'})->value
        : '';
    $return->{'Xstatus'}
        = $attrs->find({type => 'xstatus'})
        ? $attrs->find({type => 'xstatus'})->value
        : 'Okänd status';
    $return->{'Libris best.nr'}
        = $attrs->find({type => 'lf_number'})
        ? $attrs->find({type => 'lf_number'})->value
        : '';
    $return->{'Request ID'}
        = $attrs->find({type => 'request_id'})
        ? $attrs->find({type => 'request_id'})->value
        : '';
    $return->{'Typ'}
        = $attrs->find({type => 'media_type'})
        ? $attrs->find({type => 'media_type'})->value
        : '';
    $return->{'År'}
        = $attrs->find({type => 'year'})
        ? $attrs->find({type => 'year'})->value
        : '';
    $return->{'ISBN/ISSN'}
        = $attrs->find({type => 'isbn_issn'})
        ? $attrs->find({type => 'isbn_issn'})->value
        : '';
    $return->{'Melding'}
        = $attrs->find({type => 'message'})
        ? $attrs->find({type => 'message'})->value
        : '';
    $return->{'Aktivt bibliotek'}
        = $attrs->find({type => 'active_library'})
        ? $attrs->find({type => 'active_library'})->value
        : '';
    $return->{'Lånetid, garanterad'}
        = $attrs->find({type => 'due_date_guar'})
        ? $attrs->find({type => 'due_date_guar'})->value
        : '';
    $return->{'Lånetid, max'}
        = $attrs->find({type => 'due_date_max'})
        ? $attrs->find({type => 'due_date_max'})->value
        : '';

    if ( $return->{'Typ'} eq 'Kopia' ) {

        # journal_article = volume_designation + pages + author_of_article + title_of_article
        # We could probably use either journal_article *or* the other ones

        $return->{'Detaljer'}
            = $attrs->find({type => 'journal_article'})
            ? $attrs->find({type => 'journal_article'})->value
            : '';
        $return->{'Sidor'}
            = $attrs->find({type => 'pages'})
            ? $attrs->find({type => 'pages'})->value
            : '';
        $return->{'Author of article'}
            = $attrs->find({type => 'author_of_article'})
            ? $attrs->find({type => 'author_of_article'})->value
            : '';
        $return->{'Title of article'}
            = $attrs->find({type => 'title_of_article'})
            ? $attrs->find({type => 'title_of_article'})->value
            : '';
        $return->{'Volum'}
            = $attrs->find({type => 'volume_designation'})
            ? $attrs->find({type => 'volume_designation'})->value
            : '';
        # Add title_of_article to the existing Title
        $return->{'Title'}
            = $attrs->find({type => 'title_of_article'})
            ? $return->{'Title'} . ' [ ' . $attrs->find({type => 'title_of_article'})->value . ' ]'
            : $return->{'Title'};
    }

    return $return;
}

=head2 translate_status

  my $code = translate_status( $raw_status );

Takes the raw/literal status given by the Libris API and returns a
code corresponding to the status. These codes are then given names
again in $self->status_graph().

The codes listed here will be prefixed with IN_ or OUT_ to form the
complete status code.

=cut

sub translate_status {

    my ( $raw_status ) = @_;
    return undef unless defined $raw_status;    # explicit undef: also right in list context
    my %map = (
        'Kan reserveras' => 'KANRES', # Can be reserved
        'Reservation'    => 'RES',    # Requesting library has requested a reservation
        'Negativt svar'  => 'NEG',    # Negative answer
        'Levererad'      => 'LEV',    # Delivered
        'Läst'           => 'LAST',   # Read
        'Reserverad'     => 'RESAD',  # Reserved
        'Uteliggande'    => 'UTEL',   # Waiting
        'Remitterad'     => 'REM',
        'Avbeställd'     => 'AVBEST', # Cancelled
        'Makulerad'      => 'MAK',    # Maculated?
        'Ej avbeställd!' => 'EJAVB',  # Not cancelled
    );
    return $map{ $raw_status };

}


=head3 status_graph

The icons refered to here are Font Awesome icons, see L<https://fontawesome.com/v4.7.0/icons/> for a list.

=cut

sub status_graph {
    return {

        ### Outgoing ###
        OUT_LEV => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'OUT_LEV',                   # ID of this status
            name           => 'Utlån Levererad',                   # UI name of this status
            ui_method_name => 'Levererad',                   # UI name of method leading
                                                           # to this status
            method         => 'requestitem',                    # method to this status
            next_actions   => [ 'OUT_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-send-o',                   # UI Style class
        },
        OUT_KANRES => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'OUT_KANRES',                   # ID of this status
            name           => 'Utlån Kan reserveras',                   # UI name of this status
            ui_method_name => 'Kan reserveras',                   # UI name of method leading
                                                           # to this status
            method         => 'requestitem',                    # method to this status
            next_actions   => [ 'OUT_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-send-o',                   # UI Style class
        },
        OUT_NEG => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'OUT_NEG',                   # ID of this status
            name           => 'Utlån Negativt svar',                   # UI name of this status
            ui_method_name => 'Negativt svar',                   # UI name of method leading
                                                           # to this status
            method         => 'requestitem',                    # method to this status
            next_actions   => [ 'OUT_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-send-o',                   # UI Style class
        },
        OUT_LEV => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'OUT_LEV',                   # ID of this status
            name           => 'Utlån Levererad',                   # UI name of this status
            ui_method_name => 'Levererad',                   # UI name of method leading
                                                           # to this status
            method         => 'requestitem',                    # method to this status
            next_actions   => [ 'OUT_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-send-o',                   # UI Style class
        },
        OUT_RESAD => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'OUT_RESAD',                   # ID of this status
            name           => 'Utlån Reserverad',                   # UI name of this status
            ui_method_name => 'Reserverad',                   # UI name of method leading
                                                           # to this status
            method         => 'requestitem',                    # method to this status
            next_actions   => [ 'OUT_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-send-o',                   # UI Style class
        },
        OUT_UTEL => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'OUT_UTEL',                   # ID of this status
            name           => 'Utlån Uteliggande',                   # UI name of this status
            ui_method_name => 'Uteliggande',                   # UI name of method leading
                                                           # to this status
            method         => 'requestitem',                    # method to this status
            next_actions   => [ 'OUT_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-send-o',                   # UI Style class
        },
        OUT_LAST => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'OUT_LAST',                   # ID of this status
            name           => 'Utlån Läst',                   # UI name of this status
            ui_method_name => 'Läst',                   # UI name of method leading
                                                           # to this status
            method         => 'set_status_read',                    # method to this status
            next_actions   => [ 'OUT_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-send-o',                   # UI Style class
        },
        OUT_REM => {
            prev_actions => [ ],
            id             => 'OUT_REM',
            name           => 'Utlån Remitterad',
            ui_method_name => 'Remitterad',
            method         => 'requestitem',
            next_actions   => [ 'OUT_AVSL' ],
            ui_method_icon => 'fa-send-o',
        },
        OUT_MIGRATED => {
            prev_actions   => [ ],
            id             => 'OUT_MIGRATED',
            name           => 'Utlån Flyttad till Supply requests',
            ui_method_name => 0,
            method         => 0,
            next_actions   => [ ],
            ui_method_icon => '',
        },
        OUT_AVSL => {
            prev_actions => [ ],
            id             => 'OUT_AVSL',
            name           => 'Utlån Avslutad',
            ui_method_name => 'Avsluta',
            method         => 'close',
            next_actions   => [  ],
            ui_method_icon => 'fa-stop',
        },

        OUT_RES => {
            prev_actions => [ ],
            id             => 'OUT_RES',
            name           => 'Utlån Reservation',
            ui_method_name => 'Reservation',
            method         => 'requestitem',
            next_actions   => [ 'OUT_AVSL' ],
            ui_method_icon => 'fa-send-o',
        },
        OUT_MAK => {
            prev_actions => [ ],
            id             => 'OUT_MAK',
            name           => 'Utlån Makulerad',
            ui_method_name => 'Makulerad',
            method         => 'requestitem',
            next_actions   => [ 'OUT_AVSL' ],
            ui_method_icon => 'fa-send-o',
        },
        OUT_AVBEST => {
            prev_actions => [ ],
            id             => 'OUT_AVBEST',
            name           => 'Utlån Avbeställd',
            ui_method_name => 'Avbeställd',
            method         => 'requestitem',
            next_actions   => [ 'OUT_AVSL' ],
            ui_method_icon => 'fa-send-o',
        },
        OUT_EJAVB => {
            prev_actions => [ ],
            id             => 'OUT_EJAVB',
            name           => 'Utlån Ej avbeställd',
            ui_method_name => 'Ej avbeställd',
            method         => 'requestitem',
            next_actions   => [ 'OUT_AVSL' ],
            ui_method_icon => 'fa-send-o',
        },

        ### Incoming ###
        IN_REM => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'IN_REM',                   # ID of this status
            name           => 'Inlån Remitterad',                   # UI name of this status
            ui_method_name => 'Remitterad',                   # UI name of method leading
                                                           # to this status
            method         => 'create',                    # method to this status
            next_actions   => [ 'IN_ANK', 'IN_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-plus',                   # UI Style class
        },
        IN_UTEL => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'IN_UTEL',                   # ID of this status
            name           => 'Inlån Uteliggande',                   # UI name of this status
            ui_method_name => 'Uteliggande',                   # UI name of method leading
                                                           # to this status
            method         => 'requestitem',                    # method to this status
            next_actions   => [ 'IN_LAST', 'IN_ANK', 'IN_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-send-o',                   # UI Style class
        },
        IN_LEV => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'IN_LEV',                   # ID of this status
            name           => 'Inlån Levererad',                   # UI name of this status
            ui_method_name => 'Levererad',                   # UI name of method leading
                                                           # to this status
            method         => 'requestitem',                    # method to this status
            next_actions   => [ 'IN_ANK', 'IN_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-send-o',                   # UI Style class
        },
        IN_ANK => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'IN_ANK',                   # ID of this status
            name           => 'Inlån Ankommen',                   # UI name of this status
            ui_method_name => 'Ankomstregistrera',                   # UI name of method leading
                                                           # to this status
            method         => 'receive',                    # method to this status
            next_actions   => [ 'IN_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-inbox',                   # UI Style class
        },
        IN_LAST => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'IN_LAST',                   # ID of this status
            name           => 'Inlån Läst',                   # UI name of this status
            ui_method_name => 'Läst',                   # UI name of method leading
                                                           # to this status
            method         => 'set_status_read',                    # method to this status
            next_actions   => [ 'IN_ANK', 'IN_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-check-square-o',                   # UI Style class
        },
        IN_KANRES => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'IN_KANRES',                   # ID of this status
            name           => 'Inlån Kan reserveras',                   # UI name of this status
            ui_method_name => 'Kan reserveras',                   # UI name of method leading
                                                           # to this status
            method         => 'requestitem',                    # method to this status
            next_actions   => [ 'IN_ANK', 'IN_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-send-o',                   # UI Style class
        },
        "IN_MAK" => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'IN_MAK',                   # ID of this status
            name           => 'Makulerad',                   # UI name of this status
            ui_method_name => 'Makulerad',                   # UI name of method leading
                                                           # to this status
            method         => 'requestitem',                    # method to this status
            next_actions   => [ 'IN_ANK', 'IN_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-send-o',                   # UI Style class
        },
        IN_NEG => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'IN_NEG',                   # ID of this status
            name           => 'Inlån Negativt svar',                   # UI name of this status
            ui_method_name => 'Negativt svar',                   # UI name of method leading
                                                           # to this status
            method         => 'requestitem',                    # method to this status
            next_actions   => [ 'IN_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-send-o',                   # UI Style class
        },
        "IN_RES" => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'IN_RES',                   # ID of this status
            name           => 'Inlån Reservation',                   # UI name of this status
            ui_method_name => 'Reservation',                   # UI name of method leading
                                                           # to this status
            method         => 'requestitem',                    # method to this status
            next_actions   => [ 'IN_ANK', 'IN_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-send-o',                   # UI Style class
        },
        IN_RESAD => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'IN_RESAD',                   # ID of this status
            name           => 'Inlån Reserverad',                   # UI name of this status
            ui_method_name => 'Reserverad',                   # UI name of method leading
                                                           # to this status
            method         => 'requestitem',                    # method to this status
            next_actions   => [ 'IN_ANK', 'IN_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-send-o',                   # UI Style class
        },
        "IN_RESPONSE" => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'IN_RESPONSE',                   # ID of this status
            name           => 'Respondera',                   # UI name of this status
            ui_method_name => 'Respondera',                   # UI name of method leading
                                                           # to this status
            method         => 'respond',                    # method to this status
            next_actions   => [ 'IN_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-send-o',                   # UI Style class
        },
        "IN_UTL" => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'IN_UTL',                   # ID of this status
            name           => 'Inlån Utlånad',                   # UI name of this status
            ui_method_name => 'Utlånad',                   # UI name of method leading
                                                           # to this status
            method         => 'respond',                    # method to this status
            next_actions   => [ 'IN_AVSL', 'IN_UTL_RENEW' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-send-o',                   # UI Style class
        },
        "IN_UTL_RENEW" => {
            prev_actions => [ 'IN_AVSL' ],                   # Actions containing buttons
                                                             # leading to this status
            id             => 'IN_UTL',                      # ID of this status
            name           => 'Inlån Utlånad',               # UI name of this status
            ui_method_name => 'Renew',                       # UI name of method leading
                                                             # to this status
            needs_all => [
                sub {
                    my $r = shift;
                    my $item     = Koha::Items->find( { biblionumber => $r->biblio_id } );
                    my $checkout = Koha::Checkouts->search(
                        {
                            borrowernumber => $r->borrowernumber,
                            itemnumber     => $item->itemnumber
                        }
                    )->next;

                    return $checkout;
                }
                ],
            method         => 'renew',                       # method to this status
            next_actions   => [ 'IN_AVSL', 'IN_UTL_RENEW' ], # buttons to add to all
                                                             # requests with this status
            ui_method_icon => 'fa-recycle',                  # UI Style class
        },
        "IN_RET" => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'IN_RET',                   # ID of this status
            name           => 'Inlån Återlämnad',                   # UI name of this status
            ui_method_name => 'Innleverad',                   # UI name of method leading
                                                           # to this status
            method         => 'respond',                    # method to this status
            next_actions   => [ 'IN_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-send-o',                   # UI Style class
        },
        "IN_AVBEST" => {
            prev_actions   => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'IN_AVBEST',                   # ID of this status
            name           => 'Inlån Avbeställd',                   # UI name of this status
            ui_method_name => 'Avbeställd',                   # UI name of method leading
                                                           # to this status
            method         => '',                    # method to this status
            next_actions   => [ 'IN_AVSL' ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-stop',                   # UI Style class
        },
        "IN_AVSL" => {
            prev_actions => [ 'IN_RET', 'IN_ANK' ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'IN_AVSL',                   # ID of this status
            name           => 'Inlån Avslutad',                   # UI name of this status
            ui_method_name => 'Avsluta',                   # UI name of method leading
                                                           # to this status
            method         => 'close',                    # method to this status
            next_actions   => [ ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-stop',                   # UI Style class
        },
        "IN_EJAVB" => {
            prev_actions => [ ],                           # Actions containing buttons
                                                           # leading to this status
            id             => 'IN_EJAVB',                  # ID of this status
            name           => 'Inlån Ej avbeställd',       # UI name of this status
            ui_method_name => 'Ej avbeställd',             # UI name of method leading
                                                           # to this status
            method         => '',                    # method to this status
            next_actions   => [ ], # buttons to add to all
                                                           # requests with this status
            ui_method_icon => 'fa-stop',                   # UI Style class
        },
    };
}

=head2 @ANON_ATTRIBUTES

The ILL request attributes that hold personal data of the end user. C<close> blanks
them, and so does C<Close> of the supply driver for a migrated request.

=cut

our @ANON_ATTRIBUTES = qw(
    end_user_library_card
    end_user_address
    end_user_approved_by
    end_user_city
    end_user_email
    end_user_first_name
    end_user_institution
    end_user_institution_delivery
    end_user_institution_phone
    end_user_last_name
    end_user_library_card
    end_user_mobile
    end_user_phone
    end_user_user_id
    end_user_zip_code
    enduser_id
    libris_enduser_request_id
    user
    user_id
);

sub close {

    my ( $self, $params ) = @_;
    my $stage = $params->{other}->{stage};
    my $request = $params->{request};
    my $anon = C4::Context->preference( 'AnonymousPatron' );
    unless ($anon) {
        # Anonymising needs it, and without it the request would fail halfway
        return {
            error   => 1,
            status  => '',
            message => 'The AnonymousPatron system preference must be set to close a request',
            method  => 'receive',
            stage   => 'commit',
            next    => 'illview',
        };
    }
    my $ill_config = load_config();
    my $sigil      = sigil_for_request( $ill_config, $request );
    my $own_config = $sigil ? config_for_sigil( $ill_config, $sigil ) : $ill_config;
    my $sg = Koha::Plugin::Com::OpenFifth::Libris::status_graph();

    # Which item types are ILL ones, and what each becomes when closed. Any library's counts,
    # so an item is still cleaned up if the sigil is not known. The request's own settings are
    # added last, so they win
    my %closed_itemtype;
    foreach my $c ( $ill_config, ( map { config_for_sigil( $ill_config, $_ ) } sort keys %{ $ill_config->{libraries} || {} } ), $own_config ) {
        $closed_itemtype{ $c->{ill_itemtype} } = $c->{ill_closed_itemtype} if $c->{ill_itemtype};
    }

    # Remove any holds (If we are clsoing a request that was never picked up there
    # should be a hold. If we are closing a request that has been on loan to a patron
    # and then returned there should not be one.)
    my $holds = Koha::Holds->search({ biblionumber => $request->biblio_id });
    while ( my $hold = $holds->next ) {
        $hold->delete;
    }

    # Update and delete the items connected to the the biblio connected to the request
    # (There should only be one item, but we do a loop to be on the safe side)
    my $items = Koha::Items->search({ biblionumber => $request->biblio_id });
    my $all_deleted = 1;
    while ( my $item = $items->next ) {
        if ( exists $closed_itemtype{ $item->itype // '' } ) {
            # Change the itemtype to something that says e.g. "Closed ILL"
            $item->itype( $closed_itemtype{ $item->itype } );
            # Set the item to "not for loan"
            $item->notforloan( 1 );
            # Remove the barcode (we might ILL the same item with the same barcode later)
            $item->barcode( undef );
            # Save the changes
            $item->store;
            # Delete the item
            $item->delete;
        } else {
            $all_deleted = 0;
        }
    }
    # Delete the record
    if ($all_deleted) {
        my $error = C4::Biblio::DelBiblio( $request->biblio_id );
        if ($error) {
            # Do not anonymise and close a request whose record is still there
            return {
                error   => 1,
                status  => '',
                message => "Could not delete record " . $request->biblio_id . ": $error",
                method  => 'receive',
                stage   => 'commit',
                next    => 'illview',
            };
        }
    }

    # Update or delete the illrequest
    if ( $request->medium && $request->medium eq 'Kopia' && defined $ill_config->{ 'delete_article_request_on_close' } && $ill_config->{ 'delete_article_request_on_close' } == 1 ) {

        # Delete the request
        $request->delete;

        # Return to the list of ILLs
        return {
            error   => 0,
            status  => '',
            message => '',
            method  => 'receive',
            stage   => 'commit',
            next    => 'illlist',
        };

    } else {

        # The status given to requests here should result in the requests being hidden
        # from the regular view in the staff client
        my $old_status_name = $sg->{ $request->status }->{ 'name' };
        my $closed_status   = $request->status =~ /^OUT_/ ? 'OUT_AVSL' : 'IN_AVSL';
        my $new_status_name = $sg->{ $closed_status }->{ 'name' };
        $request->status( $closed_status );
        # Anonymize (replace actual borrowernumber with that of anonymous patron)
        my $anon = C4::Context->preference( 'AnonymousPatron' );
        $request->borrowernumber( $anon );
        # Save the changes
        $request->store;
        # Add a comment
        my $comment = Koha::ILL::Comment->new({
            illrequest_id  => $request->illrequest_id,
            borrowernumber => $ill_config->{ 'libris_borrowernumber' },
            comment        => "Status ändrad från $old_status_name till $new_status_name.",
        });
        $comment->store();

        foreach my $field ( @ANON_ATTRIBUTES ) {
            if ( $request->extended_attributes->find({ 'type' => $field }) ) {
                $request->extended_attributes->find({ 'type' => $field })->update({ 'value' => '' });
            }
        }

    }

    # Return to illview
    return {
        error   => 0,
        status  => '',
        message => '',
        method  => 'receive',
        stage   => 'commit',
        next    => 'illview',
    };

}

# Arrival letters belong in the Interlibrary loans module, like the reminders. Sites that
# made them under Circulation, as the old backend needed, keep working.
sub _letter_module {
    my ($code) = @_;
    return 'ill' if Koha::Notice::Templates->search( { module => 'ill', code => $code } )->count;
    return 'circulation';
}

sub receive {

    my ( $self, $params ) = @_;
    my $stage = $params->{other}->{stage};
    my $request = $params->{request};

    my $ill_config = load_config();

    my $patron = Koha::Patrons->find({ borrowernumber => $request->borrowernumber });

    if ( $stage && $stage eq 'receive' ) {

        ## Do the actual receiving of something

        # Possibly update parts of the request and the attributes
        $request->medium(         $params->{ 'other' }->{ 'type' } );
        $request->borrowernumber( $params->{ 'other' }->{ 'borrowernumber' } );
        $request->extended_attributes->find({ 'type' => 'media_type' })->update({ 'value' => $params->{ 'other' }->{ 'type' } });
        if ( $request->extended_attributes->find({ type => 'type' }) && $request->extended_attributes->find({ type => 'type' })->value ) {
            $request->extended_attributes->find({ 'type' => 'type' })->update({ 'value' => $params->{ 'other' }->{ 'type' } });
        } else {
            Koha::ILL::Request::Attribute->new({
                illrequest_id => $request->illrequest_id,
                type          => 'type',
                value         => $params->{ 'other' }->{ 'type' },
            })->store;
        }
        $request->extended_attributes->find({ 'type' => 'active_library' })->update({ 'value' => $params->{ 'other' }->{ 'active_library' } });
        $request->store;

        # The patron may have been changed on the form: fees and messages are for the new one
        $patron = Koha::Patrons->find({ borrowernumber => $request->borrowernumber });

        # Charge patron, if requested
        if ( $params->{ 'other' }->{ 'ill_charge' } && length( $params->{ 'other' }->{ 'ill_charge' } ) > 0 ) {
            my $fee = $params->{ 'other' }->{ 'ill_charge' };
            $fee =~ /([\d,.]+)/s;

            my $debit_type_code = $params->{ 'other' }->{ 'ill_charge_type' };

            my $userenv = C4::Context->userenv;
            my $manager_id = $userenv ? $userenv->{number} : undef;
            $fee = Koha::Account::Line->new({
                amount            => $fee,
                borrowernumber    => $request->borrowernumber,
                debit_type_code   => $debit_type_code,
                amountoutstanding => $fee,
                note              => $request->illrequest_id,
                description       => $params->{ 'other' }->{ 'ill_charge_description' },
                manager_id        => $manager_id,
                interface         => 'intranet',
                branchcode        => $request->branchcode,
                date              => dt_from_string
            })->store();
        }

        # Send an email, if requested
        if ( $params->{ 'other' }->{ 'send_email' } && $params->{ 'other' }->{ 'send_email' } == 1 ) {
            my $email = {
                'message_transport_type' => 'email',
                'code' => $params->{ 'other' }->{ 'letter_code' },
                'title' => $params->{ 'other' }->{ 'email_title' },
                'content' => $params->{ 'other' }->{ 'email_content' },
            };
            C4::Message->enqueue($email, $patron, 'email');
        }

        # Send an sms, if requested
        if ( $params->{ 'other' }->{ 'send_sms' } && $params->{ 'other' }->{ 'send_sms' } == 1 ) {
            my $sms = {
                'message_transport_type' => 'sms',
                'code' => $params->{ 'other' }->{ 'letter_code' },
                'title' => $params->{ 'other' }->{ 'sms_title' },
                'content' => $params->{ 'other' }->{ 'sms_content' },
            };
            C4::Message->enqueue($sms, $patron, 'sms');
        }

        # Change the status of the request
        if ( $request->extended_attributes->find({ type => 'media_type' })->value eq 'Lån' ) {

            ## This is a loan

            # Set the status to "arrived"
            $request->status( 'IN_ANK' );
            $request->store;

            # Save the two due dates
            _save_due_date(
                $request, $ill_config, 'due_date_guar',
                $params->{ 'other' }->{ 'due_date_guar' }
            );
            _save_due_date(
                $request, $ill_config, 'due_date_max',
                $params->{ 'other' }->{ 'due_date_max' }
            );

            # Set a barcode, if one was supplied
            my $barcode = $params->{other}->{ill_barcode};
            if ( $barcode ) {
                my $item = Koha::Items->find({ 'biblionumber' => $request->biblio_id });
                if ( $item->barcode ) {
                    warn "Item already has barcode: " . $item->barcode;
                } else {
                    $item->barcode( $barcode );
                    $item->store;
                }
            }

            # Store date_received
            my $date_received = Koha::ILL::Request::Attributes->find({
                illrequest_id => $request->illrequest_id,
                type          => 'date_received',
            });
            unless ( $date_received ) {
                $date_received = Koha::ILL::Request::Attribute->new({
                    illrequest_id => $request->illrequest_id,
                    type          => 'date_received',
                    value         => DateTime->today,
                })->store;
            }
            else {
                $date_received->value(DateTime->today)->store;
            }

        } else {

            ## This is an article/copy

            # The patron may never visit for a copy, so this can be their only sign of activity
            $patron->update_lastseen('article') if $ill_config->{'update_lastseen_for_articlecopies'};

            if ( $ill_config->{ 'close_article_request_on_receive' } && $ill_config->{ 'close_article_request_on_receive' } == 1 ) {
                # Mark the request as "done"
                $request->status( 'IN_AVSL' );
                $request->store;
                # Close the request (delete record and item, anonymize etc)
                $self->close($params);
            } else {
                # Mark the request as "received". It will have to be closed later.
                $request->status( 'IN_ANK' );
                $request->store;

            }

        }

        # -> create response.
        return {
            error   => 0,
            status  => '',
            message => '',
            method  => 'receive',
            stage   => 'commit',
            next    => 'illview',
        };

    } else {

        ## Show the screen for receiving something

        my $item = Koha::Items->find({ biblionumber => $request->biblio_id });
        unless ($item) {
            return {
                error   => 1,
                status  => 'no_item',
                message => 'There is no item on the record of this request, so it can not be received',
                method  => 'receive',
                stage   => 'commit',
                next    => 'illview',
            };
        }

        my $letter_code = 'ILL_ANK_LAN';
        if ( $request->extended_attributes->find({type => 'media_type'}) && $request->extended_attributes->find({type => 'media_type'})->value eq 'Kopia' ) {
            $letter_code = 'ILL_ANK_KOPIA';
        }

        # Prepare email
        my $letter_module = _letter_module($letter_code);
        my $email =  C4::Letters::GetPreparedLetter (
            module => $letter_module,
            letter_code => $letter_code,
            message_transport_type => 'email',
            branchcode => $patron->branchcode,
            lang => $patron->lang,
            tables => {
                'biblio', $item->biblionumber,
                'biblioitems', $item->biblionumber,
                'borrowers', $patron->borrowernumber,
                'branches', $patron->branchcode,
            },
        );

        # Prepare SMS, if SMS is enabled
        my $sms;
        if ( C4::Context->preference( 'SMSSendDriver' ) ) {
            $sms =  C4::Letters::GetPreparedLetter (
                module => $letter_module,
                letter_code => $letter_code,
                message_transport_type => 'sms',
                branchcode => $patron->branchcode,
                lang => $patron->lang,
                tables => {
                    'biblio', $item->biblionumber,
                    'biblioitems', $item->biblionumber,
                    'borrowers', $patron->borrowernumber,
                    'branches', $patron->branchcode,
                },
            );
        }

        # Prepare charge types
        my $ill_charge_types =
        Koha::Account::DebitTypes->search_with_library_limits(
          { archived => 0 },
          {}, $request->branchcode );

        # -> create response.
        return {
            error   => 0,
            status  => '',
            message => '',
            method  => 'receive',
            stage   => 'form',
            next    => 'illview',
            illrequest_id => $request->illrequest_id,
            borrowernumber => $request->borrowernumber,
            patron         => $patron,
            categorycode   => $patron->categorycode,
            ill_charge_types => $ill_charge_types,
            ill_charge_type        => $ill_config->{ill_charge_type},
            ill_charge_description => $ill_config->{ill_charge_description},
            title     => $request->extended_attributes->find({ type => 'title' })->value,
            author    => $request->extended_attributes->find({ type => 'author' })->value,
            lf_number => $request->orderid,
            type      => $request->extended_attributes->find({ type => 'media_type' })->value,
            active_library => => $request->extended_attributes->find({ type => 'active_library' })->value,
            letter_code => $letter_code,
            email     => $email,
            sms       => $sms,
            # value   => $request_details,
        };

    }

}

sub get_data_by_mode {

    my ( $ill_config, $mode, $query ) = @_;

    if ( $query ) {
        # Add leading questionmark
        $query = "?$query";
    } else {
        # Avoid error of uninitialized variable later
        $query = '';
    }

    return get_data( $ill_config, "illrequests/__sigil__/$mode$query" );

}

=head2 upsert_receiving_library()

Takes the sigil of a library as an argument and looks it up in the "libraries"
endpoint of the Libris API. If a library with that sigil already exists in the
Koha database, and the config variable B<update_library_data> is true, it is updated.
If it does not exist, a new library is inserted, based on the retrieved data.

The borrowernumber of the library in question is returned, either way.

=cut

sub upsert_receiving_library {

    my ( $ill_config, $receiver_sigil ) = @_;

    my $partner_code = $ill_config->{ 'partner_code' };
    my $ill_branch = $ill_config->{ 'ill_branch' };

    my $all_lib_data = get_data( $ill_config, "libraries/__sigil__/$receiver_sigil" );
    # The API returns a hash with the single key libraries, which contains an
    # array of hashes describing libraries. We should only be getting data about
    # one library back, so we pick out the first one.
    my $lib_data = $all_lib_data->{'libraries'}->[0];
    die "Libris has no data about library $receiver_sigil\n" unless $lib_data;

    # Try to find an existing library with the given sigil
    my $library = Koha::Patrons->find({ cardnumber => $receiver_sigil });

    # Map data from the API to Koha database structure
    my $address2 = $lib_data->{'address2'};
    if ( $lib_data->{'address3'} ) {
        $address2 .= ', ' . $lib_data->{'address3'};
    }
    my $new_library_data = {
        cardnumber   => $receiver_sigil,
        surname      => $lib_data->{'name'},
        categorycode => $partner_code,
        branchcode   => $ill_branch,
        userid       => $receiver_sigil,
        password     => '!',
        address      => $lib_data->{'address1'},
        address2     => $address2,
        city         => $lib_data->{'city'},
        zipcode      => $lib_data->{'zip_code'},
    };

    if ( $library ) {
        # Already saved: only change it if update_library_data says so
        if ( $ill_config->{ 'update_library_data' } && $ill_config->{ 'update_library_data' } == 1 ) {
            $library->update( $new_library_data );
        }
    } else {
        $library = Koha::Patron->new( $new_library_data )->store();
    }

    return $library;

}


sub upsert_record {

    my ( $ill_config, $action, $libris_req, $homebranch, $holdingbranch, $saved_req ) = @_;

    my $ill_itemtype   = $ill_config->{ 'ill_itemtype' };
    my $ill_callnumber = $ill_config->{ 'ill_callnumber' } ? $ill_config->{ 'ill_callnumber' } : '';
    my $ill_notforloan = defined($ill_config->{ 'ill_notforloan' }) ? $ill_config->{ 'ill_notforloan' } : 0;

    # Get the record
    my $record;
    if ( !$libris_req->{ 'bib_id' } || $libris_req->{ 'bib_id' } =~ m/^BIB/i ) { 
        # There is no Libris record identifier (empty, or bib_id = "BIB" + request_id). Create a mininal record
        $record = get_record_from_request( $libris_req );
    } else {
        # Looks like we have a Libris record ID, so get the record and save it
        #
        # But first, check if the Libris record ID is already present in the
        # database. There could be a good reason why the record is already there
        # and we have to create a new one. So if there is one record in the db
        # already, that is not considered a problem. But if there are "a lot"
        # of copies, this might indicate this script is failing somewhere between
        # importing and adding the record, and creating the ILL request in the
        # database. So we check for the number and bail out loudly if we are above
        # it.
        my $count_recordid = count_recordid( $libris_req->{ 'bib_id' }, $ill_config );
        say "Found $count_recordid occurrences of recordid=" . $libris_req->{ 'bib_id' } if $ENV{LIBRIS_DEBUG};
        my $recordid_limit = 100; # Default
        if ( defined $ill_config->{ 'recordid_limit' } ) {
            # Use the limit from the config
            $recordid_limit = $ill_config->{ 'recordid_limit' };
        }
        if ( $count_recordid >= $recordid_limit ) {
            # Bail out if we are over the limit
            die "Too many copies of recordid=" . $libris_req->{ 'bib_id' };
        }
        # Now get the actual record
        $record = get_record_from_libris( $libris_req->{ 'bib_id' } );
        # Usually, we should now have a record from Libris. But e.g. if this is an old
        # request, the record might have been deleted. So we need to check, and create
        # a minimal record if necessary.
        unless ( $record ) {
            my $existing = $action eq 'update' && $saved_req && $saved_req->biblio_id ? Koha::Biblios->find( $saved_req->biblio_id ) : undef;
            if ( $existing ) {
                # Keep what we have rather than replacing a full record with a stub
                $record = $existing->metadata->record;
                $record->delete_fields( $record->field('942') );    # added again below
            } else {
                $record = get_record_from_request( $libris_req );
            }
        }
    }

    # Make sure we have the default itemtype in 942$c
    my $field_942 = MARC::Field->new('942', '', '', c => $ill_itemtype );
    # Add more subfields to 942, if configured
    if ( defined $ill_config->{ 'subfields_for_942' } ) {
        my $subfields = $ill_config->{ 'subfields_for_942' };
        foreach my $key ( sort keys %{ $subfields } ) {
            $field_942->add_subfields( $key, $subfields->{ $key } );
        }
    }
    # Add the field to the record
    $record->insert_fields_ordered( $field_942 );

    # If this is an article request, add the article title to 245$a
    if ( defined $libris_req->{ 'media_type' } && $libris_req->{ 'media_type' } eq 'Kopia' && defined $libris_req->{ 'title_of_article' } && $libris_req->{ 'title_of_article' } ne '' ) {
        $record = _append_to_field( $record, '245', 'a', $libris_req->{ 'title_of_article' } );
    }

    # Update or save the record
    my ( $biblionumber, $biblioitemnumber, $itemnumber );
    if ( $action eq 'update' ) { 
        # Find the record connected to the saved request
        $biblionumber = $saved_req->biblio_id;
        # Update record
        ModBiblio( $record, $biblionumber, '' );
        say "Updated record with biblionumber=$biblionumber" if $ENV{LIBRIS_DEBUG};
    } else {
        # Add a new record
        ( $biblionumber, $biblioitemnumber ) = AddBiblio( $record, '' );
        say "Added new record with biblionumber=$biblionumber" if $ENV{LIBRIS_DEBUG};
        my $item_hash = {
            'biblionumber'   => $biblionumber,
            'biblioitemnumber' => $biblioitemnumber,
            'homebranch'     => $homebranch,
            'holdingbranch'  => $holdingbranch,
            'itype'          => $ill_itemtype,
            'itemcallnumber' => $ill_callnumber,
            'notforloan'     => $ill_notforloan
        };
        my $item = Koha::Item->new( $item_hash );
        if ( defined $item ) {
            $item->store;
            $itemnumber = $item->itemnumber;
            say "Added new item with itemnumber=$itemnumber and notforloan: " . $item->notforloan if $ENV{LIBRIS_DEBUG};
        } else {
            say "No item added" if $ENV{LIBRIS_DEBUG};
        }
    }

    return ( $biblionumber, $itemnumber );
}

sub get_record_from_libris {

    my ( $libris_id ) = @_; 

    my $ua = LWP::UserAgent->new;
    $ua->agent("Koha ILL");
    my $url = "https://api.libris.kb.se/sru/libris?version=1.1&operation=searchRetrieve&query=rec.recordIdentifier=" . uri_escape_utf8($libris_id);
    my $res = $ua->get($url);
    # A failure to reach Libris is not the same as Libris not having the record
    die "Libris SRU GET $url failed: " . $res->status_line . "\n" unless $res->is_success;

    my $xml = $res->decoded_content;
    return unless $xml;
    $xml =~ m/(<record .*>.*?<\/record>)<\/recordData>/;
    my $record_xml = $1;
    return unless $record_xml;
    my $record = MARC::Record->new_from_xml( $record_xml, 'UTF-8', 'MARC21' );
    return unless $record;

    $record->encoding( 'UTF-8' );

    # Remove unnecessary fields
    foreach my $tag ( qw( 841 852 887 950 955 ) ) {
       $record->delete_fields( $record->field( $tag ) );
    }

    if ( $ENV{LIBRIS_DEBUG} ) { say $record->as_formatted(); }

    return $record;

}

sub get_record_from_request {

    my ( $req ) = @_; 

    # Create a new record
    my $record = MARC::Record->new();
    $record->encoding( 'UTF-8' );

    my $f001 = MARC::Field->new( '001', $req->{ 'bib_id' } );
    $record->insert_fields_ordered( $f001 );

    if ( $req->{ 'author' } && $req->{ 'author' } ne '' ) {
        my $author = MARC::Field->new(
            '100',' ',' ',
            a => $req->{ 'author' },
        );  
        $record->insert_fields_ordered( $author );
    }

    my $title = MARC::Field->new(
        '245',' ',' ',
        a => $req->{ 'title' },
    );
    $record->insert_fields_ordered( $title );

    # FIXME Add more fields, especially for articles

    if ( $ENV{LIBRIS_DEBUG} ) { say $record->as_xml(); }

    return $record;

}

sub get_request_data {

    my ( $ill_config, $orderid ) = @_;
    return get_data( $ill_config, "illrequests/__sigil__/$orderid" );

}

sub get_data {

    my ( $ill_config, $fragment ) = @_;

    # The caller has already chosen the sigil and key (libris_sigil/libris_key), so those are
    # used as they are and not looked up again among the configured libraries
    my $client = Koha::Plugin::Com::OpenFifth::Libris::Supply::Client->new( { config => { %$ill_config, libraries => {} } } );
    return $client->get( $ill_config->{libris_sigil}, $fragment );

}

=head3 _append_to_field

  $record = _append_to_field( $record, '245', 'a', 'Some text' );

Takes a record, a field, a subfield and a string. Returns the record, with the
given string appended to the given subfield in the given field. The string is
enclosed in "[]". The field and the subfield is assumed to occur only once.

=cut

sub _append_to_field {

    my ( $record, $field, $subfield, $string ) = @_;

    my $this_field = $record->field( $field );
    my $old_text = $this_field->subfield( $subfield );
    my $new_text = "$old_text [ $string ]";

    $this_field->update( $subfield => $new_text );

    return $record;

}

=head3 userid2borrower

  my $borrower = userid2borrower( $user_id );

Takes a user ID (found in user_id in the Libris API) and returns the
corresponding borrower, if one exists. If a patron is not found, the
unknown_patron from the ILL config will be returned.

By default, "cardnumber" is used as the user ID that is looked for. This can be
changed with the optional config variable "patron_id_field". Possible values for
this variable:

=over 4

=item * cardnumber (default)

=item * userid

=item * borrowernumber

=back

=cut

sub userid2borrower {

    my ( $user_id ) = @_;
    my $ill_config = load_config();

    # Cardnumber is default field to look in
    my $id_field = 'cardnumber';

    # Make sure we have a user ID to look up
    chomp $user_id;
    unless ( $user_id ) {
        $user_id = $ill_config->{ 'unknown_patron' };
        $id_field = 'borrowernumber';
    }
    if ( $user_id eq '' ) {
        $user_id = $ill_config->{ 'unknown_patron' };
        $id_field = 'borrowernumber';
    }

    # Look up the patron, based on cardnumber as default, or another identifier
    # specified in the ILL config
    if ( $ill_config->{ 'patron_id_field' } && $ill_config->{ 'patron_id_field' } ne '' ) {
        $id_field = $ill_config->{ 'patron_id_field' };
    }
    my $patron = Koha::Patrons->find({ $id_field => $user_id });

    # Check one more identifier, if configured
    if ( !$patron && defined $ill_config->{ 'patron_id_field_alt' } ) {
        $id_field = $ill_config->{ 'patron_id_field_alt' };
        $patron = Koha::Patrons->find({ $id_field => $user_id });
    }

    # If we do not have a patron yet, and patron_id_attributes is set, use the
    # attributes to look for the patron.
    if ( !$patron && ref $ill_config->{ 'patron_id_attributes' } eq 'ARRAY' && @{ $ill_config->{ 'patron_id_attributes' } } ) {

        my @cond;
        my @needles;
        # Build the WHERE part of the query
        foreach my $attr ( @{ $ill_config->{ 'patron_id_attributes' } } ) {
            push @cond, "(code = ? AND attribute = ?)";
            push @needles, $attr, $user_id;
        }
        my $where = join( " OR ", @cond );

        # Execute the query
        my $query = "SELECT borrowernumber FROM borrower_attributes WHERE $where;";
        my $dbh = C4::Context->dbh;
        my $sth = $dbh->prepare($query);
        $sth->execute( @needles );
        my $borrowernumber = $sth->fetchrow_array;

        # Find the borrower
        if ( $borrowernumber ) {
            $patron = Koha::Patrons->find({ 'borrowernumber' => $borrowernumber });
        }

    }

    if ( $patron ) {
        return $patron;
    } else {
        return Koha::Patrons->find({ 'borrowernumber' => $ill_config->{ 'unknown_patron' } });
    }

}

=head3 recordid2biblionumber

  my $biblionumber = recordid2biblionumber( $recordid );

Takes a record ID (typically found in the 001 MARC field), checks if
it exists in the database and if it does, returns the corresponding
biblionumber.

This uses the ExtractValue function to search through all the MARC records in the
database for the 001 field from the incoming record. This can be a heavy burden
if the database holds a lot of records. See this Koha bug for a proposed
enhancement that could alleviate this situation:
L<https://bugs.koha-community.org/bugzilla3/show_bug.cgi?id=25603>

=cut

sub recordid2biblionumber {

    my ( $recordid, $config ) = @_;


    my $engine = Koha::SearchEngine::Search->new({ index => $Koha::SearchEngine::BIBLIOS_INDEX });
    my ( $error, $results, $total_hits ) = $engine->simple_search_compat( 'Control-number='.$recordid, 0, 1 );

    if ($total_hits > 0) {
        return $engine->extract_biblionumber( $results->[0] );
    }
    return;

}

=head3 count_recordid

  my $count = count_recordid( $recordid );

Takes a record ID (typically found in the 001 MARC field), and returns the
number of times it occurs in the database.

See above for notes on the use of ExtractValue.

=cut

sub count_recordid {

    my ( $recordid, $config ) = @_;

    my $engine = Koha::SearchEngine::Search->new({ index => $Koha::SearchEngine::BIBLIOS_INDEX });
    my ( $error, $results, $total_hits ) = $engine->simple_search_compat( 'Control-number='.$recordid, 0, 0 );

    return $total_hits;

}

# The error answer for an action that is not ours any more: requests to us are supply requests
sub _supply_refusal {
    my ($method) = @_;
    return {
        error   => 1,
        status  => '',
        message => 'Requests to us are handled under Supply requests',
        method  => $method,
        stage   => 'error',
        next    => 'illview',
    };
}

=head3 set_status_read

Set the status of a request to "read" ("Läst"). Refuses requests to us (C<OUT_>): those are supply requests.

=cut

sub set_status_read {

    my ( $self, $params ) = @_;

    my $request = $params->{request};
    return _supply_refusal( 'set_status_read' ) if $request->status =~ /^OUT_/;
    my $res = eval { _update_libris( $request, 'read' ) };
    my $error = $@;
    warn "Libris ILL backend: set_status_read failed: $error" if $error;

    # Check the outcome of the response
    if ( $res && $res->is_success ) {

        # -> create response.
        return {
            error   => 0,
            status  => '',
            message => 'Status updated',
            method  => 'set_status_read',
            stage   => 'commit',
            next    => 'illview',
            # value   => $request_details,
        };

    } else {

        # -> create response.
        return {
            error   => 1,
            status  => '',
            message => $error ? "$error" : $res->status_line,
            method  => 'set_status_read',
            stage   => 'error',
            next    => 'illview',
            # value   => $request_details,
        };

    }

}

=head3 respond

Set a selection of statuses.

=cut

sub respond {

    my ( $self, $params ) = @_; 
    my $stage = $params->{other}->{stage};
    my $request = $params->{request};
    # my $status = $request->status;
    # $status =~ m/(.*?_).*/g;
    # my $direction = $1;
    return _supply_refusal( 'respond' ) if $request->status =~ /^OUT_/;

    if ( $stage && $stage eq 'response' ) { 

        # &response_id=2&added_response=Test&may_reserve=0
        my $response_id    = $params->{other}->{response_id}    // '';
        my $added_response = $params->{other}->{added_response} // '';
        my $may_reserve    = $params->{other}->{may_reserve}    // '';
        # The free text must be escaped, or an & or = in it would corrupt the form data
        my $extra_content  = join '', map { "&$_->[0]=" . uri_escape_utf8( $_->[1] ) }
            ( [ response_id => $response_id ], [ added_response => $added_response ], [ may_reserve => $may_reserve ] );
        warn "Extra content for the Libris response: $extra_content\n" if $ENV{LIBRIS_DEBUG};
        my $res = eval { _update_libris( $request, 'response', $extra_content ) };
        my $error = $@;
        warn "Libris ILL backend: respond failed: $error" if $error;

        if ( $res && $res->is_success ) {

            # -> create response.
            return {
                error   => 0,
                status  => '', 
                message => '', 
                method  => 'respond',
                stage   => 'commit',
                next    => 'illview',
                # value   => $request_details,
            };

        } else {
        
            # -> create response.
            return {
                error   => 1,
                status  => '', 
                message => $error ? "$error" : $res->status_line, 
                method  => 'respond',
                stage   => 'commit',
                next    => 'illview',
                # value   => $request_details,
            }; 

        }

    } else {

        # -> create response.
        return {
            error   => 0,
            status  => '', 
            message => '', 
            method  => 'respond',
            stage   => 'form',
            next    => 'illview',
            illrequest_id => $request->illrequest_id,
            title     => $request->extended_attributes->find({ type => 'title' })->value,
            author    => $request->extended_attributes->find({ type => 'author' })->value,
            lf_number => $request->extended_attributes->find({ type => 'lf_number' })->value
            # value   => $request_details,
        };

    }   

}

sub _save_due_date {
    my ( $request, $ill_config, $due_date_var, $due_date ) = @_;

    if ( $due_date_var and $due_date && $due_date ne '' ) {
        # format due date
        if ( ref( $due_date ) ne 'DateTime' ) {
            $due_date = dt_from_string( "$due_date 23:59" );
        }

        my $prev_due_date = Koha::ILL::Request::Attributes->find({
            illrequest_id => $request->illrequest_id,
            type          => $due_date_var,
        });
        if ( $prev_due_date ) {
            $prev_due_date->value( $due_date->ymd() )->store;
        } else {
            Koha::ILL::Request::Attribute->new({
                illrequest_id => $request->illrequest_id,
                type          => $due_date_var,
                value         => $due_date->ymd(),
            })->store;
        }
        if ( defined $ill_config->{'date_due_period'} && $ill_config->{'date_due_period'} eq $due_date_var ) {
            $request->due_date( $due_date->ymd() )->store;
            return $due_date;
        }
    }

    return;
}

sub _update_libris {

    my ( $request, $action, $extra_content ) = @_;
    $extra_content //= '';

    my $orderid = $request->orderid;
    if ( $ENV{LIBRIS_DEBUG} ) { warn "*** orderid: $orderid"; }

    # Figure out the sigil that the current request is connected to
    my $sigil_attribute = $request->extended_attributes->find({ type => 'requesting_library' });
    die "Request " . $request->illrequest_id . " has no requesting_library attribute, so the Libris sigil is not known\n"
        unless $sigil_attribute;
    my $sigil = $sigil_attribute->value();

    my $ill_config = load_config();

    # Make sure relevant data for the active sigil/library are easily available
    my $libris_key = $ill_config->{ 'libraries' }->{ $sigil }->{ 'libris_key' };
    die "No Libris API key is configured for sigil $sigil\n" unless $libris_key;
    $ill_config->{ 'libris_sigil' } = $sigil;
    $ill_config->{ 'libris_key' }   = $libris_key;

    my ( $direction ) = ( $request->status // '' ) =~ m/^(IN|OUT)_/;

    # Libris wants the timestamp of the version we are changing; the client reads it and posts
    my $client = Koha::Plugin::Com::OpenFifth::Libris::Supply::Client->new( { config => $ill_config } );
    my $new_request = $client->update( $sigil, $orderid, $action, $extra_content );
    my $res = $client->last_response;

    # Update the request in the database
    my $code = defined $new_request->{'status'} ? translate_status( $new_request->{'status'} ) : undef;
    if ( $direction && $code ) {
        $request->status( $direction . '_' . $code );
    } else {
        warn "Order $orderid: Libris answered with a status Koha does not know ('" . ( $new_request->{'status'} // '' ) . "'), so the status was not changed\n";
    }
    insert_or_update_attribute( $request, 'last_modified', $new_request->{'last_modified'} ) if defined $new_request->{'last_modified'};
    $request->store;

    return $res;

}


=head3 create

=cut

sub create {

    # -> initial placement of the request for an ILL order
    my ( $self, $params ) = @_;

    my $ill_config = load_config();

if ( $ENV{LIBRIS_DEBUG} ) { warn "In create"; }
if ( $ENV{LIBRIS_DEBUG} ) { warn Dumper $params; }

    my $other = $params->{other};
    my $stage = $other->{stage};

    if ( $stage && $stage eq 'from_api' ) {

        my $request = $params->{request};
        $request->orderid(        $params->{other}->{orderid} );
        $request->borrowernumber( $params->{other}->{borrowernumber} );
        $request->biblio_id(      $other->{biblio_id} );
        $request->branchcode(     $params->{other}->{branchcode} );
        $request->status(         $params->{other}->{status} );
        $request->placed(         DateTime->now);
        $request->replied(        );
        $request->completed(      );
        $request->medium(         $params->{other}->{medium} );
        $request->accessurl(      );
        $request->cost(           );
        $request->notesopac(      );
        $request->notesstaff(     );
        $request->backend(        $params->{other}->{backend} );
        $request->store;
        # ...Populate ILL::Request::Attribute
        while ( my ( $type, $value ) = each %{$params->{other}->{attr}} ) {
            Koha::ILL::Request::Attribute->new({
                illrequest_id => $request->illrequest_id,
                type          => $type,
                value         => $value,
            })->store;
        }

        # -> create response.
        return {
            error   => 0,
            status  => '',
            message => '',
            method  => 'create',
            stage   => 'commit',
            next    => 'illview',
            # value   => $request_details,
        };

    } elsif ( $stage && $stage eq 'save' ) {

        my $request = $params->{request};
        $request->orderid(        $params->{other}->{orderid} );
        $request->borrowernumber( $params->{other}->{borrowernumber} );
        $request->biblio_id(      $other->{biblio_id} );
        # With several libraries it is not known which one this is, so the general ILL branch is used
        my @libraries = keys %{ $ill_config->{libraries} || {} };
        my $branch_config = @libraries == 1 ? config_for_sigil( $ill_config, $libraries[0] ) : $ill_config;
        $request->branchcode(     $branch_config->{ 'ill_branch' } );
        $request->status(         'IN_UTEL' );
        $request->placed(         DateTime->now);
        $request->medium(         $params->{other}->{medium} );
        $request->accessurl(      $params->{other}->{accessurl} );
        $request->cost(           $params->{other}->{cost} );
        $request->notesopac(      $params->{other}->{notesopac} );
        $request->notesstaff(     $params->{other}->{notesstaff} );
        $request->backend(        'Libris' );
        $request->store;
        # ...Populate Extended_Attributes
        # Create a mapping between what the fields in the form are called and
        # what we want to save in the database. This also specifies which fields
        # should be saved as attributes.
        # A form field can be saved as more than one attribute type, so this is a list of
        # pairs (form field, attribute type) and not a hash, which would only keep the last
        my @attrmap = (
            [ 'medium'         => 'type' ],
            [ 'illtitle'       => 'title' ],
            [ 'author'         => 'author' ],
            [ 'year'           => 'year' ],
            [ 'isbn_issn'      => 'isbn_issn' ],
            [ 'message'        => 'message' ],
            [ 'active_library' => 'active_library' ],
            [ 'medium'         => 'media_type' ],
            [ 'due_date_guar'  => 'due_date_guar' ],
            [ 'due_date_max'   => 'due_date_max' ],
            [ 'volume'         => 'volume_designation' ],
            [ 'volume'         => 'volume' ],
            [ 'pages'          => 'pages' ],
            [ 'arttitle'       => 'title_of_article' ],
            [ 'arttitle'       => 'article_title' ],
            [ 'artauthor'      => 'author_of_article' ],
            [ 'librarian'      => 'operator' ],
        );
        # Later actions on the request (read, respond) talk to Libris as the library that placed it
        my @sigils = keys %{ $ill_config->{libraries} || {} };
        if ( @sigils == 1 ) {
            Koha::ILL::Request::Attribute->new({
                illrequest_id => $request->illrequest_id,
                type          => 'requesting_library',
                value         => $sigils[0],
            })->store;
        }
        foreach my $pair (@attrmap) {
            my ( $field, $save_as_type ) = @$pair;
            my $value = $params->{other}->{ $field };
            next unless defined $value;
            Koha::ILL::Request::Attribute->new({
                illrequest_id => $request->illrequest_id,
                type          => $save_as_type,
                value         => $value,
            })->store;
        }

# warn Dumper $params->{other}->{attr};

        # -> create response.
        return {
            error   => 0,
            status  => '',
            message => '',
            method  => 'create',
            stage   => 'commit',
            next    => 'illview',
            # value   => $request_details,
        };

    } else {

        # Show the empty form

        # -> create response.
        return {
            error   => 0,
            status  => '',
            message => '',
            method  => 'create',
            stage   => 'form',
            next    => 'save',
            # value   => $request_details,
        };

    }

}

=head3 confirm

  my $response = $backend->confirm({
      request    => $requestdetails,
      other      => $other,
  });

Confirm the placement of the previously "selected" request (by using the
'create' method).

In this case we will generally use $request.
This will be supplied at all times through Illrequest.  $other may be supplied
using templates.

=cut

sub confirm {

    my ( $self, $params ) = @_;
    my $stage = $params->{other}->{stage};

    if ( $stage && $stage eq 'response' ) {

        # FIXME Do the actual update here

        # -> create response.
        return {
            error   => 0,
            status  => '',
            message => '',
            method  => 'confirm',
            stage   => 'response',
            next    => 'illview',
            # value   => $request_details,
        };

    } else {

        # -> create response.
        return {
            error   => 0,
            status  => '',
            message => '',
            method  => 'confirm',
            stage   => 'form',
            next    => 'illview',
            # value   => $request_details,
        };

    }

}

=head3 renew

  my $response = $backend->renew({
      request    => $requestdetails,
      other      => $other,
  });

Attempt to renew a request that was supplied through backend and is currently
in use by us.

We will generally use $request.  This will be supplied at all times through
Illrequest.  $other may be supplied using templates.

=cut

sub renew {
    # -> request a currently borrowed ILL be renewed in the backend
    my ( $self, $params ) = @_;
    my $stage = $params->{other}->{stage};

    # Turn extended_attributes into a plain hashref
    my $value = {};
    my $attributes = $params->{request}->extended_attributes;
    foreach my $attr (@{$attributes->as_list}) {
        $value->{$attr->type} = $attr->value;
    };
    # Submit request to backend, parse response...
    my ( $error, $status, $message ) = ( 0, '', '' );
    if ( !$value->{status} || $value->{status} eq 'On order' ) {
        $error = 1;
        $status = 'not_renewed';
        $message = 'Order not yet delivered.';
    }

    if ( $error ) {
        return {
            error   => $error,
            status  => $status,
            message => $message,
            method  => 'renew',
            stage   => 'commit',
            value   => $value,
            next    => 'illview',
        };
    }

    my $request = $params->{request};

    my $ill_config = load_config();

    my $patron = Koha::Patrons->find({ borrowernumber => $request->borrowernumber });

    # Prepare charge types
    my $ill_charge_types = Koha::Account::DebitTypes->search_with_library_limits(
          { archived => 0 }, {}, $request->branchcode
    );

    if ( $stage && $stage eq 'renew' ) {
        # Charge patron, if requested
        if ( $params->{ 'other' }->{ 'ill_charge' } && length( $params->{ 'other' }->{ 'ill_charge' } ) > 0 ) {
            my $fee = $params->{ 'other' }->{ 'ill_charge' };
            $fee =~ /([\d,.]+)/s;

            my $debit_type_code = $params->{ 'other' }->{ 'ill_charge_type' };

            my $userenv = C4::Context->userenv;
            my $manager_id = $userenv ? $userenv->{number} : undef;
            $fee = Koha::Account::Line->new({
                amount            => $fee,
                borrowernumber    => $request->borrowernumber,
                debit_type_code   => $debit_type_code,
                amountoutstanding => $fee,
                note              => $request->illrequest_id,
                description       => $params->{ 'other' }->{ 'ill_charge_description' },
                manager_id        => $manager_id,
                interface         => 'intranet',
                branchcode        => $request->branchcode,
                date              => dt_from_string
            })->store();
        }

        # Save the two due dates
        my $due_date_guar = _save_due_date(
            $request, $ill_config, 'due_date_guar',
            $params->{ 'other' }->{ 'due_date_guar' }
        );
        my $due_date_max = _save_due_date(
            $request, $ill_config, 'due_date_max',
            $params->{ 'other' }->{ 'due_date_max' }
        );
        my $due_date = $due_date_guar ? $due_date_guar : $due_date_max;

        # Save comment
        if ( $params->{ 'other' }->{ 'comment' } ) {
            my $comment = Koha::ILL::Comment->new({
                illrequest_id  => $request->illrequest_id,
                borrowernumber => C4::Context->userenv->{'number'},
                comment        => $params->{ 'other' }->{ 'comment' },
            })->store();
        }

        $request->store;

        # Find checkout
        my $item = Koha::Items->find({ biblionumber => $request->biblio_id });
        my $checkout = Koha::Checkouts->search({
            borrowernumber => $request->borrowernumber,
            itemnumber => $item->itemnumber
        })->next;

        # Add renew
        C4::Circulation::AddRenewal({
            'borrowernumber' => $request->borrowernumber,
            'itemnumber'     => $checkout->itemnumber,
            'branch'         => $checkout->branchcode,
            'datedue'        => $due_date
        });

        # ...then return our result:
        return {
            error   => $error,
            status  => $status,
            message => $message,
            method  => 'renew',
            stage   => 'commit',
            value   => $value,
            next    => 'illview',
        };

    } else {

        # -> create response.
        return {
            error   => 0,
            status  => '',
            message => '',
            method  => 'renew',
            stage   => 'form',
            next    => 'illview',
            illrequest_id => $request->illrequest_id,
            borrowernumber => $request->borrowernumber,
            patron         => $patron,
            categorycode   => $patron->categorycode,
            ill_charge_types => $ill_charge_types,
            ill_charge_type        => $ill_config->{ill_charge_type},
            ill_charge_description => $ill_config->{ill_charge_description},
            title     => $request->extended_attributes->find({ type => 'title' })->value,
            author    => $request->extended_attributes->find({ type => 'author' })->value,
            lf_number => $request->extended_attributes->find({ type => 'lf_number' })->value,
            type      => $request->extended_attributes->find({ type => 'media_type' })->value,
            active_library => => $request->extended_attributes->find({ type => 'active_library' })->value,
        };
    }
}

=head3 cancel

  my $response = $backend->cancel({
      request    => $requestdetails,
      other      => $other,
  });

We will attempt to cancel a request that was confirmed.

We will generally use $request.  This will be supplied at all times through
Illrequest.  $other may be supplied using templates.

=cut

sub cancel {
    # -> request an already 'confirm'ed ILL order be cancelled
    my ( $self, $params ) = @_;
    # Turn extended_attributes into a plain hashref
    my $value = {};
    my $attributes = $params->{request}->extended_attributes;
    foreach my $attr (@{$attributes->as_list}) {
        $value->{$attr->type} = $attr->value;
    };
    # Submit request to backend, parse response...
    my ( $error, $status, $message ) = (0, '', '');
    if ( !$value->{status} ) {
        ( $error, $status, $message ) = (
            1, 'unknown_request', 'Cannot cancel an unknown request.'
        );
    } else {
        $attributes->find({ type => "status" })->value('Reverted')->store;
        $params->{request}->status("REQREV");
        $params->{request}->cost(undef);
        $params->{request}->orderid(undef);
        $params->{request}->store;
    }
    return {
        error   => $error,
        status  => $status,
        message => $message,
        method  => 'cancel',
        stage   => 'commit',
        value   => $value,
        next    => 'illview',
    };
}

=head3 status

  my $response = $backend->create({
      request    => $requestdetails,
      other      => $other,
  });

We will try to retrieve the status of a specific request.

We will generally use $request.  This will be supplied at all times through
Illrequest.  $other may be supplied using templates.

=cut

sub status {
    # -> request the current status of a confirmed ILL order
    my ( $self, $params ) = @_;
    my $value = {};
    my $stage = $params->{other}->{stage};
    my ( $error, $status, $message ) = (0, '', '');
    if ( !$stage || $stage eq 'init' ) {
        # Generate status result
        # Turn extended_attributes into a plain hashref
        my $attributes = $params->{request}->extended_attributes;
        foreach my $attr (@{$attributes->as_list}) {
            $value->{$attr->type} = $attr->value;
        }
        ;
        # Submit request to backend, parse response...
        if ( !$value->{status} ) {
            ( $error, $status, $message ) = (
                1, 'unknown_request', 'Cannot query status of an unknown request.'
            );
        }
        return {
            error   => $error,
            status  => $status,
            message => $message,
            method  => 'status',
            stage   => 'status',
            value   => $value,
        };

    } elsif ( $stage eq 'status') {
        # No more to do for method.  Return to illlist.
        return {
            error   => $error,
            status  => $status,
            message => $message,
            method  => 'status',
            stage   => 'commit',
            next    => 'illlist',
            value   => {},
        };

    } else {
        # Invalid stage, return error.
        return {
            error   => 1,
            status  => 'unknown_stage',
            message => '',
            method  => 'create',
            stage   => $params->{stage},
            value   => {},
        };
    }
}

=head1 AUTHOR

Magnus Enger <magnus@libriotech.no>

Based on the "Dummy" backend created by:
Alex Sassmannshausen <alex.sassmannshausen@ptfs-europe.com>

=cut

1;

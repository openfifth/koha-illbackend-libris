# Development

Setup, tests, version management and releases for this plugin.

## Prerequisites

- Node.js and npm (version management and releases only)
- A Koha Testing Docker (KTD) instance to run the Perl tests: `kd up <name> --plugin $(pwd)`
  (or `ktd --name <name> --plugins up`)

## Tests

The tests in `t/` need Koha's libraries, so run them inside KTD. Install the
plugin and run `prove` from the plugin directory:

```bash
cd /kohadevbox/plugins/koha-illbackend-libris
export PERL5LIB=$PERL5LIB:.
prove -r t/
```

- `t/*.t` are unit tests that need no database.
- `t/db_dependent/*.t` use the Koha database, in a transaction that is rolled back. They start from a clean plugin state (`reset_plugin_state` in `t/lib/LibrisTestHelper.pm`), so they work against a database that already has a saved configuration. The Libris API is never called: tests mock `LWP::UserAgent` or the functions in the plugin that fetch data.
- Not covered: the configure page template itself, and the search-engine lookups (`recordid2biblionumber`, `count_recordid`).
- Code coverage (needs `Devel::Cover`): `cover -delete; HARNESS_PERL_SWITCHES=-MDevel::Cover=-select,^Koha/Plugin prove -r t/; cover -report text`

When you change the methods a plugin has (for example by adding `cronjob_nightly`),
run `misc/devel/install_plugins.pl` once, since Koha caches them.

### Testing against a fake Libris

Set `libris_api_url` on the configuration page to a local HTTP server that
answers the Libris ILL API (`/illrequests/<sigil>/outgoing`, `/illrequests/<sigil>/<id>`,
`/libraries/<sigil>/<code>`), and run `process_ill_backend_wide_processors.pl`
(see `Koha/Plugin/Com/OpenFifth/Libris/docs/cron.pod`). `dev/fake_libris.pl` is such a server, serving
`t/fixtures/libris/` (`perl dev/fake_libris.pl daemon -l http://127.0.0.1:3999`). To try the supply driver by hand on a disposable instance, `perl dev/seed_demo.pl` configures the plugin for that server (and sets the anonymous patron) and the poll fills the Supply requests page. That commits data the tests do not expect: run `perl dev/clean_demo.pl` before `prove`. Use the container IP rather than the `*.kohadev.home` name
in a browser, set `SessionRestrictionByIP` to 0 and `ILLModule` to 1.

## Documentation

The documentation is POD in `Koha/Plugin/Com/OpenFifth/Libris/docs/`, so it is installed with the `.kpz`
and always matches the version. The plugin shows it in the staff client (the plugin list, Actions, Run tool):
`render_doc` turns a page into HTML with `Pod::Simple::XHTML` and turns the references between pages
(`F<docs/cron.pod>`) into links. To add a page, add the file and an entry to `@DOC_PAGES` in `Libris.pm`.
POD rather than Markdown, because `Pod::Simple` is part of Perl and Koha has no Markdown renderer to rely
on. `README.md`, `CHANGELOG.md` and this file are Markdown. Check POD with `podchecker`.

## Continuous integration

`.github/workflows/main.yml` runs on pushes and pull requests to `main` (and
`plugin-backend`, while the plugin is on that branch), on version tags, and twice a month:

1. **Lint** - `perl -c` on every module and script, and `podchecker` on the POD.
2. **Unit tests** - starts KTD with plugins on Koha main, installs the plugin, runs
   `prove -r t/` with JUnit output, and publishes the results.
3. **Coverage** - runs the tests again under `Devel::Cover`, adds a summary to
   the run, uploads the HTML report as an artifact, and fails if the total is below
   `COVERAGE_MIN` (75% in `main.yml`; it was 84% when this was added). Raise the
   floor when coverage goes up.
4. **Release** (version tags only) - builds the `.kpz` and creates a GitHub release
   with it and `CHANGELOG.md`.

## Releases

Releases are cut from `main`. Put user-visible changes under `[Unreleased]` in
`CHANGELOG.md` as you work, then:

```bash
npm run release:patch   # 1.0.0 -> 1.0.1
npm run release:minor   # 1.0.0 -> 1.1.0
npm run release:major   # 1.0.0 -> 2.0.0
```

Before touching any files, the script checks that you are on `main`, the working
tree is clean, and local `main` is not behind `origin/main`. It then bumps the
version in `package.json` and in `$VERSION` in the plugin, promotes `[Unreleased]`
in `CHANGELOG.md` to a dated section, commits, tags `vX.Y.Z` and pushes with the
tag. The workflow builds the `.kpz` from the tag.

A fork can release from its own branch and remote, for example while a pull request
is waiting upstream:

```bash
RELEASE_BRANCH=plugin-backend RELEASE_REMOTE=openfifth npm run release:patch
```

Keep to plain `X.Y.Z` versions. Koha does not read suffixes as semver does: it
takes `1.0.0-1` to be newer than `1.0.0`, and `1.0.0-of1` to be the same.

`npm run version:patch|minor|major` only bumps the version, without committing.

The old `Base.pm` backend (Koha 22.11 to 24.11) lives on the `master` branch and
is not released from here.

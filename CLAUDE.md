# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A Koha ILL (interlibrary loan) backend for Libris ILL, used by Swedish libraries. On the `plugin-backend` branch it is a **Koha ILL backend plugin** (`Koha::Plugin::Com::OpenFifth::Libris`, Koha 25.11+ only), following the pattern of the other Open Fifth backend plugins (`koha-ill-backend-plugin` is the baseline, `koha-ill-reprintsdesk` the fullest example). The legacy `Base.pm` backend (Koha 22.11 to 24.11) lives on `master`. Official API docs: <https://iller.libris.kb.se/librisfjarrlan/api/doc>.

The plugin `name` metadata must stay `Libris`: Koha looks the backend plugin up by the name stored in `illrequests.backend`.

Related repos in `plugins/`: `koha-plugin-bm_librisill` (an independent ILL re-implementation outside Koha's ILL module that copied several helpers from here) and `koha-plugin-libris-catalogue-import` (catalogue import only).

## Commands

No build or linter. Everything needs Koha's libraries (including `YAML::XS`), so run inside a KTD container.

- Tests run from the repo root inside KTD with `PERL5LIB` including the plugin dir: `prove -r t/`, or one file: `prove t/db_dependent/actions.t`. `t/*.t` need no database; `t/db_dependent/*.t` use a rolled-back transaction and `t/lib/LibrisTestHelper.pm` (never touch real Libris: mock `LWP::UserAgent` or the plugin's fetch functions). Coverage with `Devel::Cover` is checked in CI (`COVERAGE_MIN` in `.github/workflows/main.yml`). See `DEVELOPMENT.md`; releases use `npm run release:patch|minor|major` from `main`.
- Syntax check: `perl -c Koha/Plugin/Com/OpenFifth/Libris.pm` with `PERL5LIB=/kohadevbox/koha:<repo>`.
- End-to-end in KTD: `kd up <name> --plugin <repo>`, symlink `<repo>/Koha` into the instance's `pluginsdir`, run `misc/devel/install_plugins.pl`, restart plack after code changes, and point `libris_api_url` at a fake Libris server (Mojolicious::Lite). Use the container IP rather than the `*.kohadev.home` name for browser tests (cookies), and set `SessionRestrictionByIP` to 0 and `ILLModule` to 1.
- `perl Koha/Plugin/Com/OpenFifth/Libris/tools/check_config.pl` validates the saved configuration; `perl Koha/Plugin/Com/OpenFifth/Libris/tools/check_request.pl <SIGIL-orderid>` inspects one Libris request; `perl dev/status_graph.pl` dumps the status graph.
- Background work is done by processors in `Koha/Plugin/Com/OpenFifth/Libris/Processor/` (`Import`, `Refresh`, `CircStatus`, `Reminders`; each `run( undef, \%options )`). Run them with `cron/process_ill_backend_wide_processors.pl --backend Libris --processor Import -o mode=outgoing [-v] [--dry-run]`, or all but `Reminders` via the plugin's `cronjob_nightly` (`plugins_nightly.pl -m name=Libris`; run `install_plugins.pl` after adding a hook so Koha learns it). `cron/get_data_from_libris.pl`, `circstatus2illstatus.pl` and `reminder_notice.pl` are thin wrappers kept for the old options. See `docs/cron.pod`.
- Package a .kpz: `zip -r koha-illbackend-libris-<version>.kpz Koha/` (only `Koha/` goes in: the docs, cron scripts and tools are inside it, tests are not). The documentation is in `Koha/Plugin/Com/OpenFifth/Libris/docs/`; references like `docs/config.pod` are relative to that plugin directory.

## Architecture

**`Koha/Plugin/Com/OpenFifth/Libris.pm` (~2200 lines) is the whole backend.** Koha's `Koha::ILL::Request` finds it through the plugin `ill_backend` method, calls `new_ill_backend`, then the standard backend interface: `new`, `name`, `capabilities`, `backend_metadata`, `status_graph`, `create`, `confirm`, `renew`, `cancel`, `status`, `update_status`/`close`, plus Libris-specific actions `receive`, `respond`, `set_status_read`. Each action returns the hashref contract documented at the top of `Libris.pm` (`error`, `status`, `message`, `method`, `stage`, `next`, `value`) and is rendered by the matching template in `Koha/Plugin/Com/OpenFifth/Libris/intra-includes/<method>.inc` (staff) or `opac-includes/create.inc` (OPAC), located via the plugin's `bundle_path`.

Key points that span files:

- **Config** is edited as form fields on the plugin's configure page (`config_fields()` drives both the form and parsing in `_config_from_cgi`) and stored as JSON in plugin data (`config`). `load_config()` is a plain function (cron scripts and tools call it) that returns it, falling back to the legacy koha-conf `interlibrary_loans/libris_config` YAML file. `YAML::XS` (a Koha core dependency; `YAML::Syck` is not in KTD) is only used lazily for importing that file and the bm_librisill API keys. It has a per-sigil `libraries` hash (each with `libris_key`) plus global settings; all options are in `docs/config.pod`, add new ones to `config_fields()` (or `@ADVANCED_KEYS`), `docs/config.pod` and "NEW CONFIG VARIABLES" in `README.pod`. `libris_api_url` overrides the API base (used for testing against a fake Libris). `get_data` substitutes `__sigil__` in API URL fragments using `libris_sigil` and `libris_key`, which callers must inject into the config hash for the chosen sigil (`fetch_request` does this; it returns undef when Libris does not have the request and dies when Libris cannot be reached or answers with an error).
- **Coexisting backends:** Koha tries a backend plugin before the old `backend_directory` and lists backend names once, so the plugin wins over a leftover `Illbackends/Libris/Base.pm`. `environment_warnings()` reports leftovers (old backend, koha-conf setting, bm_librisill) on the configure page and in the log. `migrate_from_bm()` / `Koha/Plugin/Com/OpenFifth/Libris/tools/migrate_from_bm_librisill.pl` adopt items created by `bm_librisill`; see `docs/migration.pod`.
- **Status model:** Libris statuses are prefixed `IN_*` (requests to us) and `OUT_*` (requests from us) and are defined in `status_graph()` and mapped in `translate_status()`. The workflow is described in `docs/flow.pod`; the `Hidden` statuses in `docs/config.pod` (`ILLHiddenRequestStatuses`) refer to the same codes.
- **Data flow with Libris:** `Processor::Import` and `Processor::Refresh` poll the Libris API and hand the result to `Processor::Base::process_requests`, which creates/updates Koha ILL requests via functions in `Libris.pm` (`upsert_record`, `upsert_receiving_library`, `get_data_by_mode`); `Processor::CircStatus` syncs Koha circulation state into ILL statuses; `Processor::Reminders` queues reminder notices for ILL checkouts. Output is only printed with `verbose`; `LIBRIS_DEBUG` in the environment turns on the module's own chatter. A refresh keeps the direction (IN/OUT) a request already has. Outgoing changes are pushed back through `_update_libris`. Requests can also be created manually via the "empty form" in `create()`.
- **Biblios/items/patrons:** receiving creates a temporary biblio and item (itemtype `ill_itemtype`, switched to `ill_closed_itemtype` when done), looks up the patron through `userid2borrower` (honours `patron_id_field`, `patron_id_field_alt`, `patron_id_attributes`), and falls back to `unknown_patron`/`unknown_biblio`. Closing may delete the record/item and anonymise the request depending on `close_article_request_on_receive` / `delete_article_request_on_close`.

## Conventions

- Perl with `Modern::Perl`, POD-documented (documentation lives in `.pod` files and inline POD, not Markdown); Swedish UI strings and status names are intentional.
- New helpers that are testable without a DB (like `_append_to_field`, `get_record_from_request`) get a unit test in `t/` loaded via `use_ok('Koha::Plugin::Com::OpenFifth::Libris')`.
- Workspace-level Koha workflow (`kd` wrapper, KTD instances, Bugzilla patches) is described in the parent `AGENTS.md`; this repo itself uses GitHub PRs (origin: `Libriotech/koha-illbackend-libris`).

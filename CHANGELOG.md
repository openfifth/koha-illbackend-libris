# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Add user-visible changes under the `[Unreleased]` heading below as you work.
On the next `npm run release:*`, `increment_version.js` promotes `[Unreleased]`
to a dated `[X.Y.Z]` section and inserts a fresh empty `[Unreleased]` above it
along with the comparison links — do not edit the heading or the links by hand.

## [Unreleased]

### Breaking changes

- Requests other libraries make to us (Libris utlån, `OUT_`) are now handled by a Koha ILL supply driver and need Koha 27.05 or later. They are no longer ILL requests: they are listed under Supply requests, no record, item or hold is created for them, and Import no longer creates ILL requests for them. Local reports and filters on `illrequests.status LIKE 'OUT_%'` stop seeing new requests to us.
- A new cron line is needed to fetch them: `misc/cronjobs/ill_supply_poll.pl --driver Libris --confirm` (a dry run without `--confirm`: the script rolls back everything, so nothing is stored in Koha, the plugin's own table, partners and patrons included, and nothing is sent to Libris. The script takes no lock, so do not let runs overlap. It exits non-zero when no request list at all could be fetched from Libris). `plugins_nightly.pl` no longer fetches requests to us; `cron_modes` now names the modes of the supply poll, and `outgoing` the nightly import of our own requests.
- Open `OUT_` requests are moved to supply requests when the plugin is upgraded (the old ILL request is kept with the status `OUT_MIGRATED`; closed history is not moved, and the poll does not bring it back), or with `tools/migrate_supply.pl`. A new install does not migrate. A request the migration skips stays an open ILL request with its end-user data until it is migrated with the tool or closed, and uninstalling the plugin drops its table: close the moved requests first. Add `OUT_MIGRATED` to `ILLHiddenRequestStatuses` if you hide closed requests. See `docs/migration.pod`.
- Reading and answering a request to us from the ILL request page is gone, replaced by the supply actions Läst, Svara and Avsluta. Avsluta is offered from every status, as before; it is local and irreversible, and removes the end user's personal data (`docs/supply.pod`). There is no answer to a cancellation yet, and nothing is circulated: Levererad is an answer, not a checkout.

### Added

- The Libris supply driver (`Supply::Driver`), its documentation page `docs/supply.pod`, and `tools/migrate_supply.pl` (dry run by default, `--confirm`, `-v`).

## [1.0.1] - 2026-12-23

### Added

- `update_lastseen_for_articlecopies` setting: receiving an article copy records the patron as active (as on the `update-lastseen` branch).
- Each library (sigil) can have its own ILL branch, ILL item type, closed ILL item type and call number, on the configuration page or under `libraries` in the legacy configuration file. Requests record their sigil as the `libris_sigil` attribute.

### Changed

- The backend is now a Koha ILL backend plugin (`Koha::Plugin::Com::OpenFifth::Libris`) for Koha 25.11 and newer, installed as a .kpz. The old `Base.pm` backend remains on the `master` branch for older Koha. The backend is still named `Libris`, so existing requests keep working, and the plugin takes precedence over a leftover old backend.
- Configuration is a form on the plugin's configuration page (libraries table, one field per setting, JSON box for `subfields_for_942` and `reminders`), stored in the plugin. The old koha-conf `libris_config` YAML file can be imported, and is read until a configuration is saved.
- Background work is done by processors (`Import`, `Refresh`, `CircStatus`, `Reminders`), run by `process_ill_backend_wide_processors.pl` or by the plugin's cron hook (`plugins_nightly.pl -m name=Libris`). The old cron scripts remain as thin wrappers.
- `YAML::Syck` is replaced by `YAML::XS`, and only used to import the legacy configuration.

### Added

- Setting to disable the plugin cron hook, for sites that run the processors from their own crontab lines, and `cron_modes` to choose which Libris modes the hook fetches.
- `libris_api_url` setting to use another Libris ILL API endpoint.
- A documentation viewer in the staff client: in the plugin list, Actions > Run tool (also linked from the configuration page) shows the documentation as formatted pages, with the references between the pages as links. Only the listed pages can be shown.
- Warnings on the configuration page and in the log about a leftover old backend, the koha-conf setting and the `bm_librisill` plugin.
- Migration from the `bm_librisill` plugin: import of its settings, and `migrate_from_bm_librisill.pl` to adopt its items as Libris ILL requests (see `docs/migration.pod`). Adopted items get the status that matches where they are (arrived, on loan, returned), and the order number is read from both of its note formats.
- `--dry-run` for all processors.
- `close_on_return` setting: set to 0 to keep a returned loan at "Återlämnad", with its item in the catalogue, until staff press "Avsluta" (the `bm_librisill` workflow). Requests left at "Återlämnad" are closed when it is switched back on.
- Unit tests and CI that runs them in KTD on Koha main, stable, oldstable and 25.11 (the oldest supported version, an LTS), with a code coverage report and minimum on the 25.11 run.
- A load test from the plugin template (module loads, version matches `package.json`), and `license`/`license_url` in the plugin metadata (GPL-3.0-or-later, also stated in the description since Koha's plugin screen does not show the licence).
- The README is now Markdown (`README.md`), as in the plugin template and the other plugins. The documentation stays POD, since it is rendered in the staff client with `Pod::Simple`, which is part of Perl, and Koha has no Markdown renderer.
- The documentation (`docs/*.pod`) now lives in the plugin directory (`Koha/Plugin/Com/OpenFifth/Libris/docs/`), so it is installed with the `.kpz` and always matches the installed version. The configure page points to it.
- The documentation was rewritten for the plugin and Koha 25.11: settings grouped as on the configuration page, a full status list, an accurate workflow page for both borrowing and lending, corrected notice and reminder instructions, more reports. The obsolete "Quick fixes" page (Koha bug 23391, fixed in 20.11) was removed.
- Requests to us can now be closed ("Avsluta", status `OUT_AVSL`), and a request to us with the Libris status "Remitterad" is imported as `OUT_REM` instead of being skipped with a warning.
- The Libris API keys are stored encrypted (Koha's `encryption_key`), are never sent back to the browser (password fields; an empty key keeps the saved one), and keys saved in plain text by an earlier build are encrypted when the configuration page is opened. The libraries table has "Add library" and "Remove" instead of a fixed number of rows. The plugin description now says it is the ILL backend for Libris ILL; the plugin name stays `Libris`, because it is the backend name stored in every request.
- The configuration page shows the default for a setting that is not saved. The import buttons only change the settings the source has (the old YAML file, or bm_librisill), keep everything else, and highlight what they changed.
- A checkout or check-in of an ILL item now updates the request at once (received to on loan, on loan to returned, and closed if `close_on_return` allows), through the `after_circ_action` hook, using the same code as the CircStatus processor, which stays as a safety net. Run `install_plugins.pl` after upgrading so Koha learns about the hook. The request is matched on its record, not the patron of the checkout, which is already anonymised when the privacy setting says so. A received request whose item was lent and returned unseen (an old checkout of the item exists) goes through on loan and returned in one step, in the hook and in CircStatus. Nothing is sent to Libris, whose API has no return action.
- New settings `ill_charge_type` and `ill_charge_description`: the default fee type (preselected) and description when receiving or renewing. Staff can still change them.
- Arrival letters (`ILL_ANK_LAN`, `ILL_ANK_KOPIA`) are now looked up in the Interlibrary loans notice module, like the reminders, with the Circulation module as a fallback so existing letters keep working. The `reminders` setting is validated when saved (keys `Lån` and `Kopia`, `days_after`, `letter_code`), and the configuration page warns about reminder letters that do not exist. Requests to us also get the statuses `OUT_RES`, `OUT_MAK`, `OUT_AVBEST` and `OUT_EJAVB` from Libris.

### Fixed

- The configuration page used a page layout from older Koha versions, so its content did not sit inside the staff client's layout. It now uses the current one (`main-container`), like the new documentation page, and a test checks both.
- Returning a loan now closes and cleans up its request (the cron script called `close` as a function, which failed).
- Refreshing requests uses the sigil stored on each request and keeps the direction (IN/OUT) it already has.
- The Libris API key is no longer written to the error log.
- The reminder template lookup called a missing `search` method.
- A partner library that was already saved made the import crash ("userid not valid") unless `update_library_data` was 1; it is now left alone as documented.
- The attribute codes in `patron_id_attributes` were put into SQL as text; they are now bound as parameters.
- The free text of a response sent to Libris was not URL-encoded, so an `&` or `=` in it broke the request.
- Receiving a loan queued the email, and charged the fee, for the patron before a change made on the receive form instead of the chosen one.
- A request with an empty `bib_id` caused a lookup of an empty record at Libris; a minimal record is made instead.
- Updating a request at Libris crashed if the request had no `last_modified` attribute.
- The ILL action templates (receive, renew, respond, list, status and the OPAC create form) did not HTML-escape values from Libris or the request form, which allowed script injection into the staff client and OPAC. All output is now escaped.
- A failed or empty answer from Libris called `exit` in library code, which killed the web worker when staff pressed "Läst" or sent a response. These actions now show the error, and a Libris reply that says it did not accept the change (`update_success` false) is an error too.
- An unreachable Libris is no longer reported as "not found" by the migration, and one failing sigil, request or reminder no longer stops the rest of a run. Failures are reported at the end and the cron wrapper exits non-zero.
- One request that fails to save no longer leaves a record and item behind without its request, and a request with a status Koha does not know is skipped with a warning instead of being stored with a broken status.
- A Libris SRU outage during a refresh no longer replaces a full record with a minimal one, and the lookup uses https.
- Manually created requests lacked the `type`, `volume_designation` and `title_of_article` attributes (a hash with duplicate keys), and had no sigil, so "Läst" failed on them.
- Closing a request failed halfway without `AnonymousPatron`, and ignored a failure to delete the record.
- CircStatus, Reminders and Refresh also touched requests of other ILL backends with the same status.
- `check_request.pl` sent no API key with the plugin configuration, and `check_config.pl` printed the API keys.
- A lock that could not be created was reported as "already running".

[Unreleased]: https://github.com/openfifth/koha-illbackend-libris/compare/v1.0.1...HEAD
[1.0.1]: https://github.com/openfifth/koha-illbackend-libris/releases/tag/v1.0.1

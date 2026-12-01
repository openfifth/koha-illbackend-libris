# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Add user-visible changes under the `[Unreleased]` heading below as you work.
On the next `npm run release:*`, `increment_version.js` promotes `[Unreleased]`
to a dated `[X.Y.Z]` section and inserts a fresh empty `[Unreleased]` above it
along with the comparison links — do not edit the heading or the links by hand.

## [Unreleased]

### Changed

- The backend is now a Koha ILL backend plugin (`Koha::Plugin::Com::OpenFifth::Libris`) for Koha 25.11 and newer, installed as a .kpz. The old `Base.pm` backend remains on the `master` branch for older Koha. The backend is still named `Libris`, so existing requests keep working, and the plugin takes precedence over a leftover old backend.
- Configuration is a form on the plugin's configuration page (libraries table, one field per setting, JSON box for `subfields_for_942` and `reminders`), stored in the plugin. The old koha-conf `libris_config` YAML file can be imported, and is read until a configuration is saved.
- Background work is done by processors (`Import`, `Refresh`, `CircStatus`, `Reminders`), run by `process_ill_backend_wide_processors.pl` or by the plugin's cron hook (`plugins_nightly.pl -m name=Libris`). The old cron scripts remain as thin wrappers.
- `YAML::Syck` is replaced by `YAML::XS`, and only used to import the legacy configuration.

### Added

- Setting to disable the plugin cron hook, for sites that run the processors from their own crontab lines, and `cron_modes` to choose which Libris modes the hook fetches.
- `libris_api_url` setting to use another Libris ILL API endpoint.
- Warnings on the configuration page and in the log about a leftover old backend, the koha-conf setting and the `bm_librisill` plugin.
- Migration from the `bm_librisill` plugin: import of its settings, and `migrate_from_bm_librisill.pl` to adopt its items as Libris ILL requests (see `docs/migration.pod`). Adopted items get the status that matches where they are (arrived, on loan, returned), and the order number is read from both of its note formats.
- `--dry-run` for all processors.
- `close_on_return` setting: set to 0 to keep a returned loan at "Återlämnad", with its item in the catalogue, until staff press "Avsluta" (the `bm_librisill` workflow). Requests left at "Återlämnad" are closed when it is switched back on.
- Unit tests and CI that runs them in KTD, with a code coverage report.

### Fixed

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

[Unreleased]: https://github.com/openfifth/koha-illbackend-libris/compare/v1.0.0...HEAD

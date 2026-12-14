# koha-illbackend-libris

A Koha ILL backend for [Libris ILL](https://iller.libris.kb.se/librisfjarrlan/api/doc), the interlibrary loan system used by Swedish libraries, installed as a Koha plugin.

**Requires Koha 27.05 or newer.** The 1.x line, which supports Koha 25.11 to 26.11, is on the `1.x` branch (see the 1.x branch). The older backend (Koha 22.11 to 24.11), which is copied into the Koha tree and configured through a YAML file, is on the `master` branch.

The plugin has two parts. The ILL backend handles the requests your library places in Libris (borrowing). The supply driver handles the requests other libraries make to you (lending): they are supply requests in Koha's ILL supply framework (Koha 27.05 or later), fetched by `misc/cronjobs/ill_supply_poll.pl --driver Libris --confirm` and answered under Supply requests. See `supply.pod`, and `migration.pod` for moving from 1.x.

## Install

1. Enable plugins (`enable_plugins` in `koha-conf.xml`) and the ILL module (`ILLModule` system preference).
2. Download the `.kpz` from the [releases page](../../releases) and upload it under Administration > Manage plugins.
3. Run `misc/devel/install_plugins.pl` once (or restart the plugin from the plugin list): Koha caches which methods a plugin has, and the cron hook is not found otherwise.
4. Open Actions > Configure and enter your Libris sigil(s) and API key(s), and the other settings.
5. Set up the cron jobs, see the documentation below.

## Documentation

The documentation is installed with the plugin and can be read in the staff client: in the plugin list, Actions > **Run tool** (also linked from the configuration page). It is also in [`Koha/Plugin/Com/OpenFifth/Libris/docs/`](Koha/Plugin/Com/OpenFifth/Libris/docs) as POD files:

| Page | About |
|---|---|
| [`config.pod`](Koha/Plugin/Com/OpenFifth/Libris/docs/config.pod) | Every setting |
| [`cron.pod`](Koha/Plugin/Com/OpenFifth/Libris/docs/cron.pod) | Running the import, refresh, circulation sync and reminders |
| [`migration.pod`](Koha/Plugin/Com/OpenFifth/Libris/docs/migration.pod) | Moving from the old backend, or from the `bm_librisill` plugin |
| [`flow.pod`](Koha/Plugin/Com/OpenFifth/Libris/docs/flow.pod) | The Libris workflow and how it maps to statuses |
| [`supply.pod`](Koha/Plugin/Com/OpenFifth/Libris/docs/supply.pod) | Requests to us as supply requests: statuses, actions, closing |
| [`reports.pod`](Koha/Plugin/Com/OpenFifth/Libris/docs/reports.pod) | Reports to save in the Reports module |

The official documentation of the Libris ILL API: <https://iller.libris.kb.se/librisfjarrlan/api/doc>

## Upgrading from the old backend

Existing requests keep working: the backend is still called `Libris`, and Koha prefers a backend plugin over a leftover old backend. Until a configuration is saved in the plugin it reads the old YAML file, and the configuration page can import it. The cron scripts have moved into the plugin, so any crontab or wrapper script that points at the old `cron/` directory must be updated. See the migration documentation.

## Related plugins

- [`koha-plugin-bm_librisill`](https://github.com/JSahlberg/koha-plugin-bm_librisill): an independent implementation of Libris ILL that does not use Koha's ILL module. The migration documentation describes moving from it. Do not run both.
- [`koha-plugin-libris-catalogue-import`](https://github.com/openfifth/koha-plugin-libris-catalogue-import): nightly import of catalogue records from Libris.

## Development

See [`DEVELOPMENT.md`](DEVELOPMENT.md) for the tests, CI and releases, and [`CHANGELOG.md`](CHANGELOG.md) for what has changed.

## History of the old backend

Major changes:

- 2019-11-21: Support for the empty form.
- 2019-11-26: Support for multiple sigils. This changed how the settings are stored, from `koha-conf.xml` to a separate YAML file.
- 2020-05-13: `patron_id_field` was added as an optional setting. The default remains to use the `user_id` from the Libris data to look up patrons by cardnumber, but the backend can be told to use e.g. `userid` or `borrowernumber`.

Settings added over time:

| Date | Setting |
|---|---|
| 2019-11-29 | `update_library_data`, `close_article_request_on_receive` |
| 2019-12-13 | `ill_callnumber` |
| 2020-05-13 | `patron_id_field` (optional, default: cardnumber) |
| 2020-09-30 | `ill_notforloan` (optional, default: 0) |
| 2020-11-25 | `recordid_limit` (optional, default: 100) |
| 2021-02-22 | `patron_id_attributes` (optional) |
| 2022-04-19 | `patron_id_field_alt` (optional) |
| 2022-05-02 | `item_level_holds` (optional, default: off), `subfields_for_942` (optional) |
| 2024-02-13 | `item_homebranch_equals_ill_branch` (optional) |
| 2024-03-27 | `delete_article_request_on_close` (optional) |

## Licence

GPL-3.0-or-later, see [`LICENSE`](LICENSE).

Originally written by Magnus Enger (Libriotech). The plugin conversion is by Open Fifth.

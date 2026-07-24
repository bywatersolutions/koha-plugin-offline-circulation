# Koha Offline Circulation companion plugin

Companion plugin for the
[Koha Offline Circulation desktop app](https://github.com/bywatersolutions/koha-offline-circulation).
It gives the app a first-class server side: the borrowers database the app
uses for offline patron lookups is built once nightly on the Koha server,
and transactions upload in a single request with server-enforced duplicate
protection.

With the plugin installed, the desktop app's "Koha plugin" connection
method replaces both the saved-reports setup and REST paging, and OAuth2
API tokens work for downloads *and* uploads — a circulation computer needs
no stored staff password at all.

## What it does

- **Nightly build** (`cronjob_nightly`): generates `borrowers.db` — the
  same SQLite schema `create_koc_db.pl` has produced since 2008 — into
  `/var/lib/koha/<instance>/offline_circ/`. Built on demand if a client
  asks before the first cron run.
- **`GET /api/v1/contrib/offlinecirc/borrowers.db`** — serves the file.
  Supports `If-Modified-Since`, so an up-to-date client costs the server
  nothing. Requires the `catalogue` permission.
- **`GET /api/v1/contrib/offlinecirc/version`** — probe endpoint the app
  uses to detect the plugin; reports API version and when the database
  was last built. Requires the `catalogue` permission.
- **`POST /api/v1/contrib/offlinecirc/transactions`** — accepts a batch
  of offline transactions as JSON and returns a per-transaction result.
  Transactions are queued for staff review (Circulation → Pending offline
  circulation actions) or processed immediately, per the request. A
  digest of each transaction's content is remembered, so retrying an
  upload can never process a transaction twice — a rejected transaction
  is not remembered and stays eligible for retry. Requires the
  `circulate` permission.

## Installation

Download the `.kpz` from the releases page and upload it via
Administration → Manage plugins (requires `enable_plugins = 1` in
`koha-conf.xml`). Ensure the standard `plugins_nightly.pl` cronjob is
enabled (it is by default on package installs).

## Authentication

The endpoints accept any Koha REST API authentication: OAuth2 client
credentials tokens (recommended — revocable per machine, unable to log
into the staff interface), basic authentication with `RESTBasicAuth`
enabled, or cookie sessions.

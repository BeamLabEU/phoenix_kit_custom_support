# Changelog

All notable changes to this project will be documented in this file.

This project adheres to [Semantic Versioning](https://semver.org/).

## 0.6.0 - 2026-11-29

Run the module migration when upgrading (chain V2). It is additive, and it is needed even where guest requests stay off.

### Added

- **Requests without an account (opt-in, off by default).** Turn on **Requests without an account** in customer support settings (`customer_support_allow_anonymous_requests`). Visitors can then file a request with their name and email at `/support/request`, and follow and reply to it through an emailed, signed link at `/support/requests/:token`. The link expires after 30 days by default (`config :phoenix_kit_customer_support, guest_link_max_age:`). A request stays hidden from staff lists and counts until its email is confirmed by opening the link. Staff replies email the guest a fresh link, and the request page can email fresh links for every open request of an address. Internal notes never reach the guest. See `PhoenixKitCustomerSupport.GuestRequests`.
- **Spam controls for guest requests:** a honeypot field, per-address and per-network hourly rate limits on core's limiter (`:guest_rate_limit`), and an optional host check hook, for example a captcha (`:guest_request_check`). A limiter or hook that fails refuses the request.
- **Migration chain V2:** nullable `guest_name`, `guest_email` and `guest_verified_at` on `phoenix_kit_tickets`, an index on `lower(guest_email)`, and nullable `phoenix_kit_ticket_comments.user_uuid` for guest replies. `ExpectedSchema` describes the new objects.
- `test/csp_inline_tags_test.exs` guards against inline `<script>`, `<style>` and inline event handlers, so the module works under a nonce-only Content-Security-Policy. The guest pages carry core's CSP nonce session where core provides it.

### Changed

- **The core floor is raised to `>= 3.5.0 and < 4.0.0`,** the ecosystem-wide minimum.
- Staff ticket search also matches a guest request's email and name.

### Fixed

- Ticket broadcasts no longer fail for a ticket without a user.
- `create_ticket` now broadcasts the ticket with the associations the staff list reads.
- Comment broadcasts are sent after the transaction commits.
- A bulk update sent to a user's personal topic now contains only that user's tickets.

## 0.5.0 - 2026-10-27

### Changed

- **Core pin widened to `>= 2.65.0 and < 4.0.0`:** works with core 3.x (core 3.0 stops creating the module tables; this module's own chain builds its tables). The floor is the first core with the `file_references/0` and `expected_schema/0` callbacks, which now carry `@impl PhoenixKit.Module`.

### Added

- **The module now tells core's orphan-file check which of its rows point at a stored file** (`file_references/0`, in `FileReferences`): `phoenix_kit_ticket_attachments`. The SQL moved here verbatim from core's `PhoenixKit.Modules.Storage`; a test compares it with core's own copy. Core reads the callback from the first release after 2.64.1; before that, core's own list stays in force. No migration, no change in what counts as an orphan.
- **The module supplies the manifest of its 4 tables** (`expected_schema/0`, `PhoenixKitCustomerSupport.ExpectedSchema`), so `mix phoenix_kit.repair` and `mix phoenix_kit.doctor` check and repair them again, now from the module's own chain instead of core's manifest. Generated from `Migrations` by core's `dev_docs/squash/generate_module_manifest.exs`, never edited by hand. Core uses it from the first release after 2.64.1; before that nothing reads it. Repair is additive (it creates what is missing and reports the rest) and checks the tables only while the database is at the chain's current version. No migration.

## 0.4.0 - 2026-09-16

### Added

- `PhoenixKitCustomerSupport.Migrations` — this module now owns and
  versions the future shape of its 4 tables (`phoenix_kit_tickets`,
  `phoenix_kit_ticket_comments`, `phoenix_kit_ticket_attachments`,
  `phoenix_kit_ticket_status_history`) via its own migration chain, the
  same pattern already shipped for `phoenix_kit_posts`,
  `phoenix_kit_dashboards` and `phoenix_kit_warehouse`. `V1` adopts core's
  current `V135`/`V168` shape and stamps a `pkcs_schema:1` marker on
  `phoenix_kit_tickets`. One real change: `changed_by_uuid` on
  `phoenix_kit_ticket_status_history` is made nullable (its FK is
  `ON DELETE SET NULL`, which core's `NOT NULL` baseline contradicts and
  V164 documents without fixing) — a no-op on hosts that already carry it
  nullable, an `ALTER COLUMN … DROP NOT NULL` on hosts installed from the
  squashed baseline. Any legacy descriptive `COMMENT` on
  `phoenix_kit_tickets` is replaced by the marker.

### Fixed

- `Ticket.changeset/2` and `TicketStatusHistory.changeset/2` now validate
  against `column_widths/0`, the same widths V1's DDL uses, instead of a
  hard-coded `255`. `from_status`/`to_status` were not length-checked at
  all, so an over-long value raised at Postgres instead of returning a
  changeset error.
- README "Removing this module": `DROP TABLE` is not final while core's
  manifest still requires these tables (`mix phoenix_kit.repair` recreates
  them empty), and clearing the version marker does nothing because the next
  `mix phoenix_kit.update` re-stamps it. SQL is now schema-qualified.
- Typespecs: `Ticket.user_uuid` and `TicketStatusHistory.changed_by_uuid`
  can be `nil` (both FKs are `ON DELETE SET NULL`).

## 0.3.0 - 2026-08-14

### Changed

- **⚠️ Requires `phoenix_kit ~> 2.4`.** `Ticket.changeset/2` calls
  `PhoenixKit.Utils.Slug.put_slug/3`, which core added in 2.4.0. The previous
  `~> 2.0` let a host resolve a core without that function: the build succeeded
  and then raised `UndefinedFunctionError` on every ticket create and update, in
  the host's application. Nothing else about the requirement changed — it stays
  two-segment, so every later 2.x core still resolves.

### Fixed

- **Ticket slugs no longer change on every save (#7).** The local generator
  keyed on `get_change(:slug)`, which is nil on any save that does not carry a
  slug — so every status transition regenerated. The slugify then appended the
  last six digits of the millisecond clock, which produced a *new* value each
  time and cycled every ~16.7 minutes, so it never guaranteed uniqueness
  either. Cyrillic titles slugged to a bare timestamp. Existing tickets keep
  their timestamped slugs (their identifiers simply stop moving); new tickets
  get a clean romanized title slug, and collisions suffix `-2`, `-3` … against
  the unique index core V168 added.

- A title that slugifies to empty (punctuation-only, unromanizable script)
  now fails `validate_required(:slug)` on the changeset instead of inserting
  with a nil slug and raising `not_null_violation` at the database.

### Added

- `test/phoenix_kit_customer_support/ticket_slug_test.exs` — integration
  coverage for stable slugs, romanization, and `-2` collisions.
- `test/phoenix_kit_customer_support/ticket_slug_changeset_test.exs` —
  changeset-only coverage that does not need Postgres (existing slug survives
  status/title edits; a punctuation-only title is rejected).
- `pk_dep/3` in `mix.exs` — local `PHOENIX_KIT_PATH` override for running the
  suite against uncommitted core; the published pin is unchanged when unset.
- `PhoenixKit.Migration.ensure_current/2` in the test helper so a fresh
  `createdb` actually builds the tickets tables (they live in core's chain).

## 0.2.1 - 2026-08-11

### Changed

- Dependency updates: `phoenix_kit` 2.2.0 and the transitive set it pulls
  (`phoenix` 1.8.10, `hackney` 4.7.3). No source changes in this package.

## 0.2.0 - 2026-08-10

### Changed

- **⚠️ Requires `phoenix_kit ~> 2.0`.** The core pin moved to `~> 2.0`, so this
  release no longer resolves against core 1.7.

  Core 2.0.0 squashes the migration chain into a single `V135` baseline and makes
  V135 the chain's floor: `mix ecto.migrate` now *refuses* on a database below it
  rather than migrating. Check `mix phoenix_kit.status` **before** upgrading. A
  host below V135 must install `phoenix_kit 1.7.236` — the migration bridge, the
  last release carrying the full pre-squash chain — migrate until the reported
  version is at least V135, and only then move to 2.0.

  This package does not call migration internals, so the change is the pin
  itself.

### Fixed

- `TicketAttachment`'s `@moduledoc` pointed `file_uuid` at `PhoenixKit.Storage.File`,
  a module that exists in no current core. The `belongs_to` on the same schema
  already used the real one, `PhoenixKit.Modules.Storage.File`. From PR #6.

### Added

- `test/core_pin_conformance_test.exs` (from PR #6, adapted) — guards the core
  requirement against being re-narrowed to a single minor. A three-segment
  `~> 2.0.x` pin expands to `< 2.1.0` and excludes every later core minor; the
  resulting breakage lands on consumers' `mix deps.get`, never on this repo's
  own test run, so nothing else would catch it.

## 0.1.2 - 2026-05-09

### Added

- **Per-module Gettext backend** (#3) — `PhoenixKitCustomerSupport.Gettext` owns the translation catalogues for the four admin/user sidebar tab labels registered by this module. Locale is set per-request by the parent app; this module handles msgid lookup against the active locale.
- Translations for all sidebar tab msgids in `en` / `ru` / `et` (`priv/gettext/<locale>/LC_MESSAGES/default.po`).
- `lib/phoenix_kit_customer_support.ex` — `gettext_backend: PhoenixKitCustomerSupport.Gettext` on every `Tab.new!` call (`admin_tabs/0`, `settings_tabs/0`, `user_dashboard_tabs/0`).
- `test/phoenix_kit_customer_support/i18n_test.exs` — smoke test for backend wiring across all three tab callbacks and locale resolution; conditionally excluded via `:requires_phoenix_kit_i18n_api` when the resolved `phoenix_kit` predates `Tab.localized_label/1`.

### Changed

- **Ticket assignment status history** — `assign_ticket/3` now always records a status-history row on assignment, even when the ticket status doesn't change (encoded as `from == to`); note text now includes the assignee's email via `describe_user/1`.
- `mix.exs` — `:gettext` added to `extra_applications` and `deps`; `priv/gettext` added to package `files:` so catalogues ship to Hex consumers.

### Fixed

- `mix.exs` — package `files:` narrowed from `priv` to `priv/gettext` so future `priv/` content doesn't ship to Hex unintentionally.
- `describe_user/1` — dropped catch-all `rescue` that masked real DB faults inside `repo().transaction/1` (`Repo.get/2` already returns `nil` for missing rows).
- `test_helper.exs` — `psql` invocation wrapped in `try/rescue` so the helper degrades gracefully when `psql` isn't on PATH.

## 0.1.1 - 2026-05-05

### Fixed

- **Ticket attachment uploads** (#2) — successful uploads were silently dropped because `Enum.filter(&match?({:ok, _}, &1))` against `consume_uploaded_entries/3` output never matched (the function unwraps `{:ok, val}` into bare `val`).
- **Storage error crash** — returning `{:error, reason}` from the `consume_uploaded_entries/3` callback violates the `{:ok, term} | {:postpone, term}` contract and crashed the LiveView.
- **Hang on invalid file type** — errored upload entries (`:not_accepted`, `:too_large`) now get cancelled before `consume_uploaded_entries/3`, which previously raised on them.
- **`KeyError` after upload** — `file.original_name` → `file.original_file_name` in the admin pending-files list (the schema field name; the old reference crashed the LiveView and reset `pending_files`).
- **Image classification** — files were hardcoded as `"document"`, so images never got bucket placement or thumbnail variants. Now classified via `PhoenixKitCustomerSupport.Uploads.file_type_from_mime/1` from `entry.client_type`.

### Changed

- Uploads are consumed in the LiveView `progress` callback (`auto_upload: true`), so files appear in "Attached files" immediately after drop instead of staying in "Uploading…" until form submit.
- Admin attachment tiles wrap in `<a target="_blank" rel="noopener noreferrer">` to match user-side behaviour and click through to the original file.
- Storage errors now surface in the UI via `:upload_errors` instead of being logged-only.
- Internal: extracted `PhoenixKitCustomerSupport.Uploads.consume_entry/4` and `cancel_errored_entries/2` to deduplicate the upload pipeline across `Web.New`, `Web.UserNew`, and `Web.UserDetails` (~160 LOC removed).

## 0.1.0 - 2026-05-04

Initial release of PhoenixKit Customer Support as a standalone Hex package, extracted from PhoenixKit core (>= 1.7.104).

### Features

- **Ticket lifecycle** — `open → in_progress → resolved → closed` with full status-history audit trail (`PhoenixKitCustomerSupport.TicketStatusHistory`).
- **Comments and internal notes** — public comments visible to ticket owners, plus agent-only internal notes gated by the `customer_support_internal_notes_enabled` setting.
- **Attachments** — file uploads on tickets and comments via `PhoenixKit.Modules.Storage`, configurable through `customer_support_attachments_enabled`.
- **Assignment** — assign tickets to support staff; assignment changes are recorded.
- **Reopen flow** — closed tickets can be reopened by users or agents when `customer_support_allow_reopen` is `true`.
- **Admin LiveViews** — list / new / edit / details / settings under `/admin/customer-support` and `/admin/settings/customer-support`.
- **User-dashboard LiveViews** — list / new / details for the ticket owner under `/dashboard/customer-support/tickets` (routes wired by `PhoenixKitWeb.Integration` in core via `Code.ensure_loaded?` guards).
- **PubSub events** — `PhoenixKitCustomerSupport.Events` exposes per-user, per-ticket, and global topics for real-time updates.
- **Module auto-discovery** — implements `PhoenixKit.Module`; registered with PhoenixKit's module system at compile time, no manual router wiring required.

### Settings keys

| Key | Default | Description |
|-----|---------|-------------|
| `customer_support_enabled` | `false` | Enables the module globally. |
| `customer_support_per_page` | `20` | Tickets per page in admin and user list views. |
| `customer_support_comments_enabled` | `true` | Allow comments on tickets. |
| `customer_support_internal_notes_enabled` | `true` | Allow agent-only internal notes. |
| `customer_support_attachments_enabled` | `true` | Allow file attachments on tickets and comments. |
| `customer_support_allow_reopen` | `true` | Allow reopening of closed tickets. |

### Migration notes (from PhoenixKit core)

PhoenixKit core's V109 migration renames the legacy keys so existing installs migrate cleanly:

- Settings keys: `customer_service_*` → `customer_support_*`
- Permission key (`phoenix_kit_role_permissions.module_key`): `customer_service` → `customer_support`
- Routes: `/customer-service/*` → `/customer-support/*`
- Module: `PhoenixKitCustomerService` → `PhoenixKitCustomerSupport`
- Hex package: `phoenix_kit_customer_support`

Run `mix phoenix_kit.update` after upgrading core to apply V109.

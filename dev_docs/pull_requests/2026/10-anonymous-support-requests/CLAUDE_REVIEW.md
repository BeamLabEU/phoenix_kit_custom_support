# Claude review: everything since v0.5.0 (PR #10 anonymous support requests, PR #9 CSP guard, direct commits)

Range reviewed: `v0.5.0..11a1fe9`, which covers PR #9, PR #10 with its 18 follow-up fixes, the floor raise to core `>= 3.5.0 and < 4.0.0`, and the dependency updates. It was read after `CODEX_REVIEW.md`, and that review's fixes were not re-litigated. PR #9 has its own short review next to this one.

Checks against core: every core API the new code calls already exists at the 3.5.0 floor. They are `IpAddress.client_address_from_socket/1` and `network/1`, `Config.get_parent_endpoint/0`, `Users.RateLimiter.Backend`, `Mailer.get_from_email/0` and `get_from_name/0`, the `:phoenix_kit_mount_current_scope` hook, and the router pipelines. `PhoenixKitWeb.CSP` is feature-detected. No `@impl` or callback newer than the floor is used.

## Fixed

| Severity | Finding | Fix |
| --- | --- | --- |
| BUG - MEDIUM | **A NUL byte from the public form crashed the page.** `"\0"` is valid UTF-8, so the LiveView JSON payload and the Ecto cast both let it through. PostgreSQL then refuses it in `text`/`varchar`, and `repo().insert` raises `Postgrex.Error` instead of returning a changeset. This was reproduced for `submit/2`. `reply/3` has the same path. | `GuestRequests` strips NUL bytes from every string param at its boundary: `submit/2`, `change_request/1`, the guest reply, and `resend_links/2`'s address. Tests: `NUL bytes from the form are dropped…` and `a NUL byte in a reply is dropped…`. |
| BUG - MEDIUM | **Guest mail ignored a host's configured sender.** `GuestNotifier` read only the `from_email`/`from_name` *settings*, with a hard-coded `noreply@localhost` / `"Support"` fallback. On a host that sets `config :phoenix_kit, from_email:` (core's documented fallback), every guest confirmation, reply and link mail went out from `noreply@localhost`. Most relays (SES among them) reject that sender, and the failure is only logged, so guests silently never received their link. | Uses `PhoenixKit.Mailer.get_from_email/0` / `get_from_name/0`, the effective sender every core mail uses: Settings, then config, then default. Test: `is sent from core's effective sender, including a configured one`. |
| BUG - LOW | **The reply-mail subject carried the raw title.** A crafted submission (not the form's text input) can put `\r\n` in the title, which then went verbatim into the `Subject:` header of `reply_posted`. Delivery adapters mostly encode headers, but that should not be relied on. The impact is limited because only a verified owner's title is ever mailed, and only to that owner. | The subject is collapsed to one line. Test: `a line break in the title never reaches the reply subject`. |
| IMPROVEMENT - MEDIUM | **Staff could not find a guest request by its requester.** `list_tickets(search:)` matched only title and description, and a guest ticket has no user to filter by. The list shows the guest's email, but searching for it found nothing. | Search also matches `guest_email` and `guest_name`. Test: `staff search finds a guest request by its email and name`. |
| IMPROVEMENT - LOW | **Undocumented: guest links are bearer tokens in the URL path.** Access logs, Phoenix's request log and error trackers record them. `filter_parameters` does not help, because the token is in the path. | README › Guest requests now says so and points at `:guest_link_max_age`. |

## Not fixed (on record)

- **The reply rate limit is tight for a live conversation.** `RateLimit` applies `per_address` (default 5/hour) to the `:reply` bucket as well. A guest going back and forth with an agent can hit "Too many attempts" on the sixth reply in an hour. Replies need a valid link and send no mail, so the abuse they can cause is limited to filling one thread. A separate, higher `:reply` default would be reasonable, but it changes policy, so the default is unchanged here. Hosts can raise it with `config :phoenix_kit_customer_support, :guest_rate_limit, per_address: …`. That setting raises the request and resend limits too.
- **Unverified guest tickets are never purged.** They are hidden from every staff list and count, and creating them is rate-limited, but they stay in the table. A cleanup job (for example, delete unverified requests older than `link_max_age`) would be a separate feature.
- **A guest ticket moved to an account can become a guest's again.** `phoenix_kit_tickets.user_uuid` is `ON DELETE SET NULL` and `guest_email` is kept when a ticket moves. If that account is later deleted, the ticket again matches `Ticket.guest?/1`, and a still-unexpired link for it works again. The guest is the original requester, so this exposes nothing they did not file. Nothing in this module moves tickets today, so it is left as is.
- **The guest page shows no attachments.** Staff attachments on public comments are not shown to the guest. The page is text-only by design for now.
- **Malformed LiveView events crash only their own process.** For example, `"resend"` without an `email` key raises `FunctionClauseError`. Only a hand-crafted client can send one, and the crash costs nobody else anything.
- **`ExpectedSchema` marks the V2 objects `since: 1`.** This is what core's generator emits for every module manifest, including chains at V8. Repair only checks a database already at the chain's current version, so the value is harmless.

## Verification

- `mix test`: 123 tests, 0 failures (5 new), PostgreSQL integration enabled.
- `mix precommit`: compile with warnings as errors, `deps.unlock --check-unused`, format, `credo --strict` and dialyzer all passed.

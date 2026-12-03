# TODOS

Work this SDK deliberately does not do yet. Each item says why it was deferred and what would reopen
it, so nobody has to re-derive the decision or re-propose it without new information. The reasons come
from the plan for [epic #4](https://github.com/octoverse-id/octonomy-php/issues/4), and this file was
created by [#32](https://github.com/octoverse-id/octonomy-php/issues/32).

An item leaves this file when its reason stops holding. The pull request that removes it says which
condition changed. Bugs and planned work are GitHub issues, not entries here.

## Deferred

### Typed webhook events and a PSR-15 handler

- **What:** typed event and snapshot classes for each `event_type`, decoded from a verified delivery,
  and a PSR-15 request handler that verifies and dispatches them.
- **Why deferred:** no Octonomy deployment emits webhooks yet. The server's outbox transport defaults
  to `logging`, so a typed event model would be written against a payload no consumer has received,
  and could drift before the first delivery. `Webhook::verify()`
  ([#26](https://github.com/octoverse-id/octonomy-php/issues/26)) ships instead, because it is right
  whatever the payloads become: an HMAC over the raw body, compared in constant time.
- **Reopen when:** a deployment sets `OCTONOMY_OUTBOX_TRANSPORT=webhook` and a consumer of this SDK
  receives its events.

### A Laravel package

- **What:** a service provider, a publishable config file and a container binding, shipped as a
  package.
- **Why deferred:** nothing says which framework, or which version of one, the consumers run. A
  package would also be two packages: a Laravel 7-era application on PHP 7.4 and a Laravel 11
  application on PHP 8.2 need different provider code. The client takes one options array, so wiring
  it needs no package. [The guide](docs/guide.md#13-in-a-framework) shows that wiring for Laravel and
  Symfony.
- **Reopen when:** a consumer names its framework and version, and the guide's wiring falls short
  for it.

### A typed metadata decode helper

- **What:** a helper that decodes a model's `metadata` into a caller's own type, like octonomy-go's
  `DecodeMetadata[T]`.
- **Why deferred:** PHP has no generics, so the helper has no clean analogue here. A caller's own
  mapper over the array would be the whole of it. `metadata` is caller-written JSON, and it reads back
  in the shape it was written: an array at the top level, objects below it as `\stdClass`
  ([#48](https://github.com/octoverse-id/octonomy-php/issues/48),
  [`docs/api.md`](docs/api.md#metadata-round-trips)).
- **Reopen when:** callers repeat the same mapping often enough that a helper would remove real code.
  The design must type the result without generics.

### A public demo instance

- **What:** a hosted Octonomy with published credentials, so an evaluator could try the SDK with
  nothing installed.
- **Why deferred:** it was considered and cut. Read-only credentials cannot run the quickstart,
  which writes. Published write credentials cannot be protected: the server configures no request
  throttling, so anyone holding them could load the instance at will. And no one is named to own the
  hosting and its abuse. The dev server gives the same trial locally in two commands
  (`vendor/bin/octonomy-dev-server run examples/quickstart.php`).
- **Reopen when:** the server can rate-limit a token, and someone is named to own the instance.

## Considered and cut

These were decided against, and each decision lives where it binds. Read the reason there before
reopening one:

- **A `doc_url` on every exception, and a docs site to host error pages.** Each message states the
  fix itself instead ([`Internal\ErrorMessage`](src/Internal/ErrorMessage.php)).
- **A behavioral fake of Octonomy**, with state, writes or paging. `Testing\FixtureClient` replays
  captures and nothing more ([`AGENTS.md`](AGENTS.md), #28).
- **A runtime deprecation notice on the 1.x line.** See
  [versioning.md](docs/versioning.md#release-lines-and-support), under "No runtime notice".

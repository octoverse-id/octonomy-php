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
- **Why deferred:** when this was deferred, no known deployment emitted webhooks. The server's outbox
  transport defaults to `logging`, and webhooks need an operator to switch it. A typed event model
  would be written against a payload no consumer of this SDK has received, and could drift before
  the first delivery. `Webhook::verify()`
  ([#26](https://github.com/octoverse-id/octonomy-php/issues/26)) ships instead, because it is right
  whatever the payloads become: an HMAC over the raw body, compared in constant time.
- **Reopen when:** a deployment sets `OCTONOMY_OUTBOX_TRANSPORT=webhook` and a consumer of this SDK
  receives its events.

### A Laravel package

- **What:** a service provider, a publishable config file and a container binding, shipped as a
  package.
- **Why deferred:** nothing says which framework, or which version of one, the consumers run, and a
  package would have to support both SDK lines and every Laravel version they serve. Wiring the
  client needs no package, since it takes one options array:
  [the guide](docs/guide.md#13-in-a-framework) does it for Laravel and Symfony in a few lines.
- **Reopen when:** a consumer names its framework and version, and the guide's wiring falls short
  for it.

### A typed metadata decode helper

- **What:** a helper that decodes a model's `metadata` into a caller's own type, like octonomy-go's
  `DecodeMetadata[T]`.
- **Why deferred:** no caller is known to map metadata the same way twice, so a helper would remove no
  code yet. PHP has no runtime generics either, so a helper could type its result only in PHPDoc
  templates, which a caller's own mapper can carry as well. `metadata` is caller-written JSON, and it
  reads back in the shape it was written: an array at the top level, objects below it as `\stdClass`
  ([#48](https://github.com/octoverse-id/octonomy-php/issues/48),
  [`docs/api.md`](docs/api.md#metadata-round-trips)).
- **Reopen when:** callers repeat the same mapping often enough that a helper would remove real code.
  The design must type the result without generics.

### A public demo instance

- **What:** a hosted Octonomy with published credentials, so an evaluator could try the SDK with
  nothing installed.
- **Why deferred:** it was considered and cut. Read-only credentials cannot run the quickstart,
  which writes. Published write credentials would let anyone load the instance: the server has no
  request throttling of its own, and its operations guide puts rate limiting at the edge, in front of
  it. So a public instance needs that edge, and someone to run it and handle abuse, and no one is
  named. The dev server gives the same trial locally in two commands
  (`vendor/bin/octonomy-dev-server run examples/quickstart.php`).
- **Reopen when:** someone is named to own the instance, its edge rate limiting and its abuse.

## Considered and cut

These were decided against, and each decision lives where it binds. Read the reason there before
reopening one:

- **A `doc_url` on every exception, and a docs site to host error pages.** Each message states the
  fix itself instead ([`Internal\ErrorMessage`](src/Internal/ErrorMessage.php)).
- **A behavioral fake of Octonomy**, with state, writes or paging. `Testing\FixtureClient` replays
  captures and nothing more ([`AGENTS.md`](AGENTS.md), #28).
- **A runtime deprecation notice on the 1.x line.** See
  [versioning.md](docs/versioning.md#release-lines-and-support), under "No runtime notice".

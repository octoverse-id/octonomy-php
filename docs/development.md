# Development

## Setup

```bash
git clone https://github.com/octoverse-id/octonomy-php.git
cd octonomy-php
composer install
make test
```

Developing `main` requires PHP 8.2+. `make php74` checks in Docker that `main` still downgrades to PHP
7.4 ([The PHP 7.4 line](#the-php-74-line)). The 1.x line itself lives on `support/php7.4`, with CI of
its own. Guzzle is the
only direct runtime dependency that ships code, beside the PSR HTTP interface packages it implements; dev
tools (PHPUnit, PHPStan, php-cs-fixer) are installed via `composer install`.

## Quality gates

```bash
make cs        # php-cs-fixer --dry-run (PSR-12 / PER-CS)
make cs-fix    # apply style fixes
make stan      # phpstan analyse (level in phpstan.neon.dist)
make test      # phpunit
make coverage  # phpunit --coverage-text (needs Xdebug or PCOV)
make check     # cs + stan + test + the release-line guard and its tests + the drift gate's tests
               # (fast pre-push gate)
make version-check       # Client::VERSION against the latest CHANGELOG.md release heading
make release-line-guard  # this tree against its release line (docs/release.md)
make rector-rule    # the opt-in Rector rule against its fixture project (needs network)
make contract-drift # the newest stable server release against the vendored baseline (needs Docker, gh)
make release-check  # the full pre-release gate
```

`cs`, `cs-fix`, `stan`, `test` and `check` are also Composer scripts, though `composer check` runs
only the first three gates, not the guard. CI runs `make version-check` on every PR, and the
release-line guard with its tests in a workflow of its own, `release-line.yml`, which also runs on
every tag push ([release.md](release.md#the-release-line-guard)).

## Testing approach

Tests use Guzzle's `MockHandler` (via `tests/SdkTestCase.php`) to stand up a fake Octonomy and assert
the wire contract. `psr18ClientWith()` does the same through `ReplayingClient`, a PSR-18 client that is
not Guzzle's, for what the SDK sends through `sendRequest()`. Only `tests/Http/SdkBuiltClientTest.php`
sends for real. It covers the client the SDK builds, which a mock handler would replace, by sending to a
`php -S` server that records the request line and answers 204 with no body (#64). The other tests
check:

- **Request side:** method, path, `Authorization` and `X-Tenant-ID` headers, query params, and JSON
  body — read back through `$this->lastRequest()`, `$this->lastQuery()`, `$this->lastJsonBody()`.
- **Response side:** the decoded model / `ResultList`, and error→exception mapping via
  `expectException(...)` or a try/catch on `ApiException`. The responses are never written by hand:
  each test replays one captured from a real server with `self::captured('v1/tags/get')` (see
  [Captured response fixtures](#captured-response-fixtures)). A shape no conforming server sends — a
  missing envelope, invalid JSON, a gateway's HTML — is built with
  `self::syntheticNegative(SyntheticNegative::MISSING_ENVELOPE, 200, '[]')`, whose first argument names
  which carve-out applies. A negative that differs from a captured response in one named respect, such
  as a field removed or mistyped, is built with `self::syntheticNegativeFrom('v1/tags/get',
  SyntheticNegative::MISSING_FIELD, $break)`, which applies `$break` to the captured body and keeps
  everything else as the server sent it. A capture from one api_version replayed as the other's is a
  negative too (`SyntheticNegative::UNDECLARED_FIELD` for the namespace pair on v1), never a capture. `clientWith()` and `transportWith()` accept only these,
  refuse a capture (or a negative made from one) on a client of the other api_version, which is v2
  unless the test passes `['api_version' => ApiVersion::V1]`, and
  `NoHandWrittenResponseBodiesTest` fails on any `GuzzleHttp\` reference outside the fixture helpers,
  so there is no third way in.

Use PHPUnit attributes (`#[DataProvider]`), not doc-comment annotations. Keep new code covered.

## Integration tests against a real server

The unit suite replays bodies captured from a real server, but only those, and only as that server
was when they were captured. `scripts/octonomy-harness.sh` boots a real Octonomy and the
`integration` PHPUnit suite (`tests/Integration/`) runs the SDK end to end against it. You need
Docker and curl.

```bash
make harness-up         # boot, migrate, mint tokens, seed, write .octonomy-harness.env
make test-integration   # sources .octonomy-harness.env, runs --testsuite integration
make harness-down       # remove the containers, the network, and the env file
make harness-logs       # dump container logs when a boot or a test fails
```

`harness-up` takes about a minute warm; the first run also pulls the images. It publishes the server
on `127.0.0.1` only, and the pinned Postgres keeps its data on a tmpfs, so it creates no Docker volume
and `down` leaves nothing behind ([#82](https://github.com/octoverse-id/octonomy-php/issues/82)). An
`OCTONOMY_HARNESS_POSTGRES_IMAGE` override keeps the mounts its image declares, which for an official
Postgres image is an anonymous volume per boot.
Docker Engine before 28.0, or a daemon set up for
[direct routing](https://docs.docker.com/engine/network/port-publishing/#direct-routing) to containers,
still lets another host on the network reach a port published on localhost
([moby/moby#45610](https://github.com/moby/moby/issues/45610)). It fails, with container
logs, unless the environment is genuinely usable: namespaced writes return 201 and persist their
namespace, each exact merchant grant is refused outside its own namespace, and every seeded partition
reads back with exactly the rows it was given. Overrides must use only `A-Z a-z 0-9 . _ -`, because they
are written unescaped into Docker flags, JSON, URLs, and the sourced env file.

**The gate.** With `OCTONOMY_TEST_BASE_URL` empty every integration test skips, so `make test` and a
bare `vendor/bin/phpunit` stay hermetic. CI sets `OCTONOMY_INTEGRATION_REQUIRED=1`, which turns that
skip into a failure. A base URL without a token or tenant is always a failure: that is a broken
harness, not an absent one.

**Images** are pinned by digest (Octonomy `3.2.2`, Postgres `16`), and an override through
`OCTONOMY_HARNESS_IMAGE` / `OCTONOMY_HARNESS_POSTGRES_IMAGE` that is not a digest is refused unless
`OCTONOMY_HARNESS_ALLOW_UNPINNED=1` is set. Moving the Octonomy pin means re-capturing the fixtures
(`make fixtures`) and re-vendoring both specs ([Keeping the contract current](#keeping-the-contract-current))
in the same PR; the unit suite fails until you do. Every other knob is an `OCTONOMY_HARNESS_*` variable read
at the top of the script; `OCTONOMY_HARNESS_PORT` (default `8000`) is the one you are most likely to
need.

**The seeded corpus** is written with curl, not through the SDK, so a defect in the SDK cannot shape
the data its own tests and fixtures are read from. All rows belong to tenant `harness-tenant`:

| Partition | Vocabularies | Tags | Aliases | Assignments (`product/…`) |
| --------- | ------------ | ---- | ------- | ------------------------- |
| global | `colors` (shared), `sizes` (`harness-app`) | `color/red`, `color/green`, `color/maroon` (child of red), `size/large` | `scarlet` → red, `big` → large | `sku-001`: red, large; `sku-002`: green, red via `scarlet` |
| `merchant:harness-merchant-a` | `harness-probe-a` | `color/red` (in global `colors`), `label/sale` | `promo` → sale | `sku-001`: red, sale |
| `merchant:harness-merchant-b` | `harness-probe-b` | `color/red`, `label/clearance` | — | `sku-001`: red |

The `harness-probe-*` vocabularies are left by the grant probes that run before seeding; a third,
`harness-probe`, sits alone in `merchant:harness-merchant`. `/api/v1` can address only the global
partition. After seeding, `assert_corpus` reads every resource back from every partition above and
requires these exact counts. The script's comment at `seed_corpus` is the source of truth; keep this
table in step with it.

**Provenance.** The script is a port of `octonomy-go/scripts/octonomy-harness.sh`. Its header lists what
is deliberately different here; offer changes to the shared parts upstream.

### The dev server

`scripts/octonomy-dev-server` is the package's Composer bin (`vendor/bin/octonomy-dev-server` in a
project that requires the SDK; the README documents it for users). It runs this same harness under
names of its own: containers prefixed `octonomy-php-dev-server` and the env file
`.octonomy-dev-server.env` in the package directory, which here is the repository root. A script run
through it writes, and the integration suite needs the corpus exactly as seeded, so the two never
share a server, and `up` on one never removes the other. Both default to port 8000, so run them side
by side with `OCTONOMY_HARNESS_PORT` set for one. Like the integration harness, the dev server listens
on `127.0.0.1` only, and with the pinned Postgres it keeps its database in memory and leaves no volume
behind.

```bash
scripts/octonomy-dev-server run examples/quickstart.php   # or: composer exec octonomy-dev-server run ...
scripts/octonomy-dev-server down
```

Composer links a package's bin only into projects that require it, so in a checkout it is
`scripts/octonomy-dev-server`, or `composer exec octonomy-dev-server`, which finds it in both.
`octonomy-harness.sh status` decides what `run` does: 0, up, reuse it; 1, down, boot; 2, containers
under the prefix exist without this env file, refuse. That last is another installation's server (a
consumer project's, if you also run one from this checkout): every installation keeps its env file in
its own package directory under the one prefix, so booting would destroy that server and leave its
project holding rejected tokens. `up` refuses it too. `run` then hands the script each
`OCTONOMY_TEST_<NAME>` from the env file as `OCTONOMY_<NAME>`: the file itself keeps the names the
integration suite reads, and the script sees none, not even one inherited from your shell, so a test
suite it runs stays skipped. `tests/DevServerTest.php` covers it with a fake `docker` on `PATH`,
without booting anything; CI's `dev-server` job installs the SDK into an empty Composer project and
runs the quickstart through the real `vendor/bin` proxy.

## Captured response fixtures

Every response body the unit suite replays was sent by a real Octonomy. `resources/fixtures/` holds
one JSON file per exchange, by API version, resource group, and operation:

```text
resources/fixtures/
  manifest.json                  server image + version, and a sha256 per fixture
  v1/tags/get.json               {"request": {...}, "response": {"status", "headers", "body"}}
  v1/errors/not-found.json
  v2/vocabularies/list-include-global.json
  health/ready-unavailable.json  a health probe: no api_version, outside /api
  ...
```

The corpus sits under `resources/`, not `tests/`, because it ships: `Testing\FixtureClient` replays it
to callers' own tests from a Composer install (#28), and CI's `dev-server` job proves it loads from
one. Never mark `resources/` `export-ignore`.

The `response` half is what tests replay. The `request` half records what produced it — method,
path, query, the namespace headers, which credential sent it (never the token), and the body — so a
reviewer can see why the server answered as it did.

Coverage, for each of `/api/v1` (the global partition) and `/api/v2` (merchant A's namespace): the
create, get, list, update and delete of vocabularies, tags and tag aliases; a tag's aliases,
resources and audit log; assignment create (201 new, 200 existing), delete, bulk-assign and
bulk-remove; resource tags and their replacement; tag resolution by slug and by alias; audit logs;
an empty list and a middle page with both links; and one error envelope per code the SDK maps
(`not_found`, `conflict`, `validation_error`, `authentication_required`, `forbidden`,
`tenant_mismatch`, `inactive_tag`, plus v1's `application_mismatch` and `namespace_not_supported`).
v2 also reads the global partition and an `include_global` list, so its corpus holds populated and
null namespace pairs side by side, and walks merchant A's tags as `walk()` does (#25): at limit 3 a
full page and then a short last one, asked for at the offset the first ended on, an empty page past
the end, the walk's own limit of 200, and a negative offset, which the server serves from 0; v1's holds no namespace fields at all. `health/` holds the probes,
sent with no credentials: `/health/live` and `/health/ready` answering 200, and `/health/ready`
answering 503 with the harness database stopped.

Some of what the server really sends differs from what you might assume. This is why the fixtures
exist:

- A bad or missing bearer token gets **403**, not 401, with code `authentication_required`. The
  server sends no `WWW-Authenticate` challenge, so DRF downgrades the status.
- A tag's `parent_id` and `vocabulary_id` are **omitted** when null, while `application_id` and
  `description` are sent as `null`.
- `metadata` read back from the database comes in Postgres `jsonb` key order, which can differ from
  the order it was written in.
- Through server 3.2.1, `/health/ready` kept answering 200 for up to a minute after the database
  stopped. The server keeps each database connection for 60 seconds and checked readiness by opening
  a cursor on it, which needs no round trip, so only a request served on a new connection saw the
  database gone. From 3.2.2 it runs a query on every probe and answers 503 on the first one.

### Refreshing

```bash
make fixtures    # boot a fresh harness, capture, tear it down
```

Capture writes rows, so `make fixtures` boots its own harness (replacing any you have running) and
removes it afterwards. It needs Docker, curl and PHP. `scripts/capture-fixtures.php` talks to the
server over raw HTTP, never through the SDK, for the reason the harness seeds with curl. Each request
must return the status a conforming server gives, so a changed contract stops the capture rather
than being recorded as the new truth.

The health probes are captured last, because the not-ready answer needs the database gone: the
capture runs `scripts/octonomy-harness.sh stop-db` and re-sends `/health/ready` every two seconds, for
up to two minutes, until it answers 503. From 3.2.2 the server documents a 503 on the first probe
after its database goes away; an older one, which the drift gate can capture, took up to a minute
(see the readiness note above). Either way it leaves the harness serving nothing until it is removed.

Two captures of the same server produce byte-identical files. A new capture goes after every existing
one of its version, so the ids and timestamps captured before it keep their stand-ins. Request ids are
numbered across the whole capture, though, so one added to v2 renumbers the health probes' (#25). Volatile values are replaced with stable
stand-ins of the same format: each UUID becomes `00000000-0000-4000-8000-<n>` and each request id
`req_<n>`, both numbered by first appearance; each timestamp becomes `2026-01-01T00:00:00` plus its
chronological rank in seconds, keeping its fraction length and zone suffix; and the harness base URL
becomes `http://127.0.0.1:8000`. Everything else is exactly what the server sent, including key
order, null versus absent keys, and `{}` versus `[]`.

A refresh is its own PR, reviewed like code: the diff is the server's behavior change. Never edit a
fixture by hand. `CapturedCorpusTest` fails if a file differs from the hash in the manifest, if a
file is added or lost, if the manifest names a different image than the harness pins, or if the
corpus stops holding exactly the operations it lists as required. Capturing a new operation means
adding it to that list in the same PR.

## The PHP 7.4 line

`main` is the 2.x line, and the source the 1.x line came from. The 1.x line for PHP 7.4 (epic #4) was
generated from it by Rector, once:
`support/php7.4` holds that tree, generated from `main` at `c1626d4` and reviewed and committed in
[#29](https://github.com/octoverse-id/octonomy-php/issues/29). It is never regenerated. From then on
it is its own code, with its own CI and its own README, CHANGELOG, Makefile and `AGENTS.md` section,
and a change reaches it as described in [Changing the 1.x line](#changing-the-1x-line).

CI still proves on every PR and every push to `main` that the generated tree works on a real PHP 7.4.
The proof runs in a throwaway directory and commits nothing. It keeps `main` portable, so a fix both
lines need can still be carried across.

```bash
make php74    # downgrade into a temp dir, then prove it on PHP 7.4 in Docker
```

`make php74` takes about a minute and needs Docker. The pieces, which CI's `php74` job runs one by one:

| Piece | What it is |
| ----- | ---------- |
| `tools/rector/` | An isolated Composer project with `rector/rector` pinned to one exact version, and the downgrade config `rector.php` (`withDowngradeSets(php74: true)`, the `down-to-php74` level set). It is kept out of the root `require-dev` because Rector requires its own PHPStan, which would tie `main`'s static analysis to every Rector upgrade, and `composer.lock` is not committed, so only an exact constraint pins it. The PHPStan Rector runs on is pinned exactly too: Rector's own range (`^2.3.0` for 2.7.0) would float to a PHPStan it was not released with, and PHPStan 2.3.4 makes Rector 2.7.0 and 2.8.1 fail on every file. Bump the two together, in a PR of their own; Dependabot opens one for the pair, and does not auto-merge it, since the `php74` job that proves it is not a required check. Merge it by hand once that job is green. |
| `compat/` | The 7.4 line's config, laid over the downgraded tree: `composer.json` (`php >=7.4`, Guzzle `^7.8` and the PSR HTTP interfaces, PHPUnit `^9.6`, and `config.platform.php` 7.4.33 so it resolves for 7.4 on any PHP), `phpunit.xml.dist` on the PHPUnit 9 schema, `phpstan.neon.dist` at `phpVersion: 70400`, and `.php-cs-fixer.dist.php` at `@PSR12`. |
| `scripts/php74-downgrade.sh <dir>` | Copies `src/`, `tests/`, `examples/`, `rector/`, the harness and dev-server scripts, and the vendored specs with the Markdown tests read (`docs/versioning.md`, and for `GuideTest` the guide, `docs/api.md`, `README.md` and `CHANGELOG.md`) into `<dir>`, runs Rector over the PHP, lays `compat/` over it, and formats it at `@PSR12`. Any non-zero exit from Rector fails it. |
| `scripts/php74-check.sh <dir> <main-junit.xml>` | Run with PHP 7.4 after `composer install` in `<dir>`. It runs `php -l` on every file, the `@PSR12` dry run, PHPStan at `phpVersion: 70400`, and PHPUnit 9.6. Then it requires that the suite ran exactly the tests `main`'s suite ran, data sets included, each with the same outcome (passed, skipped or failed), compared through each run's JUnit log. It reports every failing check, not just the first. |

`phpVersion: 70400` applies to the downgraded tree only. On `main` it would flag every 8.x construct
`main` deliberately uses.

**What `main` must not do.** Rector downgrades most of 8.2, but not everything:

- **No enums.** Rector turns an enum case into a plain string constant, so code that tells a case
  apart by type stops working, and it crashes on a named-argument call that skips an enum default
  (#5). Use a class of string constants, like `ApiVersion`.
- **No behavior that depends on a union type, `readonly`, or another 8.x-only check.** The downgrade
  deletes union types and the `readonly` keyword, so on 7.4 a wrong type passes and a model's
  properties can be written. When a test asserts a refusal, make the check explicit, as
  `SdkTestCase::mockedHttpClient()` does.
- **No PHPUnit attribute but `#[DataProvider]`.** PHPUnit 9 reads annotations only, and the stock
  downgrade deletes an attribute it is not configured for, or writes a bare `@dataProvider` without
  the method name. `tools/rector/src/DataProviderAttributeToAnnotationRector.php` writes the
  annotation with the name, and fails the run on any other PHPUnit attribute (`#[Test]`, `#[Depends]`,
  ...) rather than let it be deleted. Teach that rule a new attribute before using it.

PHPStan on the 7.4 tree ignores two kinds of error (`compat/phpstan.neon.dist`), each checked for
staleness, so it fails once its cause goes. `property.readOnlyByPhpDocDefaultValue`: Rector keeps a
promoted parameter's default on the property it de-promotes, beside a `@readonly` tag. And
`class.notFound` with `argument.type` in `src/Http/PathAsIsCurlFactory.php`: PHPStan for 7.4 knows no
`\CurlHandle`, which the downgraded handle check names for PHP 8's sake.

### Changing the 1.x line

`support/php7.4` takes what `main` ships for the current `/api/v2` until its `1.0.0`, and after that
security fixes and major bug fixes only; features ship on 2.x alone
([#33](https://github.com/octoverse-id/octonomy-php/issues/33)). Every change reaches it the same way:

1. Branch from `support/php7.4` as usual (`fix/<issue>-...`) and open the pull request against it.
   Its CI runs PHP 7.4 to 8.4, PHPStan at `phpVersion: 70400`, the integration suite and the dev
   server on PHP 7.4, and the release-line guard.
2. A fix both lines need lands on `main` first. Carry it across by cherry-picking when it applies
   cleanly. When it does not, run `scripts/php74-downgrade.sh` from `main` into a temp dir and copy
   only the files the fix changed, so the 7.4 form is Rector's rather than written by hand.
3. Never regenerate the whole branch over itself: its README, CHANGELOG, Makefile, CI and
   `AGENTS.md` section are its own, and copying the full tree would revert them.

## The opt-in Rector rule

`rector/src/FlagModelPropertyWriteRector.php` is a Rector 2 rule for the SDK's users, which flags writes
to model properties before a move from 1.x to 2.x
([upgrading-1-to-2.md](upgrading-1-to-2.md#finding-writes-before-you-move)). It ships in the package
and autoloads as `Octoverse\Octonomy\Rector\`, but nothing in `src/` loads it, so Rector is not one of
the SDK's dependencies: a project that names the rule in its Rector configuration has Rector already.
That also keeps it out of reach of the root PHPStan and the unit suite, which have no Rector, so it is
proven against a project instead:

```bash
make rector-rule   # the fixture project against this tree (needs network)
make php74         # also runs it against the 1.x tree on PHP 7.4
```

`scripts/rector-rule-check.sh` installs the SDK from a tree and the newest Rector 2 into a copy of
`rector/tests/project`, runs the project's `rector-octonomy.php` (the configuration the upgrade guide
shows), and requires four things: a dry run that applies the rule and exits non-zero, `src/` equal to
`expected/` once the rule is applied, a second dry run with nothing left to do, and PHPStan level 8 on
the rule as installed. CI runs it in the `static` job against `main`'s checkout and in the `php74` job
against the 7.4 tree. Both trees must produce the same `expected/`: on 2.x the rule reads the native
`readonly`, on 1.x the `@readonly` docblocks the downgrade leaves.

To change what the rule finds, change `rector/tests/project/src/Writes.php` and `expected/Writes.php`
together: a case the rule must flag goes in `run()`, and one it must leave alone in `untouched()`.
Keep the project valid PHP 7.4, since the 1.x line runs it as written. The rule itself is written for
8.2 and downgraded with `src/`.

## Running against your own Octonomy

Start an Octonomy server (see that repo's README), create a service token, then run an example:

```bash
OCTONOMY_BASE_URL=http://localhost:8000 \
OCTONOMY_TOKEN=svc_... \
OCTONOMY_TENANT_ID=acme \
OCTONOMY_APPLICATION_ID=storefront \
php examples/quickstart.php
```

Each example's first comment says what its token needs. `health.php` reads `OCTONOMY_BASE_URL` alone.

## The examples

`examples/` holds one runnable program per resource group beside the quickstart (#27). They share
`examples/support/bootstrap.php`, which loads the autoloader, builds the client from the environment,
and holds the `ensure*()` helpers; the quickstart does not use it, so it stays one file. An example must:

- **Run twice in a row against one server.** The dev server keeps what each run wrote, and so does a
  reader's own Octonomy. Create a row it needs through `ensureVocabulary()`, `ensureTag()` or
  `ensureAlias()`, which take the 409 an earlier run's row causes and find that row, and undo what it
  changes: a row it deletes it reactivates, and a resource it tags it untags. A second run then prints
  what the first did.
- **Use slugs and resource ids no other example uses.** Each one then starts from the same state
  whatever ran before it.
- **Exit non-zero when something fails,** so CI notices: an `OctonomyException` ends it through
  `exampleFail()`, which says why on stderr. It checks a result itself only where a wrong one would
  print nothing amiss, as `audit-logs.php` does when its own request is missing from the history.

CI's `dev-server` job runs every `examples/*.php` the installed package ships twice, from an empty
Composer project, so a new one is covered without being listed. PHPStan reads them on both lines.

A new example also needs a row in [`guide.md`](guide.md)'s table: `GuideTest` fails until the guide links
every `examples/*.php`, and fails on any link in the guide whose file or heading is gone, or on PHP or
YAML outside its testing and framework sections, where it would duplicate an example.

## DX targets

What a developer meets on the way to a first call, written down as targets
([#34](https://github.com/octoverse-id/octonomy-php/issues/34)) so that a later DX review measures
against numbers rather than an opinion. They are targets, not claims. The release DX check
([release.md](release.md#cutting-a-release), step 8) measures them, and each row says how.

| Target | Value | Measured as |
| --- | --- | --- |
| Time to hello world (TTHW), warm | under 2 minutes | [the protocol below](#timing-the-first-call), with both images already pulled |
| TTHW, cold | recorded, never judged | the same protocol with neither image present, whenever a machine is in that state anyway. Pulling the images dominates, and depends on the connection |
| Steps to a first call | 2 | the commands a reader types in an empty directory, outside any Composer project, with Docker running: `composer require octoverse-id/octonomy-php`, then `vendor/bin/octonomy-dev-server run examples/quickstart.php`, with no file to write and no variable to set |
| Error messages with a fix | 10 of 10 | [the ten failures below](#the-ten-failures), each triggered once: a message counts when it carries a `Fix:` sentence, as `Internal\ErrorMessage`'s formula requires |
| Runnable examples | 9 of 9 | every `examples/*.php` exits 0 twice in a row against one dev server, as CI's `dev-server` job runs them |
| Resource group coverage | 8 of 8 | [the eight groups below](#resource-groups), each with an SDK method for every operation listed for it, as [`api.md`](api.md) maps them, and its example |
| Discovery: the server's README links this SDK | yes | the `README.md` on `octoverse-id/octonomy`'s default branch links `https://github.com/octoverse-id/octonomy-php` ([#12](https://github.com/octoverse-id/octonomy-php/issues/12)) |
| Discovery: repository topics and homepage | yes | `gh repo view octoverse-id/octonomy-php --json repositoryTopics,homepageUrl` shows at least one topic and a homepage (#12) |
| Platform | macOS, Linux and WSL | the README says so where a reader installs, and says that Windows without WSL is not supported |

No telemetry ships in the client, so none of these comes from users' machines. An SDK that phones home
is a reason not to adopt it, and opt-in telemetry in a server-side library reports almost nothing.
`src/` makes only the requests its caller calls it for, each to the `base_url` the caller configured,
through the HTTP client it was given or the one it built. The one it builds follows a redirect the
server answers with, as Guzzle does by default. The measurements are external and periodic instead.

### Timing the first call

The clock starts at `composer require` in an empty directory and stops when the quickstart prints its
first tag. **Warm** means the Postgres and Octonomy images the dev server pins are already pulled;
**cold** means neither is. Nothing else differs between them: Composer's cache is left as it is. Both
readings come from PHP's `hrtime()`, a monotonic clock that a wall-clock correction cannot move. The
TTHW is printed in tenths of a second, rounded down, so it reads under two minutes exactly when the
run was.

The run boots a dev server of its own, under a random name no other run shares, so it never reuses a
running server and its teardown removes nothing but its own. It listens on `OCTONOMY_HARNESS_PORT`,
8090 unless you set another free port, and clears every other `OCTONOMY_HARNESS_*` variable it
inherits, so it boots the pinned images and keeps its env file under its own `vendor/`. It pins
Composer's manifest, `vendor/` and `vendor/bin` to its own directory, which no inherited variable
or global Composer config can then move, and names that directory as Composer's working directory,
so Composer never looks for a project in a parent directory.
Save the script as `tthw.sh` and pass the exact version measured: the release under check, such as
`bash tthw.sh 2.0.0` or `bash tthw.sh 1.0.1`, or before the first release `dev-main` (2.x) or
`dev-support/php7.4` (1.x). Run it as a script: pasted into an interactive shell, `set -e` would
close the shell on a failure.

```bash
set -euo pipefail
VERSION=${1:?usage: bash tthw.sh <version>}
port=${OCTONOMY_HARNESS_PORT:-8090}
for name in $(compgen -v OCTONOMY_HARNESS_); do unset "$name"; done
suffix=$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
[ ${#suffix} -eq 12 ] || { echo "could not read a random suffix" >&2; exit 1; }
export OCTONOMY_HARNESS_PORT=$port OCTONOMY_HARNESS_PREFIX="octonomy-tthw-$suffix"
export COMPOSER=composer.json COMPOSER_VENDOR_DIR=vendor COMPOSER_BIN_DIR=vendor/bin
now() { php -r 'echo hrtime(true);'; }    # nanoseconds, on a monotonic clock
mkdir tthw                # refuses a directory that already exists
cd ./tthw                 # ./ so that CDPATH cannot pick another tthw
start=$(now)
# --working-dir stops a global use-parent-dir from sending the require to a parent project
composer require --working-dir "$PWD" --no-interaction --quiet "octoverse-id/octonomy-php:$VERSION"
teardown() {
  vendor/bin/octonomy-dev-server down >/dev/null 2>&1 || true
  # down ignores Docker's errors, so look for what it should have removed
  if left=$(docker ps -aq --filter "name=$OCTONOMY_HARNESS_PREFIX") && [ -z "$left" ] &&
    left=$(docker network ls -q --filter "name=$OCTONOMY_HARNESS_PREFIX") && [ -z "$left" ]; then
    return
  fi
  echo "teardown failed: remove the containers and network named $OCTONOMY_HARNESS_PREFIX-*" >&2
}
trap teardown EXIT
vendor/bin/octonomy-dev-server run examples/quickstart.php | {
  IFS= read -r first
  end=$(now)
  ns=$(( end - start ))
  printf '%d.%d\n' $(( ns / 1000000000 )) $(( ns % 1000000000 / 100000000 )) > elapsed
  cat >/dev/null
  case $first in
    "merchant:acme "*"-> tag 'featured' created") ;;
    *) echo "not a sample: the quickstart printed: $first" >&2; exit 1 ;;
  esac
}
elapsed=$(cat elapsed)
echo "TTHW ${elapsed}s for octoverse-id/octonomy-php:$VERSION"
```

A run that fails anywhere, or whose quickstart does not start with a new tag, prints no TTHW. The
teardown runs on exit, after the TTHW line, so a teardown that fails leaves the sample valid. It
checks Docker for anything left under the run's name, and says what to remove if it finds any. Record each sample with the version, the operating system it
ran on (macOS, Linux or WSL), and whether it was warm or cold.

### The ten failures

These are the ten failures whose messages, before
[#17](https://github.com/octoverse-id/octonomy-php/issues/17), stated the problem and no fix. Each one
starts from a valid configuration (`base_url`, `token` and `tenant_id`) and changes one thing. The first
seven fail in `new Client(...)`. The last three fail in `$client->tags()->list()`:

1. no `token`
2. no `base_url`
3. no `tenant_id`
4. a `base_url` that is not an absolute URL: `octonomy.example.com`
5. an `http_client` that is not a PSR-18 client: a `\stdClass`
6. a string option given another type: a `user_agent` of `42`
7. a number option given another type: a `timeout` of `'soon'`
8. an HTTP client that fails to send: an `http_client` whose `sendRequest()` throws a PSR-18
   `NetworkExceptionInterface`, as a client that cannot reach the server does
9. a 2xx answer whose body is not JSON: an `http_client` that answers `200` with
   `Content-Type: text/html` and an HTML body
10. a non-2xx answer: an `http_client` that answers with the response captured in
    `resources/fixtures/v2/errors/forbidden.json`

### Resource groups

The vendored `openapi-v2.yaml` has 27 operations under `/api/v2`. Each one falls in exactly one of the
first seven groups, by the first segment of its path. The health probes, outside `/api`, are the
eighth:

| Group | Operations | Example |
| --- | --- | --- |
| Vocabularies | the five on `/vocabularies` and `/vocabularies/{id}` | [`vocabularies.php`](../examples/vocabularies.php) |
| Tags | the five on `/tags` and `/tags/{id}`, and `GET` on `/tags/{id}/aliases`, `/tags/{id}/resources` and `/tags/{id}/audit-logs` | [`tags.php`](../examples/tags.php) |
| Tag aliases | the five on `/tag-aliases` and `/tag-aliases/{id}` | [`aliases.php`](../examples/aliases.php) |
| Tag resolution | `GET /tag-resolution` | [`resolution.php`](../examples/resolution.php) |
| Tag assignments | `POST` and `DELETE` on `/tag-assignments`, and `POST` on `/tag-assignments/bulk-assign` and `/tag-assignments/bulk-remove` | [`assignments.php`](../examples/assignments.php) |
| Resource tags | `GET` and `POST` on `/resources/{type}/{id}/tags`, and `GET` on `/resources/{type}/{id}/audit-logs` | [`resource-tags.php`](../examples/resource-tags.php) |
| Audit logs | `GET /audit-logs` | [`audit-logs.php`](../examples/audit-logs.php) |
| Health | `GET /health/live` and `GET /health/ready` | [`health.php`](../examples/health.php) |

## Keeping the contract current

`docs/openapi.yaml` (v1) and `docs/openapi-v2.yaml` (v2) are vendored from the Octonomy server at the
release the harness pins, the same one the fixtures are captured from. Each is the server's file byte
for byte below a comment header that names the tag, the commit, and the file's sha256, and lists the
known divergences from what the server sends. Moving the harness pin therefore means re-vendoring both
specs in the same PR. To refresh them:

1. Copy each file from the tag, not from a working tree: `git -C <octonomy> show vX.Y.Z:docs/openapi.yaml`
   and `...:docs/openapi-v2.yaml`.
2. Keep each header, updating its tag, commit, and sha256 (`sha256sum` of the server's file).
3. Re-check every divergence in the note against the server source and every 2xx response in
   `resources/fixtures`, and add any new one. A divergence the server has fixed comes out of the
   note.
4. Name the tag in [versioning.md](versioning.md), and reconcile any model changes.

`VendoredSpecTest` fails if a spec's body no longer hashes to its header, if a spec's tag is not the
harness pin, if the specs name different commits, if `versioning.md` does not name the tag, if the
divergence note loses an item, or if shipped PHP (`src/`, `examples/`) names a spec. Those checks read
only this repository. `Integration\VendoredSpecMatchesServerTest` is the independent one: it compares
each body with what the pinned server serves at `/api/v1/schema/` and `/api/v2/schema/`.

Every one of those checks compares the repository with itself or with the pinned server, so none of
them can notice the server moving on. The drift gate below does, and its issue is usually how a
refresh starts.

## The contract drift gate

```bash
make contract-drift                           # the newest stable release
OCTONOMY_DRIFT_TAG=v3.2.2 make contract-drift # one release, the same report every time
make contract-drift-test                      # the gate's own tests (offline; part of make check)
```

Nothing in this repository noticed the server move from `1.0.0` to `3.1.0` and make `/api/v2`
primary, because nothing could (#31). `scripts/contract-drift.sh` resolves the newest stable release
of `octoverse-id/octonomy` (published, not a prerelease, tagged exactly `vX.Y.Z`, newest by version)
to its commit and its image digest, and then compares two things with the baseline:

- **Both specs**, fetched at that commit, against the vendored ones, structurally: paths and
  operations, parameters (keyed by `in` and name, so a reordered list is not a change), response
  statuses, request bodies, and component schemas property by property. Anything else that differs,
  `info.version` included, is reported too, and so is a file whose bytes changed but parse the same.
- **The fixtures**, re-captured by `scripts/capture-fixtures.php` against that image in a harness of
  its own (prefix `octonomy-php-drift`) and written to a temporary directory, against
  `resources/fixtures`, file by file and value by value. Neither spec models either response
  envelope, so a schema diff cannot see a runtime body change; this half can. A harness or a capture
  that stops on the server's answer, a status or a shape a conforming server would not return, exits
  3, and that is reported as a finding, with run-to-run details such as ids and ports replaced so the
  same failure reads the same every week. Any other failure of either is a failed run, never drift: a
  5xx among them, since it is the server failing to answer, like no answer at all.

A newer release is not drift by itself; what it changed is. One that changed only its version is
reported as such, so the baseline can move as a pin move. A baseline tag that now resolves to another
commit or image, or a newest release older than the baseline, is drift.

The specs are read as JSON converted by the release image's own PyYAML, the library that wrote them,
offline (`--network none`): PHP has no YAML reader, and the image is pulled for the capture anyway.
`scripts/contract-drift.php` does the comparing and writes the report; it reads plain files, which
is what lets `scripts/contract-drift-test.sh` prove each finding with a modified copy.

**The canary.** Before a run reports, it compares two copies of the release's own side, one with a
synthetic path added to its v2 spec and a synthetic field added to one captured response, and requires
the comparison to name both. Comparing the release with itself keeps the canary's findings apart from
real drift, however much of that there is. A gate that quietly stopped reading half its input would
otherwise stay green every week, indistinguishable from one that works.

**Harness tokens stay out.** What the harness, the capture and the release image print goes to the
work dir's `raw/`, which nothing prints, keeps or reads and which is removed at exit. Only a copy with
every harness token redacted, written whole or not at all, is printed, kept as an artifact or quoted
in a finding, and in GitHub Actions it is replayed with workflow commands stopped, so a response body
cannot pose as `::add-mask::` or `::error::`. A corpus whose `manifest.json` does not match its files
cannot be compared, rather than reading as a server change.

**In CI** (`contract-drift.yml`) it runs every Monday and on demand. Its outcomes stay apart:

| Outcome | Exit | The run | What else |
| --- | --- | --- | --- |
| No drift | 0 | green | the report in the job summary |
| Drift | 1 | green | an issue labelled `contract-drift`, titled for the baseline |
| Could not compare | 2 | red | nothing: a fetch, the harness, or the gate itself failed |

There is one open issue per baseline. A run whose report differs from every report on it (a newer
release, another finding) adds a comment, and a run with the same report adds nothing. The gate finds
the issue by its `contract-drift` label, which only triagers can set, and the first line of its body,
so keep the label on while the issue is open. Close the issue in the PR that moves the baseline. The job's token can write issues and read contents, nothing more.

A manual run takes a `tag` to check instead of the newest, and a `synthetic` change (`spec` or
`fixture`) that proves the report and the issue path end to end; that issue is titled `[synthetic]`
and says what it added. GitHub disables a scheduled workflow after 60 days without repository
activity, so a quiet Actions tab is no proof that the gate ran.

**The baseline never moves on its own.** Nothing in the gate writes into the repository. Move it in a
reviewed PR that re-vendors both specs ([above](#keeping-the-contract-current)), moves the harness
pin, re-captures with `make fixtures`, and names the tag in [versioning.md](versioning.md), with any
change the SDK has to follow in that PR or ahead of it.

`make contract-drift` runs the same script locally and prints the report. `run` takes a work dir that
is new or empty, outside the repository, and makes it itself. Make reports any failed recipe as its
own exit 2, drift included, so a caller that needs the three outcomes apart runs
`scripts/contract-drift.sh run <dir>` and reads its status. It needs Docker (with
buildx), curl, PHP and an authenticated `gh`, and leaves a harness you have running alone; set
`OCTONOMY_HARNESS_PORT` if port 8000 is taken.

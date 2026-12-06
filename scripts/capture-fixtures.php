<?php

declare(strict_types=1);

/**
 * Capture the response fixtures the unit suite replays, from a real Octonomy.
 *
 * Usage (normally through `make fixtures`, which boots a fresh harness first and
 * removes it afterwards):
 *
 *   php scripts/capture-fixtures.php [output-dir]
 *
 * It reads the credentials scripts/octonomy-harness.sh writes, drives every
 * resource group on /api/v1 and /api/v2, and writes one JSON file per exchange to
 * resources/fixtures/<api_version>/<group>/<operation>.json plus a
 * manifest.json naming the server image and each file's hash. The health probes,
 * which sit outside /api and call no api_version, go to
 * resources/fixtures/health/.
 *
 * WHY THIS EXISTS. Every unit test once replayed a body written by hand from the
 * OpenAPI spec, which omits both response envelopes, so the suite agreed with the
 * code instead of the server and stayed green through a bug that broke six of ten
 * methods (#6). Response bodies now come from here and nowhere else.
 *
 * Raw HTTP through PHP streams, never the SDK and never Guzzle: like the harness
 * seeding with curl, a defect in the code under test must not be able to shape the
 * fixtures meant to catch it. Every request asserts the status a conforming
 * server returns, so a changed contract stops the capture instead of being
 * recorded as the new truth.
 *
 * It WRITES (creates, updates, deactivates), so it must run against a harness
 * that is torn down afterwards: the integration suite reads exact row counts.
 * Last of all it STOPS THE HARNESS DATABASE, to capture /health/ready's 503, so
 * the harness serves nothing afterwards; `make fixtures` removes it.
 *
 * NORMALIZATION. A fresh database mints new ids and timestamps on every run, which
 * would turn a refresh into a diff of every line. Volatile values are replaced
 * with stable stand-ins of the same format, so a refresh shows only what the
 * server changed:
 *
 *   - each UUID becomes 00000000-0000-4000-8000-<n>, numbered by first appearance
 *   - each request id (req_<32 hex>) becomes req_<n>, numbered the same way
 *   - each ISO 8601 timestamp becomes 2026-01-01T00:00:00 plus <rank> seconds,
 *     ranked chronologically, keeping its fraction length and zone suffix
 *   - the harness base URL becomes http://127.0.0.1:8000, its default
 *
 * Everything else, including key order, null-versus-absent keys and {} versus
 * [], is what the server sent. The numbering is deterministic because every list
 * read here has a total order with no ties (the server breaks ties by id, which
 * is random, so a read that ties would reorder between runs).
 */

class CaptureFailed extends \RuntimeException {}

/**
 * The server answered, but not as a conforming one would: a status, a body or a
 * shape the contract does not allow. Exit 3 instead of 1, so scripts/contract-drift.sh,
 * which captures from a release nobody has vetted yet, can report it as drift
 * while a capture that failed for any other reason (no answer, a write that
 * failed) stays a failed run. `make fixtures` treats both alike.
 */
final class ContractMoved extends CaptureFailed {}

final class FixtureCapture
{
    /**
     * The identity fixtures must be captured with. Another tenant or application
     * name would be a diff on every line that says nothing about the server.
     */
    private const IDENTITY = [
        'OCTONOMY_TEST_TENANT_ID' => 'harness-tenant',
        'OCTONOMY_TEST_APPLICATION_ID' => 'harness-app',
        'OCTONOMY_TEST_NAMESPACE_TYPE' => 'merchant',
        'OCTONOMY_TEST_NAMESPACE_A_ID' => 'harness-merchant-a',
        'OCTONOMY_TEST_NAMESPACE_B_ID' => 'harness-merchant-b',
    ];

    private const CANONICAL_BASE_URL = 'http://127.0.0.1:8000';

    private const UUID = '/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/';

    /** Stand-ins are already stable; a literal like the not-found probe keeps its value. */
    private const UUID_STAND_IN_PREFIX = '00000000-0000-4000-8000-';

    private const REQUEST_ID = '/req_[0-9a-f]{32}/';

    private const TIMESTAMP = '/^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(\.\d+)?(Z|[+-]\d{2}:\d{2})$/';

    private const TIMESTAMP_BASE = '2026-01-01T00:00:00';

    /** An id no row has, for the 404 probe. */
    private const MISSING_ID = '00000000-0000-4000-8000-000000000000';

    /** A bearer token the server has never issued. */
    private const UNKNOWN_TOKEN = 'octo_not_a_real_token';

    /** @var list<array{name: string, request: array<string, mixed>, response: array<string, mixed>}> */
    private array $exchanges = [];

    private string $version = 'v1';

    /** The namespace requests go to by default: null is the global partition. */
    private ?string $namespace = null;

    /**
     * @param array<string, string> $env
     */
    private function __construct(private readonly array $env) {}

    /**
     * @param list<string> $argv
     */
    public static function main(array $argv): int
    {
        $output = $argv[1] ?? dirname(__DIR__) . '/resources/fixtures';
        try {
            $capture = new self(self::environment());
            $capture->captureV1();
            $capture->captureV2();
            $capture->captureHealth();
            $capture->write($output);
        } catch (CaptureFailed $e) {
            fwrite(STDERR, 'capture-fixtures: ' . $e->getMessage() . "\n");

            return $e instanceof ContractMoved ? 3 : 1;
        }

        return 0;
    }

    /**
     * Read and check the harness credentials.
     *
     * @return array<string, string>
     */
    private static function environment(): array
    {
        $env = [];
        $names = [
            'OCTONOMY_TEST_BASE_URL',
            'OCTONOMY_TEST_TOKEN',
            'OCTONOMY_TEST_NAMESPACE_A_TOKEN',
            'OCTONOMY_TEST_NAMESPACE_B_TOKEN',
            'OCTONOMY_TEST_SERVER_IMAGE',
            ...array_keys(self::IDENTITY),
        ];
        foreach ($names as $name) {
            $value = getenv($name);
            if ($value === false || $value === '') {
                throw new CaptureFailed("{$name} is empty: run `make fixtures`, or source the env file `make harness-up` writes");
            }
            $env[$name] = $value;
        }
        foreach (self::IDENTITY as $name => $expected) {
            if ($env[$name] !== $expected) {
                throw new CaptureFailed("{$name} is '{$env[$name]}', but fixtures are captured as '{$expected}' so a refresh diff shows only server changes");
            }
        }
        // A fixture set must name exactly one server build, and a tag can be re-pushed.
        if (preg_match('/^[^@\s]+:(\d+\.\d+\.\d+)@sha256:[0-9a-f]{64}$/', $env['OCTONOMY_TEST_SERVER_IMAGE']) !== 1) {
            throw new CaptureFailed("OCTONOMY_TEST_SERVER_IMAGE must be <image>:<version>@sha256:<digest>, got '{$env['OCTONOMY_TEST_SERVER_IMAGE']}'");
        }

        return $env;
    }

    // --- Scenarios ---------------------------------------------------------------

    /**
     * /api/v1 sees only the global partition, so every write lands there.
     */
    private function captureV1(): void
    {
        $this->version = 'v1';
        $this->namespace = null;

        $this->captureFlow(['tag' => 'red', 'type' => 'color', 'alias' => 'scarlet', 'other' => 'green']);

        // Forbidden, not merely filtered: an exact merchant grant reaches its own
        // partition and no other, and v1 can only ask for global.
        $this->call('errors/forbidden', 403, 'GET', 'tags', ['application_id' => $this->app()], null, ['credential' => 'merchant-a']);
        // The same grant without an application cannot stand in for a tenant-wide one.
        $this->call('errors/application-mismatch', 400, 'GET', 'tags', [], null, ['credential' => 'merchant-a']);
        $this->call('errors/namespace-not-supported', 400, 'GET', 'tags', [], null, ['namespace' => $this->env['OCTONOMY_TEST_NAMESPACE_A_ID']]);
    }

    /**
     * /api/v2 writes go to merchant A, so its rows carry a populated namespace pair;
     * the global and include_global reads put null pairs beside them.
     */
    private function captureV2(): void
    {
        $this->version = 'v2';
        $this->namespace = $this->env['OCTONOMY_TEST_NAMESPACE_A_ID'];

        $this->call('vocabularies/list-global', 200, 'GET', 'vocabularies', [], null, ['namespace' => null]);
        // Before the flow creates merchant A's "Labels": the global one v1 created
        // would tie with it on (name, slug), and the server breaks that tie by a
        // random id.
        $this->call('vocabularies/list-include-global', 200, 'GET', 'vocabularies', ['include_global' => 'true']);

        $created = $this->captureFlow(['tag' => 'sale', 'type' => 'label', 'alias' => 'promo', 'other' => 'red']);

        $this->call('errors/forbidden', 403, 'GET', 'tags', [], null, [
            'credential' => 'merchant-a',
            'namespace' => $this->env['OCTONOMY_TEST_NAMESPACE_B_ID'],
        ]);

        // The PATCH bodies below run last of all, each new one after the ones
        // before it, so every id, request id and timestamp captured earlier
        // keeps its stand-in.
        //
        // An explicit null clears a nullable field (#20): Featured loses its
        // description, parent and vocabulary, and Labels its description, and
        // the response shows each field after the clear.
        $this->call('tags/update-clear', 200, 'PATCH', "tags/{$created['featured']}", [], [
            'description' => null,
            'parent_id' => null,
            'vocabulary_id' => null,
        ]);
        $this->call('vocabularies/update-clear', 200, 'PATCH', "vocabularies/{$created['labels']}", [], [
            'description' => null,
        ]);
        // An empty JSON object (#46): a PATCH of {} changes nothing, and
        // "metadata": {} empties the stored object, which Featured and Labels
        // both still carry here.
        $this->call('tags/update-nothing', 200, 'PATCH', "tags/{$created['featured']}", [], new \stdClass());
        $this->call('tags/update-empty-metadata', 200, 'PATCH', "tags/{$created['featured']}", [], [
            'metadata' => new \stdClass(),
        ]);
        $this->call('vocabularies/update-empty-metadata', 200, 'PATCH', "vocabularies/{$created['labels']}", [], [
            'metadata' => new \stdClass(),
        ]);
        // Metadata an array cannot hold without losing its shape (#48): on
        // Featured a nested {} and a nested object keyed "0", "1" beside lists,
        // one of them holding an object; on Labels a top-level object keyed
        // "0", "1". Each response is what the server stored.
        $this->call('tags/update-nested-metadata', 200, 'PATCH', "tags/{$created['featured']}", [], [
            'metadata' => [
                'attrs' => new \stdClass(),
                'ids' => (object) ['a', 'b'],
                'ranks' => [2, 1],
                'rows' => [['k' => new \stdClass()]],
                'labels' => [],
            ],
        ]);
        $this->call('vocabularies/update-numeric-metadata', 200, 'PATCH', "vocabularies/{$created['labels']}", [], [
            'metadata' => (object) ['a', 'b'],
        ]);

        // The pages of a walk (#25), after everything above for the same
        // reason. Merchant A has four active tags by now. At limit 3 the walk
        // reads a full first page and a short last one, asked for at the offset
        // the first page ended on; a walk resumed at the end of the list reads
        // an empty page; and at the walk's own limit of 200 all four fit on
        // one page. A walk started at a negative offset gets the first page,
        // which says it starts at 0. Each asks with the limit and offset a
        // walk sends.
        $this->call('tags/walk-first', 200, 'GET', 'tags', ['limit' => '3', 'offset' => '0']);
        $this->call('tags/walk-last', 200, 'GET', 'tags', ['limit' => '3', 'offset' => '3']);
        $this->call('tags/walk-end', 200, 'GET', 'tags', ['limit' => '3', 'offset' => '4']);
        $this->call('tags/walk-limit-200', 200, 'GET', 'tags', ['limit' => '200', 'offset' => '0']);
        $this->call('tags/walk-negative-offset', 200, 'GET', 'tags', ['limit' => '3', 'offset' => '-1']);
    }

    /**
     * The health probes (#24): GET at the server's root, as a deploy script or
     * an orchestrator sends them, with no token, tenant or api_version.
     *
     * Last, because the not-ready answer needs the database gone: the harness
     * database is stopped, and /health/ready re-sent until it answers 503.
     * From server 3.2.2 the first probe after the stop does, since readiness
     * runs a query on every probe. The two minutes allowed are for older
     * servers, which the drift gate can capture too: through 3.2.1 the server
     * kept each database connection for 60 seconds (CONN_MAX_AGE) and checked
     * readiness by opening a cursor on it, which needs no round trip, so until
     * the connection a request was served on expired, the probe answered 200.
     */
    private function captureHealth(): void
    {
        $this->probe('health/live', 200, 'health/live');
        $this->probe('health/ready', 200, 'health/ready');

        $harness = escapeshellarg(__DIR__ . '/octonomy-harness.sh');
        exec("{$harness} stop-db 2>&1", $output, $code);
        if ($code !== 0) {
            throw new CaptureFailed('could not stop the harness database: ' . implode("\n", $output));
        }
        $this->probe('health/ready-unavailable', 503, 'health/ready', 120);
    }

    /**
     * Every resource group's create, get, list, update and delete, the bulk and
     * resolution shapes, and the error envelopes, in the current version and
     * partition.
     *
     * @param array{tag: string, type: string, alias: string, other: string} $seeded
     *        tag/type: a seeded tag with an alias; alias: that alias's slug;
     *        other: a second seeded tag in the same partition
     *
     * @return array{featured: string, labels: string} the ids of the tag and the
     *         vocabulary it created with every nullable field set
     */
    private function captureFlow(array $seeded): array
    {
        $app = $this->app();

        // Vocabularies.
        $this->call('vocabularies/list', 200, 'GET', 'vocabularies');
        $labels = $this->id($this->call('vocabularies/create', 201, 'POST', 'vocabularies', [], [
            'application_id' => $app,
            'name' => 'Labels',
            'slug' => 'labels',
            'description' => 'Merchandising labels',
            'metadata' => ['owner' => 'catalog'],
        ]));
        $this->call('vocabularies/get', 200, 'GET', "vocabularies/{$labels}");
        $this->call('vocabularies/update', 200, 'PATCH', "vocabularies/{$labels}", [], [
            'description' => 'Labels the merchandising team curates',
        ]);
        $retired = $this->id($this->call(null, 201, 'POST', 'vocabularies', [], [
            'application_id' => $app,
            'name' => 'Retired',
            'slug' => 'retired',
        ]));
        $this->call('vocabularies/delete', 204, 'DELETE', "vocabularies/{$retired}");

        // Tags. Featured sets every nullable field, so one row shows them all
        // populated; the seeded rows show them null (or, for parent_id and
        // vocabulary_id, absent).
        $tags = $this->call('tags/list', 200, 'GET', 'tags');
        $this->call('tags/list-empty', 200, 'GET', 'tags', ['slug' => 'no-such-tag']);
        $promotions = $this->id($this->call(null, 201, 'POST', 'tags', [], [
            'application_id' => $app,
            'name' => 'Promotions',
            'slug' => 'promotions',
            'type' => 'label',
            'vocabulary_id' => $labels,
        ]));
        $featured = $this->id($this->call('tags/create', 201, 'POST', 'tags', [], [
            'application_id' => $app,
            'name' => 'Featured',
            'slug' => 'featured',
            'type' => 'label',
            'description' => 'Hand-picked items',
            'parent_id' => $promotions,
            'vocabulary_id' => $labels,
            'metadata' => ['color' => 'red'],
        ]));
        $this->call('tags/list-page', 200, 'GET', 'tags', ['limit' => '1', 'offset' => '1']);
        $tag = $this->rowId($tags, $seeded['tag']);
        $other = $this->rowId($tags, $seeded['other']);

        // Assignments: a new one is 201, the same one again is 200.
        $assignment = [
            'application_id' => $app,
            'tag_id' => $featured,
            'resource_type' => 'product',
            'resource_id' => 'sku-003',
            'assigned_by' => 'octonomy-php-capture',
        ];
        $this->call('tag-assignments/create', 201, 'POST', 'tag-assignments', [], $assignment);
        $this->call('tag-assignments/create-existing', 200, 'POST', 'tag-assignments', [], $assignment);

        // Read and update Featured once it is in use, so usage_count is not 0.
        $this->call('tags/get', 200, 'GET', "tags/{$featured}");
        $this->call('tags/update', 200, 'PATCH', "tags/{$featured}", [], [
            'description' => 'Hand-picked by the merchandising team',
            'metadata' => ['color' => 'red', 'rank' => 1],
        ]);
        $this->call('tags/aliases', 200, 'GET', "tags/{$tag}/aliases");
        $this->call('tags/resources', 200, 'GET', "tags/{$tag}/resources");
        $this->call('tags/audit-logs', 200, 'GET', "tags/{$featured}/audit-logs");

        // Bulk: Featured is already on sku-003 (existing), the other tag and the
        // alias's tag are not (created).
        $this->call('tag-assignments/bulk-assign', 200, 'POST', 'tag-assignments/bulk-assign', [], [
            'application_id' => $app,
            'resource_type' => 'product',
            'resource_id' => 'sku-003',
            'tag_ids' => [$featured, $other],
            'alias_slugs' => [$seeded['alias']],
            'assigned_by' => 'octonomy-php-capture',
        ]);
        $this->call('tag-assignments/bulk-remove', 200, 'POST', 'tag-assignments/bulk-remove', [], [
            'application_id' => $app,
            'resource_type' => 'product',
            'resource_id' => 'sku-003',
            'tag_ids' => [$other],
        ]);
        $this->call('tag-assignments/delete', 204, 'DELETE', 'tag-assignments', [], [
            'application_id' => $app,
            'tag_id' => $featured,
            'resource_type' => 'product',
            'resource_id' => 'sku-003',
        ]);

        // Resources. sku-004 gets the other tag first, so the captured
        // replacement both creates and removes.
        $this->call('resources/tags', 200, 'GET', 'resources/product/sku-001/tags', ['application_id' => $app]);
        $replace = ['application_id' => $app, 'tag_ids' => [$other], 'assigned_by' => 'octonomy-php-capture'];
        $this->call(null, 200, 'POST', 'resources/product/sku-004/tags', [], $replace);
        $this->call('resources/replace', 200, 'POST', 'resources/product/sku-004/tags', [], ['tag_ids' => [$featured]] + $replace);
        $this->call('resources/audit-logs', 200, 'GET', 'resources/product/sku-004/audit-logs');

        // Aliases.
        $this->call('tag-aliases/list', 200, 'GET', 'tag-aliases');
        $staffPick = $this->id($this->call('tag-aliases/create', 201, 'POST', 'tag-aliases', [], [
            'application_id' => $app,
            'tag_id' => $featured,
            'name' => 'Staff Pick',
            'slug' => 'staff-pick',
            'metadata' => ['source' => 'editorial'],
        ]));
        $this->call('tag-aliases/get', 200, 'GET', "tag-aliases/{$staffPick}");
        $this->call('tag-aliases/update', 200, 'PATCH', "tag-aliases/{$staffPick}", [], ['name' => 'Staff Picks']);
        $this->call('tag-aliases/delete', 204, 'DELETE', "tag-aliases/{$staffPick}");

        // Resolution, by a tag's own slug and by an alias.
        $this->call('tag-resolution/tag', 200, 'GET', 'tag-resolution', ['slug' => $seeded['tag'], 'type' => $seeded['type']]);
        $this->call('tag-resolution/alias', 200, 'GET', 'tag-resolution', ['slug' => $seeded['alias']]);

        // Deletion is deactivation: the row stays, and can no longer be assigned.
        $discontinued = $this->id($this->call(null, 201, 'POST', 'tags', [], [
            'application_id' => $app,
            'name' => 'Discontinued',
            'slug' => 'discontinued',
            'type' => 'label',
        ]));
        $this->call('tags/delete', 204, 'DELETE', "tags/{$discontinued}");
        $this->call('errors/inactive-tag', 400, 'POST', 'tag-assignments', [], ['tag_id' => $discontinued] + $assignment);

        $this->call('audit-logs/list', 200, 'GET', 'audit-logs', ['limit' => '3']);

        // Error envelopes, one per code the SDK maps to an exception class.
        $this->call('errors/not-found', 404, 'GET', 'tags/' . self::MISSING_ID);
        $this->call('errors/conflict', 409, 'POST', 'tags', [], [
            'application_id' => $app,
            'name' => 'Featured',
            'slug' => 'featured',
            'type' => 'label',
        ]);
        $this->call('errors/validation-error', 400, 'POST', 'tags', [], [
            'application_id' => $app,
            'name' => '',
            'slug' => 'Not A Slug',
            'type' => 'label',
        ]);
        // 403, not 401: the server sends no WWW-Authenticate challenge, and DRF
        // downgrades an unauthenticated request without one to 403.
        $this->call('errors/authentication-required', 403, 'GET', 'tags', [], null, ['credential' => 'unknown']);
        $this->call('errors/tenant-mismatch', 400, 'GET', 'tags', [], null, ['tenant' => 'harness-other-tenant']);

        return ['featured' => $featured, 'labels' => $labels];
    }

    // --- HTTP ----------------------------------------------------------------------

    /**
     * Send one request, require the status a conforming server returns, and
     * return the decoded body (objects stay \stdClass, so {} and [] survive).
     *
     * With a $name the exchange becomes the fixture <version>/<name>. Without one
     * it is a setup step: its response is used but not kept.
     *
     * The server requires every namespaced request to name its application, so a
     * namespaced v2 request whose body does not carry application_id gets it in
     * the query.
     *
     * @param array<string, string> $query
     * @param array<string, mixed>|\stdClass|null $body \stdClass for an empty object, which an
     *                                                   empty array would encode as []
     * @param array{credential?: 'wildcard'|'merchant-a'|'unknown', tenant?: string, namespace?: string|null} $as
     */
    private function call(
        ?string $name,
        int $expect,
        string $method,
        string $path,
        array $query = [],
        array|\stdClass|null $body = null,
        array $as = [],
    ): mixed {
        $credential = $as['credential'] ?? 'wildcard';
        $namespace = array_key_exists('namespace', $as) ? $as['namespace'] : $this->namespace;
        if ($this->version === 'v2' && $namespace !== null && !(is_array($body) && isset($body['application_id'])) && !isset($query['application_id'])) {
            $query = ['application_id' => $this->app()] + $query;
        }

        $headers = ['X-Tenant-ID' => $as['tenant'] ?? $this->env['OCTONOMY_TEST_TENANT_ID']];
        if ($namespace !== null) {
            $headers['X-Namespace-Type'] = $this->env['OCTONOMY_TEST_NAMESPACE_TYPE'];
            $headers['X-Namespace-ID'] = $namespace;
        }
        $token = match ($credential) {
            'wildcard' => $this->env['OCTONOMY_TEST_TOKEN'],
            'merchant-a' => $this->env['OCTONOMY_TEST_NAMESPACE_A_TOKEN'],
            'unknown' => self::UNKNOWN_TOKEN,
        };

        $target = "/api/{$this->version}/{$path}";
        $url = rtrim($this->env['OCTONOMY_TEST_BASE_URL'], '/') . $target . ($query === [] ? '' : '?' . http_build_query($query));
        $json = $body === null ? null : self::encode($body);
        [$status, $responseHeaders, $raw] = $this->send($method, $url, ['Authorization' => "Bearer {$token}"] + $headers, $json);

        $label = "{$method} {$target}" . ($name === null ? '' : " ({$this->version}/{$name})");
        if ($status !== $expect) {
            throw self::unexpected($status, "{$label} returned HTTP {$status}, want {$expect}: {$raw}");
        }
        $decoded = $raw === '' ? null : self::decode($raw, $label);
        // A fixture records no body as null, so a body of JSON null would read as no body at all.
        if ($decoded === null && $raw !== '') {
            throw new ContractMoved("{$label} answered a body of JSON null, which a fixture could not tell from no body: {$raw}");
        }

        if ($name !== null) {
            $kept = [];
            foreach (['Content-Type', 'X-Request-ID'] as $header) {
                if (isset($responseHeaders[strtolower($header)])) {
                    $kept[$header] = $responseHeaders[strtolower($header)];
                }
            }
            $this->exchanges[] = [
                'name' => "{$this->version}/{$name}",
                'request' => [
                    'method' => $method,
                    'path' => $target,
                    'query' => (object) $query,
                    // Which token sent it, never the token itself.
                    'credential' => $credential,
                    'headers' => (object) $headers,
                    'body' => $json === null ? null : json_decode($json, false, 512, JSON_THROW_ON_ERROR),
                ],
                'response' => [
                    'status' => $status,
                    'headers' => (object) $kept,
                    'body' => $decoded,
                ],
            ];
        }

        return $decoded;
    }

    /**
     * Send GET to $path at the server's root with no credentials, and record
     * the exchange as $name. With $within, the probe is re-sent every two
     * seconds until it answers $expect or $within seconds pass, and the
     * response recorded is the one that answered $expect: a server can take a
     * while to reach the state a fixture shows.
     */
    private function probe(string $name, int $expect, string $path, int $within = 0): void
    {
        $target = "/{$path}";
        $url = rtrim($this->env['OCTONOMY_TEST_BASE_URL'], '/') . $target;
        $deadline = time() + $within;
        while (true) {
            [$status, $responseHeaders, $raw] = $this->send('GET', $url, [], null);
            if ($status === $expect) {
                break;
            }
            if (time() >= $deadline) {
                $after = $within > 0 ? " after {$within}s" : '';
                throw self::unexpected($status, "GET {$target} ({$name}) returned HTTP {$status}{$after}, want {$expect}: {$raw}");
            }
            sleep(2);
        }
        $decoded = self::decode($raw, "GET {$target} ({$name})");

        $kept = [];
        foreach (['Content-Type', 'X-Request-ID'] as $header) {
            if (isset($responseHeaders[strtolower($header)])) {
                $kept[$header] = $responseHeaders[strtolower($header)];
            }
        }
        $this->exchanges[] = [
            'name' => $name,
            'request' => [
                'method' => 'GET',
                'path' => $target,
                'query' => new \stdClass(),
                // A probe is unauthenticated: no token is sent.
                'credential' => 'none',
                'headers' => new \stdClass(),
                'body' => null,
            ],
            'response' => [
                'status' => $status,
                'headers' => (object) $kept,
                'body' => $decoded,
            ],
        ];
    }

    /**
     * @param array<string, string> $headers
     *
     * @return array{int, array<string, string>, string} status, lower-cased headers, raw body
     */
    private function send(string $method, string $url, array $headers, ?string $json): array
    {
        if ($json !== null) {
            $headers['Content-Type'] = 'application/json';
        }
        $lines = [];
        foreach ($headers as $header => $value) {
            $lines[] = "{$header}: {$value}";
        }
        $context = stream_context_create(['http' => [
            'method' => $method,
            'header' => implode("\r\n", $lines),
            'content' => $json ?? '',
            // Read the body of a 4xx instead of failing: the error envelopes are fixtures too.
            'ignore_errors' => true,
            'follow_location' => 0,
            'timeout' => 30,
            // HTTP/1.0, which PHP sends by default and is pinned here because send() relies on it: a
            // server cannot answer a 1.0 request in chunks, so each body is framed by its
            // Content-Length (Django's CommonMiddleware sets one), which send() then checks.
            'protocol_version' => 1.0,
        ]]);

        $stream = @fopen($url, 'r', false, $context);
        if ($stream === false) {
            throw new CaptureFailed("{$method} {$url} got no response; is the harness up?");
        }
        $raw = stream_get_contents($stream);
        $meta = stream_get_meta_data($stream);
        fclose($stream);
        // A response cut short is the connection failing, not the server answering: its partial
        // body must never be read as one the server chose to send (ContractMoved).
        if ($raw === false || $meta['timed_out'] || !$meta['eof']) {
            throw new CaptureFailed("{$method} {$url} did not deliver its whole response (timed out or cut off); is the harness up?");
        }

        /** @var list<string> $lines */
        $lines = $meta['wrapper_data'] ?? [];
        $status = 0;
        $responseHeaders = [];
        foreach ($lines as $line) {
            if (preg_match('#^HTTP/\S+\s+(\d{3})#', $line, $match) === 1) {
                $status = (int) $match[1];
                $responseHeaders = [];
            } elseif (str_contains($line, ':')) {
                [$header, $value] = explode(':', $line, 2);
                $responseHeaders[strtolower(trim($header))] = trim($value);
            }
        }
        if ($status === 0) {
            throw new CaptureFailed("{$method} {$url} answered without an HTTP status line; is the harness up?");
        }
        // Without a length, a body cut short by the connection reads like a whole one, so it cannot be
        // trusted as the server's answer: a failed capture, never drift. 204 and 304 carry no body.
        $length = $responseHeaders['content-length'] ?? null;
        if ($length === null && !($raw === '' && in_array($status, [204, 304], true))) {
            throw new CaptureFailed("{$method} {$url} answered HTTP {$status} without a Content-Length, so a whole body cannot be told from a cut one");
        }
        if ($length !== null && $length !== (string) strlen($raw)) {
            throw new CaptureFailed("{$method} {$url} announced {$length} bytes and delivered " . strlen($raw) . '; the connection was cut');
        }

        return [$status, $responseHeaders, $raw];
    }

    private function app(): string
    {
        return $this->env['OCTONOMY_TEST_APPLICATION_ID'];
    }

    /**
     * The id of the single resource a response wraps.
     */
    private function id(mixed $body): string
    {
        $id = $body instanceof \stdClass && $body->data instanceof \stdClass ? ($body->data->id ?? null) : null;
        if (!is_string($id)) {
            throw new ContractMoved('expected a {"data":{"id":...}} body, got ' . self::encode($body));
        }

        return $id;
    }

    /**
     * The id of the row with this slug in a list response.
     */
    private function rowId(mixed $body, string $slug): string
    {
        $rows = $body instanceof \stdClass && is_array($body->data ?? null) ? $body->data : [];
        foreach ($rows as $row) {
            if ($row instanceof \stdClass && ($row->slug ?? null) === $slug && is_string($row->id ?? null)) {
                return $row->id;
            }
        }
        throw new ContractMoved("the seeded corpus has no {$slug} row in {$this->version}: " . self::encode($body));
    }

    // --- Normalization and output ----------------------------------------------------

    private function write(string $output): void
    {
        $exchanges = $this->normalize($this->exchanges);

        $encoded = [];
        foreach ($exchanges as $exchange) {
            $file = "{$exchange['name']}.json";
            if (isset($encoded[$file])) {
                throw new CaptureFailed("two exchanges are both named {$exchange['name']}");
            }
            $encoded[$file] = self::encode(['request' => $exchange['request'], 'response' => $exchange['response']], true) . "\n";
        }
        ksort($encoded);

        // The tokens are never written, but a server that echoed one back would
        // put it in a body; refuse rather than commit a credential. That is the
        // server's answer moving, and the message names only the variable.
        foreach ($encoded as $file => $contents) {
            foreach (['OCTONOMY_TEST_TOKEN', 'OCTONOMY_TEST_NAMESPACE_A_TOKEN', 'OCTONOMY_TEST_NAMESPACE_B_TOKEN'] as $secret) {
                if (str_contains($contents, $this->env[$secret])) {
                    throw new ContractMoved("{$file} contains the value of {$secret}; nothing was written");
                }
            }
        }

        $image = $this->env['OCTONOMY_TEST_SERVER_IMAGE'];
        preg_match('/:(\d+\.\d+\.\d+)@/', $image, $version);
        $manifest = [
            'server' => ['version' => $version[1] ?? '', 'image' => $image],
            'generator' => 'scripts/capture-fixtures.php',
            'fixtures' => array_map(static fn(string $contents): string => 'sha256:' . hash('sha256', $contents), $encoded),
        ];

        // Build the new corpus as a sibling directory, then swap whole
        // directories, so the corpus is never part one capture and part another.
        // The swap is two renames, not one atomic step (PHP has no renameat2
        // exchange): an interrupt between them leaves the old corpus intact at
        // .previous, and the next run puts it back before doing anything else.
        $output = rtrim($output, '/');
        $staging = "{$output}.staging";
        $previous = "{$output}.previous";
        if (is_dir($previous)) {
            if (is_dir($output)) {
                self::remove($previous);
            } elseif (!rename($previous, $output)) {
                throw new CaptureFailed("an earlier capture was interrupted mid-swap and {$previous} could not be moved back to {$output}");
            }
        }
        self::remove($staging);
        foreach ($encoded + ['manifest.json' => self::encode($manifest, true) . "\n"] as $file => $contents) {
            $path = "{$staging}/{$file}";
            if (!is_dir(dirname($path)) && !mkdir(dirname($path), 0o777, true)) {
                throw new CaptureFailed('could not create ' . dirname($path));
            }
            if (file_put_contents($path, $contents) === false) {
                throw new CaptureFailed("could not write {$path}");
            }
        }
        if (is_dir($output) && !rename($output, $previous)) {
            self::remove($staging);
            throw new CaptureFailed("could not move the current corpus aside to {$previous}; it is unchanged");
        }
        if (!rename($staging, $output)) {
            if (is_dir($previous)) {
                rename($previous, $output);
            }
            throw new CaptureFailed("could not move the new corpus into {$output}; the previous one was put back");
        }
        self::remove($previous);

        fwrite(STDERR, sprintf("capture-fixtures: wrote %d fixtures from %s to %s\n", count($encoded), $image, $output));
    }

    /**
     * Replace the volatile values described in the file header.
     *
     * @param list<array{name: string, request: array<string, mixed>, response: array<string, mixed>}> $exchanges
     *
     * @return list<array{name: string, request: mixed, response: mixed}>
     */
    private function normalize(array $exchanges): array
    {
        $uuids = [];
        $requestIds = [];
        $instants = [];
        foreach ($exchanges as $exchange) {
            self::eachString([$exchange['request'], $exchange['response']], static function (string $value) use (&$uuids, &$requestIds, &$instants): void {
                if (preg_match(self::TIMESTAMP, $value) === 1) {
                    $instants[self::instant($value)] = true;

                    return;
                }
                preg_match_all(self::UUID, $value, $found);
                foreach ($found[0] as $uuid) {
                    if (!str_starts_with($uuid, self::UUID_STAND_IN_PREFIX) && !isset($uuids[$uuid])) {
                        $uuids[$uuid] = self::UUID_STAND_IN_PREFIX . sprintf('%012x', count($uuids) + 1);
                    }
                }
                preg_match_all(self::REQUEST_ID, $value, $found);
                foreach ($found[0] as $requestId) {
                    $requestIds[$requestId] ??= sprintf('req_%032x', count($requestIds) + 1);
                }
            });
        }

        // Ranked chronologically, not by first appearance, so a later event keeps
        // a later stand-in and created_at <= updated_at survives.
        ksort($instants, SORT_STRING);
        $rank = array_flip(array_keys($instants));
        $base = new \DateTimeImmutable(self::TIMESTAMP_BASE, new \DateTimeZone('UTC'));
        $baseUrl = rtrim($this->env['OCTONOMY_TEST_BASE_URL'], '/');

        $replace = static function (string $value) use ($uuids, $requestIds, $rank, $base, $baseUrl): string {
            if (preg_match(self::TIMESTAMP, $value, $parts) === 1) {
                $standIn = $base->modify('+' . $rank[self::instant($value)] . ' seconds')->format('Y-m-d\TH:i:s');
                $fraction = $parts[2] === '' ? '' : '.' . str_repeat('0', strlen($parts[2]) - 1);

                return $standIn . $fraction . $parts[3];
            }
            $value = strtr($value, $uuids);
            $value = strtr($value, $requestIds);

            return str_replace($baseUrl, self::CANONICAL_BASE_URL, $value);
        };

        $normalized = [];
        foreach ($exchanges as $exchange) {
            $normalized[] = [
                'name' => $exchange['name'],
                'request' => self::mapStrings($exchange['request'], $replace),
                'response' => self::mapStrings($exchange['response'], $replace),
            ];
        }

        return $normalized;
    }

    /**
     * A timestamp as a sortable UTC instant with microseconds. Every timestamp
     * the server emits is UTC; any other offset would need its stand-in shifted,
     * so it is refused instead.
     */
    private static function instant(string $timestamp): string
    {
        if (!str_ends_with($timestamp, 'Z') && !str_ends_with($timestamp, '+00:00')) {
            throw new ContractMoved("timestamp {$timestamp} is not UTC");
        }

        // A UTC suffix on a date that does not exist is still the server's answer. Month 31 throws,
        // but February 31 only warns and rolls into March, which would compare clean, so a warning
        // is refused too.
        try {
            $instant = new \DateTimeImmutable($timestamp);
        } catch (\Exception $e) {
            throw new ContractMoved("timestamp {$timestamp} is not a date ({$e->getMessage()})");
        }
        $errors = \DateTimeImmutable::getLastErrors();
        if ($errors !== false && ($errors['warning_count'] > 0 || $errors['error_count'] > 0)) {
            throw new ContractMoved("timestamp {$timestamp} is not a date (" . implode('; ', [...$errors['warnings'], ...$errors['errors']]) . ')');
        }

        return $instant->format('Y-m-d\TH:i:s.u');
    }

    /**
     * Call $visit on every string value, depth first in key order.
     *
     * @param callable(string): void $visit
     */
    private static function eachString(mixed $value, callable $visit): void
    {
        if (is_string($value)) {
            $visit($value);
        } elseif (is_array($value) || $value instanceof \stdClass) {
            foreach ((array) $value as $item) {
                self::eachString($item, $visit);
            }
        }
    }

    /**
     * Rebuild $value with every string passed through $map, keeping objects as
     * objects and lists as lists.
     *
     * @param callable(string): string $map
     */
    private static function mapStrings(mixed $value, callable $map): mixed
    {
        if (is_string($value)) {
            return $map($value);
        }
        if ($value instanceof \stdClass) {
            $out = new \stdClass();
            foreach (get_object_vars($value) as $key => $item) {
                $out->{$key} = self::mapStrings($item, $map);
            }

            return $out;
        }
        if (is_array($value)) {
            return array_map(static fn(mixed $item): mixed => self::mapStrings($item, $map), $value);
        }

        return $value;
    }

    /**
     * A status other than the one expected. A 5xx is the server failing to answer (its database
     * gone, a crash), which says nothing about the contract, so it is a failed capture like no
     * answer at all; any other status is the server answering off contract.
     */
    private static function unexpected(int $status, string $message): CaptureFailed
    {
        return $status >= 500 ? new CaptureFailed($message) : new ContractMoved($message);
    }

    /**
     * A response body, objects kept as objects. An integer beyond PHP_INT_MAX
     * would come back a float, losing digits, or with JSON_BIGINT_AS_STRING a
     * string, which a fixture would then record as a string the server never
     * sent; a number beyond a float's range comes back infinite, which JSON
     * cannot write at all. Neither is the wire, so such a body is refused: no
     * field in the contract holds one, and the SDK could not hold it either.
     */
    private static function decode(string $raw, string $label): mixed
    {
        try {
            $decoded = json_decode($raw, false, 512, JSON_THROW_ON_ERROR | JSON_BIGINT_AS_STRING);
            $lossy = json_decode($raw, false, 512, JSON_THROW_ON_ERROR);
        } catch (\JsonException $e) {
            throw new ContractMoved("{$label} returned a body that is not JSON ({$e->getMessage()}): {$raw}");
        }
        if (self::unwritable($decoded, $lossy)) {
            throw new ContractMoved("{$label} returned a number a fixture cannot keep as one (beyond PHP_INT_MAX, or a float's range): {$raw}");
        }

        return $decoded;
    }

    /**
     * Whether a body holds a number decode() refuses, read without encoding it
     * (which would throw on the very value it looks for). $exact is the body
     * decoded with JSON_BIGINT_AS_STRING and $lossy without, so a string in one
     * where the other holds a number is an integer beyond PHP_INT_MAX.
     */
    private static function unwritable(mixed $exact, mixed $lossy): bool
    {
        if (is_float($exact)) {
            return !is_finite($exact);
        }
        if (is_string($exact)) {
            return !is_string($lossy);
        }
        if (is_array($exact) || $exact instanceof \stdClass) {
            $lossy = (array) $lossy;
            foreach ((array) $exact as $key => $value) {
                if (self::unwritable($value, $lossy[$key] ?? null)) {
                    return true;
                }
            }
        }

        return false;
    }

    private static function encode(mixed $value, bool $pretty = false): string
    {
        $flags = JSON_THROW_ON_ERROR | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_PRESERVE_ZERO_FRACTION;

        return json_encode($value, $pretty ? $flags | JSON_PRETTY_PRINT : $flags);
    }

    private static function remove(string $path): void
    {
        if (is_file($path)) {
            unlink($path);

            return;
        }
        if (!is_dir($path)) {
            return;
        }
        $entries = scandir($path);
        foreach ($entries === false ? [] : $entries as $entry) {
            if ($entry !== '.' && $entry !== '..') {
                self::remove("{$path}/{$entry}");
            }
        }
        rmdir($path);
    }
}

exit(FixtureCapture::main($argv));

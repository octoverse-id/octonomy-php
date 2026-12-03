<?php

declare(strict_types=1);

/**
 * The comparison half of the contract drift gate (#31).
 *
 * Usage (normally through scripts/contract-drift.sh, which fetches, converts and captures):
 *
 *   php scripts/contract-drift.php newest-release < releases.jsonl
 *   php scripts/contract-drift.php baseline <repo-root> <dir>
 *   php scripts/contract-drift.php compare <baseline-dir> <upstream-dir>
 *
 * WHY THIS EXISTS. Nothing in this repository noticed the server move from 1.0.0 to 3.1.0 and make
 * /api/v2 primary, because no mechanism existed to notice. This one compares the newest stable
 * server release with the baseline the SDK is written against, on two fronts:
 *
 *   - the two OpenAPI specs, structurally: paths and operations, parameters (keyed by `in` and name,
 *     so a reorder is not a change), response statuses, request bodies and component schemas
 *   - the fixture corpus, re-captured from that release, file by file and value by value
 *
 * The specs alone would not do: neither models either response envelope, so a schema diff is blind
 * to exactly the defect that started epic #4. The re-capture is what sees a runtime body change.
 *
 * It reads plain files and never the network, so scripts/contract-drift-test.sh can prove each
 * finding with a synthetic copy. Each directory compare() reads holds:
 *
 *   source.json                     {"tag", "commit", "image"}, and "synthetic" on a dry run
 *   openapi.yaml, openapi-v2.yaml   the server's files, byte for byte
 *   openapi.json, openapi-v2.json   the same, converted by the PyYAML that wrote them
 *   fixtures/                       a captured corpus; the upstream side may hold
 *   capture-error.txt               instead, when the capture stopped
 *
 * Exit codes: 0 no drift, 1 drift (the report on stdout says what moved), 2 the comparison could not
 * be made. The third is separate because a gate that could not read its inputs must never be taken
 * for a gate that found nothing.
 */

final class CannotCompare extends \RuntimeException {}

final class ContractDrift
{
    private const SPECS = [
        'openapi' => '/api/v1 spec (`docs/openapi.yaml`)',
        'openapi-v2' => '/api/v2 spec (`docs/openapi-v2.yaml`)',
    ];

    /** The order a section's findings are listed in. */
    private const CATEGORIES = ['Release', 'Paths', 'Parameters', 'Statuses', 'Request bodies', 'Schemas', 'Other'];

    private const METHODS = ['get', 'put', 'post', 'delete', 'options', 'head', 'patch', 'trace'];

    private const SEMVER_TAG = '/^v(\d+)\.(\d+)\.(\d+)$/';


    private const IMAGE = '/^[^@\s]+:(\d+\.\d+\.\d+)@sha256:[0-9a-f]{64}$/';

    /** Findings past these are counted, not listed: an issue body holds 65,536 characters. */
    private const MAX_PER_SECTION = 60;

    private const MAX_PER_FILE = 20;

    private const MAX_VALUE = 120;

    /**
     * @param list<string> $argv
     */
    public static function main(array $argv): int
    {
        try {
            switch ($argv[1] ?? '') {
                case 'newest-release':
                    self::out(self::newestRelease((string) stream_get_contents(STDIN)) . "\n");

                    return 0;
                case 'baseline':
                    self::baseline(self::arg($argv, 2), self::arg($argv, 3));

                    return 0;
                case 'compare':
                    [$report, $drift] = self::compare(self::arg($argv, 2), self::arg($argv, 3));
                    self::out($report);

                    return $drift ? 1 : 0;
                default:
                    throw new CannotCompare('usage: contract-drift.php newest-release | baseline <repo-root> <dir> | compare <baseline-dir> <upstream-dir>');
            }
        } catch (CannotCompare $e) {
            fwrite(STDERR, 'contract-drift: ' . $e->getMessage() . "\n");

            return 2;
        }
    }

    /**
     * All of $text to stdout, or CannotCompare: a verdict must never stand beside a report that was
     * only partly written (a full disk, a closed pipe).
     */
    private static function out(string $text): void
    {
        // Silenced: on a full disk PHP's notice would go to stdout too, and fail the same way.
        if (@fwrite(STDOUT, $text) !== strlen($text) || !@fflush(STDOUT)) {
            throw new CannotCompare('could not write the whole report to stdout');
        }
    }

    /**
     * @param list<string> $argv
     */
    private static function arg(array $argv, int $index): string
    {
        if (!isset($argv[$index]) || $argv[$index] === '') {
            throw new CannotCompare("missing argument {$index}; run without arguments for usage");
        }

        return $argv[$index];
    }

    // --- Which release ------------------------------------------------------------------

    /**
     * The newest stable release among `{"tag_name", "draft", "prerelease"}` objects, one per line, as
     * `gh api --paginate .../releases --jq '.[] | {tag_name, draft, prerelease}'` prints them.
     *
     * Stable means published (not a draft), not marked a prerelease, and tagged exactly vX.Y.Z: the
     * server's image workflow publishes only such tags. Newest is by version, never by date, so a
     * backport released after a newer line cannot win.
     */
    private static function newestRelease(string $lines): string
    {
        $newest = null;
        // One JSON object a line. Split on the newline alone: a byte-wise \R would also split inside
        // a UTF-8 character whose bytes include 0x85, and break a line apart.
        foreach (explode("\n", $lines) as $line) {
            if (trim($line) === '') {
                continue;
            }
            $release = self::decode($line, 'a release line');
            if (!$release instanceof \stdClass || !is_string($release->tag_name ?? null)) {
                throw new CannotCompare("a release line has no tag_name: {$line}");
            }
            if (($release->draft ?? null) !== false || ($release->prerelease ?? null) !== false) {
                continue;
            }
            if (preg_match(self::SEMVER_TAG, $release->tag_name) !== 1) {
                continue;
            }
            if ($newest === null || version_compare(substr($release->tag_name, 1), substr($newest, 1), '>')) {
                $newest = $release->tag_name;
            }
        }
        if ($newest === null) {
            throw new CannotCompare('no stable vX.Y.Z release found, so there is nothing to compare against');
        }

        return $newest;
    }

    // --- The baseline -------------------------------------------------------------------

    /**
     * Lay out the vendored baseline the way compare() reads it: the release both spec headers name,
     * the image the corpus was captured from, each spec's body without its header, and a link to
     * resources/fixtures.
     */
    private static function baseline(string $root, string $dir): void
    {
        $root = rtrim($root, '/');
        $named = [];
        foreach (array_keys(self::SPECS) as $name) {
            // Split and read the header exactly as tests/Fixture/VendoredSpec.php does, which
            // VendoredSpecTest holds to the server's file: the comment block is the header, and
            // everything below it is the server's bytes.
            if (preg_match('/\A((?:#[^\n]*\n)+)(.*)\z/s', self::read("{$root}/docs/{$name}.yaml"), $spec) !== 1) {
                throw new CannotCompare("docs/{$name}.yaml has no comment header");
            }
            [, $header, $body] = $spec;
            if (preg_match('/at tag (v\d+\.\d+\.\d+)/', $header, $tag) !== 1
                || preg_match('/\(commit ([0-9a-f]{40})\)/', $header, $commit) !== 1) {
                throw new CannotCompare("docs/{$name}.yaml's header names no server tag and commit");
            }
            if (preg_match('/\b([0-9a-f]{64})\b/', $header, $sum) !== 1 || hash('sha256', $body) !== $sum[1]) {
                throw new CannotCompare("docs/{$name}.yaml's body does not hash to the sha256 its header records");
            }
            $named[$name] = [$tag[1], $commit[1]];
            self::write("{$dir}/{$name}.yaml", $body);
        }
        if (count(array_unique(array_map('serialize', $named))) !== 1) {
            throw new CannotCompare('docs/openapi.yaml and docs/openapi-v2.yaml name different releases; re-vendor both from one tag');
        }
        [$tag, $commit] = $named['openapi'];

        $manifest = self::decode(self::read("{$root}/resources/fixtures/manifest.json"), 'resources/fixtures/manifest.json');
        $server = $manifest instanceof \stdClass ? $manifest->server ?? null : null;
        $image = $server instanceof \stdClass ? $server->image ?? null : null;
        if (!is_string($image) || preg_match(self::IMAGE, $image, $version) !== 1) {
            throw new CannotCompare('resources/fixtures/manifest.json names no <image>:<version>@sha256:<digest> server image');
        }
        if ("v{$version[1]}" !== $tag) {
            throw new CannotCompare("the specs are vendored from {$tag} but the fixtures were captured from {$version[1]}");
        }

        // `vendored` marks the one side whose specs are known to hold paths; see spec().
        self::write("{$dir}/source.json", self::encode(['tag' => $tag, 'commit' => $commit, 'image' => $image, 'vendored' => true]) . "\n");
        if (!is_link("{$dir}/fixtures") && !symlink("{$root}/resources/fixtures", "{$dir}/fixtures")) {
            throw new CannotCompare("could not link {$dir}/fixtures to resources/fixtures");
        }
    }

    // --- The comparison -----------------------------------------------------------------

    /**
     * @return array{0: string, 1: bool} the report, and whether anything moved
     */
    private static function compare(string $baselineDir, string $upstreamDir): array
    {
        $baseline = self::source($baselineDir);
        $upstream = self::source($upstreamDir);

        /** @var array<string, array<string, list<string>>> $sections */
        $sections = [];
        $release = self::releaseFindings($baseline, $upstream);
        if ($release !== []) {
            $sections['Server release'] = ['Release' => $release];
        }
        $versionOnly = true;
        foreach (self::SPECS as $name => $title) {
            $findings = self::specFindings($baselineDir, $upstreamDir, $name, $baseline['vendored']);
            if ($findings !== []) {
                $sections[$title] = $findings;
                $versionOnly = $versionOnly && array_keys($findings) === ['Release'];
            }
        }
        $fixtures = self::fixtureFindings($baselineDir, $upstreamDir);
        if ($fixtures !== []) {
            $sections['Fixtures re-captured from the release'] = ['Other' => $fixtures];
            $versionOnly = false;
        }
        $versionOnly = $versionOnly && $release === [] && $sections !== [];

        return [self::report($baseline, $upstream, $sections, $versionOnly), $sections !== []];
    }

    /**
     * @return array{tag: string, commit: string, image: string, synthetic: string, vendored: bool}
     */
    private static function source(string $dir): array
    {
        $source = self::decode(self::read("{$dir}/source.json"), "{$dir}/source.json");
        if (!$source instanceof \stdClass) {
            throw new CannotCompare("{$dir}/source.json is not an object");
        }
        $fields = [];
        foreach (['tag', 'commit', 'image'] as $field) {
            $value = $source->{$field} ?? null;
            if (!is_string($value) || $value === '') {
                throw new CannotCompare("{$dir}/source.json has no {$field}");
            }
            $fields[$field] = $value;
        }
        $synthetic = $source->synthetic ?? '';

        return $fields + ['synthetic' => is_string($synthetic) ? $synthetic : '', 'vendored' => ($source->vendored ?? false) === true];
    }

    /**
     * A newer release is not drift by itself: what it changed shows up in the specs and fixtures. A
     * tag that moved, or a release older than the baseline, is.
     *
     * @param array{tag: string, commit: string, image: string, synthetic: string, vendored: bool} $baseline
     * @param array{tag: string, commit: string, image: string, synthetic: string, vendored: bool} $upstream
     *
     * @return list<string>
     */
    private static function releaseFindings(array $baseline, array $upstream): array
    {
        $findings = [];
        $order = version_compare(ltrim($upstream['tag'], 'v'), ltrim($baseline['tag'], 'v'));
        if ($order < 0) {
            $findings[] = 'The newest stable release, ' . self::code($upstream['tag']) . ', is older than the baseline, '
                . self::code($baseline['tag']) . ': was the baseline release withdrawn or demoted to a prerelease?';
        }
        if ($order === 0 && $upstream['commit'] !== $baseline['commit']) {
            $findings[] = 'Tag ' . self::code($baseline['tag']) . ' now points at commit ' . self::code($upstream['commit'])
                . ', not ' . self::code($baseline['commit']) . ', the commit the specs were vendored from.';
        }
        if ($order === 0 && $upstream['image'] !== $baseline['image']) {
            $findings[] = 'Release ' . self::code($baseline['tag']) . ' now resolves to image ' . self::code($upstream['image'])
                . ', not ' . self::code($baseline['image']) . ', the image the fixtures were captured from.';
        }

        return $findings;
    }

    /**
     * @return array<string, list<string>> findings by category
     */
    private static function specFindings(string $baselineDir, string $upstreamDir, string $name, bool $vendored): array
    {
        $before = self::spec("{$baselineDir}/{$name}.json", $vendored);
        $after = self::spec("{$upstreamDir}/{$name}.json", false);

        $findings = [];
        foreach (self::diff($before, $after, [], false) as $change) {
            [$category, $line] = self::specFinding($change);
            $findings[$category][] = $line;
        }
        if ($findings === [] && self::read("{$baselineDir}/{$name}.yaml") !== self::read("{$upstreamDir}/{$name}.yaml")) {
            $findings['Other'][] = "The file's bytes changed but it parses to the same document (formatting or comments).";
        }

        $ordered = [];
        foreach (self::CATEGORIES as $category) {
            if (isset($findings[$category])) {
                $ordered[$category] = $findings[$category];
            }
        }

        return $ordered;
    }

    /**
     * A converted spec. A vendored one must hold paths, since the vendored specs do: a conversion that
     * produced none would compare clean against another that did the same. Any other may hold none,
     * since a release can remove every path of an api_version, and against the vendored baseline
     * that reads as each one removed; the canary compares two copies of such a release.
     */
    private static function spec(string $path, bool $vendored): \stdClass
    {
        $spec = self::decode(self::read($path), $path);
        $paths = $spec instanceof \stdClass ? $spec->paths ?? null : null;
        if (!$spec instanceof \stdClass || !is_string($spec->openapi ?? null) || !$paths instanceof \stdClass) {
            throw new CannotCompare("{$path} is not an OpenAPI document with a paths object");
        }
        if ($vendored && get_object_vars($paths) === []) {
            throw new CannotCompare("{$path} has no paths, so a conversion that produced nothing would compare clean");
        }

        return $spec;
    }

    /**
     * @param array{path: list<string>, kind: string, before: mixed, after: mixed} $change
     *
     * @return array{0: string, 1: string}
     */
    private static function specFinding(array $change): array
    {
        $path = $change['path'];
        if ($path === ['info', 'version']) {
            return ['Release', self::change('`info.version`', $change)];
        }
        if (($path[0] ?? '') === 'components' && ($path[1] ?? '') === 'schemas' && isset($path[2])) {
            $schema = 'Schema ' . self::code($path[2]);
            if (count($path) === 3) {
                return ['Schemas', "{$schema} {$change['kind']}."];
            }
            if ($path[3] === 'properties' && count($path) === 5) {
                return ['Schemas', "{$schema}: property " . self::code($path[4]) . " {$change['kind']}."];
            }

            return ['Schemas', "{$schema}: " . self::change(self::code(self::join(array_slice($path, 3))), $change)];
        }
        if (($path[0] ?? '') !== 'paths' || !isset($path[1])) {
            return ['Other', self::change(self::code(self::join($path)), $change)];
        }
        if (count($path) === 2) {
            return ['Paths', 'Path ' . self::code($path[1]) . " {$change['kind']}."];
        }
        if (!in_array($path[2], self::METHODS, true)) {
            $where = 'Path ' . self::code($path[1]);
            if ($path[2] === 'parameters') {
                return ['Parameters', self::member("{$where}: path-level parameter", array_slice($path, 3), $change)];
            }

            return ['Paths', "{$where}: " . self::change(self::code(self::join(array_slice($path, 2))), $change)];
        }
        $operation = self::code(strtoupper($path[2]) . ' ' . $path[1]);
        if (count($path) === 3) {
            return ['Paths', "Operation {$operation} {$change['kind']}."];
        }
        $rest = array_slice($path, 4);

        return match ($path[3]) {
            'parameters' => ['Parameters', self::member("{$operation}: parameter", $rest, $change)],
            'responses' => ['Statuses', self::member("{$operation}: status", $rest, $change)],
            'requestBody' => ['Request bodies', "{$operation}: request body " . ($rest === []
                ? "{$change['kind']}."
                : self::change(self::code(self::join($rest)), $change))],
            default => ['Paths', "{$operation}: " . self::change(self::code(self::join(array_slice($path, 3))), $change)],
        };
    }

    /**
     * A keyed member (a parameter, a status): named when it is added or removed, followed into when
     * it changed.
     *
     * @param list<string>                                                          $rest
     * @param array{path: list<string>, kind: string, before: mixed, after: mixed} $change
     */
    private static function member(string $label, array $rest, array $change): string
    {
        if ($rest === []) {
            return "{$label}s {$change['kind']}.";
        }
        $member = "{$label} " . self::code($rest[0]);
        if (count($rest) === 1) {
            return "{$member} {$change['kind']}.";
        }

        return "{$member}: " . self::change(self::code(self::join(array_slice($rest, 1))), $change);
    }

    /**
     * @return list<string>
     */
    private static function fixtureFindings(string $baselineDir, string $upstreamDir): array
    {
        $before = self::fixtureFiles("{$baselineDir}/fixtures", 'the baseline corpus');
        $error = "{$upstreamDir}/capture-error.txt";
        if (is_file($error)) {
            // stable() returns UTF-8, so the split can read characters, not bytes.
            $lines = array_slice(preg_split('/\R/u', trim(self::stable(self::read($error)))) ?: [], -40);
            $text = implode("\n  ", $lines);
            // Longer than any run of backticks the quoted body holds, so none can close it early and
            // let the rest render as Markdown (a mention, a link) in the issue.
            preg_match_all('/`+/', $text, $runs);
            $fence = str_repeat('`', max(3, 1 + max([0, ...array_map('strlen', $runs[0])])));

            return ['The re-capture stopped, so no fixture was compared. The harness and the capture stop this way '
                . 'only when the server answered something a conforming server would not (a status, a body, an '
                . 'envelope or a count), so it is the contract moving. Ids, request ids and timestamps are replaced, '
                . "so the same failure reads the same every week:\n\n"
                . "  {$fence}text\n  {$text}\n  {$fence}"];
        }
        $after = self::fixtureFiles("{$upstreamDir}/fixtures", 'the re-capture');

        $findings = [];
        foreach (array_diff_key($before, $after) as $file => $_) {
            $findings[] = self::code($file) . ': only in the baseline corpus; the re-capture has no such exchange.';
        }
        foreach (array_diff_key($after, $before) as $file => $_) {
            $findings[] = self::code($file) . ': only in the re-capture; the baseline corpus has no such exchange.';
        }
        foreach (array_intersect_key($before, $after) as $file => $path) {
            $old = self::read($path);
            $new = self::read($after[$file]);
            if ($old === $new) {
                continue;
            }
            $changes = self::diff(self::decode($old, $path), self::decode($new, $after[$file]), [], true);
            $lines = array_map(
                static fn(array $change): string => '  - ' . self::change(self::code(self::join($change['path'])), $change),
                $changes,
            );
            if ($lines === []) {
                $lines[] = '  - The bytes changed but every value is the same (key order or formatting).';
            }
            $findings[] = self::code($file) . ":\n" . implode("\n", self::capped($lines, self::MAX_PER_FILE, '  - '));
        }

        return $findings;
    }

    /**
     * @return array<string, string> each fixture's path relative to the corpus, sorted, without the manifest
     */
    private static function fixtureFiles(string $dir, string $label): array
    {
        if (!is_file("{$dir}/manifest.json")) {
            throw new CannotCompare("{$label} at {$dir} has no manifest.json");
        }
        $files = [];
        $iterator = new \RecursiveIteratorIterator(new \RecursiveDirectoryIterator($dir, \FilesystemIterator::SKIP_DOTS | \FilesystemIterator::FOLLOW_SYMLINKS));
        foreach ($iterator as $file) {
            if (!$file instanceof \SplFileInfo || !$file->isFile()) {
                continue;
            }
            $relative = substr($file->getPathname(), strlen($dir) + 1);
            if ($relative !== 'manifest.json') {
                $files[$relative] = $file->getPathname();
            }
        }
        if ($files === []) {
            throw new CannotCompare("{$label} at {$dir} holds no fixtures");
        }
        ksort($files);

        // The manifest must describe exactly these files. A corpus that disagrees with its own
        // manifest is not one a finding can be read from: a lost file would read as a server change.
        $manifest = self::decode(self::read("{$dir}/manifest.json"), "{$dir}/manifest.json");
        $listed = $manifest instanceof \stdClass ? $manifest->fixtures ?? null : null;
        if (!$listed instanceof \stdClass) {
            throw new CannotCompare("{$label}'s manifest.json at {$dir} lists no fixtures");
        }
        $recorded = get_object_vars($listed);
        $problems = [];
        foreach ($files as $relative => $path) {
            if (($recorded[$relative] ?? null) !== 'sha256:' . hash('sha256', self::read($path))) {
                $problems[] = "{$relative} does not hash to its manifest entry";
            }
        }
        foreach (array_keys(array_diff_key($recorded, $files)) as $relative) {
            $problems[] = "{$relative} is in the manifest but not on disk";
        }
        if ($problems !== []) {
            throw new CannotCompare("{$label}'s manifest.json at {$dir} does not match its files: " . implode('; ', array_slice($problems, 0, 5)));
        }

        return $files;
    }

    // --- The structural diff --------------------------------------------------------------

    /**
     * Every difference between two decoded JSON documents, as the path to it and what happened there.
     * Objects are compared key by key, in both directions. A spec's `parameters` list is keyed by
     * `in` and name, so a reordered list is not a change; other spec lists (`required`, `enum`) are
     * compared whole, which reads better than an index. Fixture lists are compared index by index,
     * since a server answers a list in a fixed order.
     *
     * @param list<string> $path
     *
     * @return list<array{path: list<string>, kind: string, before: mixed, after: mixed}>
     */
    private static function diff(mixed $before, mixed $after, array $path, bool $listsByIndex): array
    {
        if ($before instanceof \stdClass && $after instanceof \stdClass) {
            return self::diffMaps(get_object_vars($before), get_object_vars($after), $path, $listsByIndex);
        }
        if (is_array($before) && is_array($after)) {
            if (!$listsByIndex && end($path) === 'parameters') {
                $keyedBefore = self::keyedParameters($before);
                $keyedAfter = self::keyedParameters($after);
                if ($keyedBefore !== null && $keyedAfter !== null) {
                    return self::diffMaps($keyedBefore, $keyedAfter, $path, $listsByIndex);
                }
            }
            if ($listsByIndex) {
                $changes = [];
                foreach (array_keys($before + $after) as $index) {
                    $at = [...$path, "[{$index}]"];
                    $changes = [...$changes, ...match (true) {
                        !array_key_exists($index, $before) => [self::found($at, 'added', null, $after[$index])],
                        !array_key_exists($index, $after) => [self::found($at, 'removed', $before[$index], null)],
                        default => self::diff($before[$index], $after[$index], $at, $listsByIndex),
                    }];
                }

                return $changes;
            }
        }

        return self::encode($before) === self::encode($after) ? [] : [self::found($path, 'changed', $before, $after)];
    }

    /**
     * @param array<array-key, mixed> $before
     * @param array<array-key, mixed> $after
     * @param list<string>            $path
     *
     * @return list<array{path: list<string>, kind: string, before: mixed, after: mixed}>
     */
    private static function diffMaps(array $before, array $after, array $path, bool $listsByIndex): array
    {
        // A key such as a status code ("200") comes back from PHP's arrays as an integer, so each one
        // is cast back before it joins a path.
        $changes = [];
        foreach ($before as $key => $value) {
            $at = [...$path, (string) $key];
            $changes = [...$changes, ...(array_key_exists($key, $after)
                ? self::diff($value, $after[$key], $at, $listsByIndex)
                : [self::found($at, 'removed', $value, null)])];
        }
        foreach ($after as $key => $value) {
            if (!array_key_exists($key, $before)) {
                $changes[] = self::found([...$path, (string) $key], 'added', null, $value);
            }
        }

        return $changes;
    }

    /**
     * @param array<mixed> $parameters
     *
     * @return array<string, mixed>|null null when a parameter has no unique `in` and name (or `$ref`)
     */
    private static function keyedParameters(array $parameters): ?array
    {
        $keyed = [];
        foreach ($parameters as $parameter) {
            if (!$parameter instanceof \stdClass) {
                return null;
            }
            $key = match (true) {
                is_string($parameter->in ?? null) && is_string($parameter->name ?? null) => "{$parameter->in} {$parameter->name}",
                is_string($parameter->{'$ref'} ?? null) => $parameter->{'$ref'},
                default => null,
            };
            if ($key === null || array_key_exists($key, $keyed)) {
                return null;
            }
            $keyed[$key] = $parameter;
        }

        return $keyed;
    }

    /**
     * @param list<string> $path
     *
     * @return array{path: list<string>, kind: string, before: mixed, after: mixed}
     */
    private static function found(array $path, string $kind, mixed $before, mixed $after): array
    {
        return ['path' => $path, 'kind' => $kind, 'before' => $before, 'after' => $after];
    }

    // --- The report ---------------------------------------------------------------------

    /**
     * @param array{tag: string, commit: string, image: string, synthetic: string, vendored: bool} $baseline
     * @param array{tag: string, commit: string, image: string, synthetic: string, vendored: bool} $upstream
     * @param array<string, array<string, list<string>>>                           $sections
     */
    private static function report(array $baseline, array $upstream, array $sections, bool $versionOnly): string
    {
        $synthetic = $upstream['synthetic'] !== '' ? '[synthetic] ' : '';
        $title = $sections === []
            ? "No contract drift: server {$upstream['tag']} matches the {$baseline['tag']} baseline"
            : "{$synthetic}Contract drift: server {$upstream['tag']} against the {$baseline['tag']} baseline";
        // One open issue per baseline (scripts/contract-drift.sh report-issue): a later release while
        // it is open is a comment on it, not a second issue.
        $issue = "{$synthetic}Contract drift from the {$baseline['tag']} baseline";

        $out = "<!-- contract-drift-issue-title: {$issue} -->\n# {$title}\n\n";
        $out .= "| | Baseline | Checked release |\n| --- | --- | --- |\n";
        foreach (['tag' => 'Release', 'commit' => 'Commit', 'image' => 'Image'] as $field => $label) {
            $out .= "| {$label} | " . self::code($baseline[$field]) . ' | ' . self::code($upstream[$field]) . " |\n";
        }
        if ($synthetic !== '') {
            $out .= "\n> **Synthetic.** This run added a {$upstream['synthetic']} change on purpose, to prove the report and the "
                . 'issue path end to end. The finding that names `contract-drift-synthetic` or `contract_drift_synthetic` '
                . "is that change, not the server's; close this issue once it has been seen.\n";
        }
        if ($sections === []) {
            return $out . "\nBoth specs and every re-captured fixture match the baseline.\n";
        }
        if ($versionOnly) {
            $out .= "\nOnly the version moved: both specs are otherwise identical, and every re-captured fixture matches. "
                . "Moving the baseline is a pin move with nothing for the SDK to follow.\n";
        }
        foreach ($sections as $section => $categories) {
            $out .= "\n## {$section}\n";
            foreach ($categories as $category => $lines) {
                // A section holding only release or fixture findings needs no heading inside it.
                $out .= count($categories) > 1 || !in_array($category, ['Other', 'Release'], true) ? "\n### {$category}\n\n" : "\n";
                $out .= implode("\n", self::capped(array_map(static fn(string $line): string => "- {$line}", $lines), self::MAX_PER_SECTION, '- ')) . "\n";
            }
        }

        return $out . "\n## What to do\n\n"
            . 'The baseline never moves on its own: this job cannot write to the repository. Move it in a reviewed '
            . 'PR that re-vendors both specs from the release (`docs/development.md`, *Keeping the contract current*), '
            . 'moves the harness pin, re-captures with `make fixtures`, and names the tag in `docs/versioning.md`. '
            . "A change the SDK has to follow goes in that PR or ahead of it.\n";
    }

    /**
     * @param array{path: list<string>, kind: string, before: mixed, after: mixed} $change
     */
    private static function change(string $what, array $change): string
    {
        return match ($change['kind']) {
            'added' => "{$what} added: " . self::value($change['after']) . '.',
            'removed' => "{$what} removed (was " . self::value($change['before']) . ').',
            default => "{$what} changed: " . self::value($change['before']) . ' → ' . self::value($change['after']) . '.',
        };
    }

    /**
     * @param list<string> $lines
     *
     * @return list<string>
     */
    private static function capped(array $lines, int $max, string $bullet): array
    {
        if (count($lines) <= $max) {
            return $lines;
        }

        return [...array_slice($lines, 0, $max), $bullet . '…and ' . (count($lines) - $max) . ' more.'];
    }

    /**
     * @param list<string> $path
     */
    private static function join(array $path): string
    {
        return ltrim(implode('', array_map(static fn(string $key): string => str_starts_with($key, '[') ? $key : ".{$key}", $path)), '.');
    }

    private static function value(mixed $value): string
    {
        $encoded = self::encode($value);
        // By character, not byte, so a cut never splits a UTF-8 sequence; PCRE needs no extension.
        if (preg_match('/\A.{' . self::MAX_VALUE . '}(?=.)/su', $encoded, $head) === 1) {
            $encoded = $head[0] . '…';
        }

        return self::code($encoded);
    }

    /**
     * A stopped capture's message without what changes from run to run, so an unchanged failure
     * gives an unchanged report and adds nothing to the open issue. Tokens are already redacted by
     * scripts/contract-drift.sh; this removes any left, too.
     */
    private static function stable(string $text): string
    {
        // A capture error can quote a raw body, and a report is text: bytes that are not UTF-8
        // become U+FFFD, so the patterns here, the report's caps and GitHub all read it whole.
        $text = (string) json_decode(json_encode($text, JSON_INVALID_UTF8_SUBSTITUTE | JSON_THROW_ON_ERROR));
        // Control characters too (a NUL in a binary body), which GitHub refuses in an issue body.
        $text = (string) preg_replace('/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/u', "\u{FFFD}", $text);

        return (string) preg_replace(
            [
                '/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/',
                '/req_[0-9a-f]{32}/',
                '/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})/',
                '#https?://(?:127\.0\.0\.1|localhost):\d+#',
                '/octo_[A-Za-z0-9_-]+/',
            ],
            ['<uuid>', 'req_<id>', '<timestamp>', '<harness>', '[redacted]'],
            $text,
        );
    }

    /** Inline code that a backtick inside cannot end early. */
    private static function code(string $text): string
    {
        return str_contains($text, '`') ? '`` ' . $text . ' ``' : "`{$text}`";
    }

    // --- Files and JSON -------------------------------------------------------------------

    private static function read(string $path): string
    {
        $contents = is_file($path) ? file_get_contents($path) : false;
        if ($contents === false) {
            throw new CannotCompare("could not read {$path}");
        }

        return $contents;
    }

    private static function write(string $path, string $contents): void
    {
        if (!is_dir(dirname($path)) && !mkdir(dirname($path), 0o777, true)) {
            throw new CannotCompare('could not create ' . dirname($path));
        }
        if (file_put_contents($path, $contents) !== strlen($contents)) {
            throw new CannotCompare("could not write all of {$path}");
        }
    }

    /** Objects stay objects, so `{}` and `[]` stay apart. */
    private static function decode(string $json, string $what): mixed
    {
        try {
            return json_decode($json, false, 512, JSON_THROW_ON_ERROR);
        } catch (\JsonException $e) {
            throw new CannotCompare("{$what} is not valid JSON: {$e->getMessage()}");
        }
    }

    private static function encode(mixed $value): string
    {
        return json_encode($value, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_PRESERVE_ZERO_FRACTION | JSON_THROW_ON_ERROR);
    }
}

exit(ContractDrift::main($argv));

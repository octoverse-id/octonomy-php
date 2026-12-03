#!/bin/sh
# Tests for the contract drift gate: scripts/contract-drift.php's comparison and report, and
# scripts/contract-drift.sh's synthetic changes and issue path. Offline: no network, no Docker.
#
# The gate is green most weeks by design, so a gate that broke quietly would look exactly like one
# that works. Each case here feeds a deliberately modified copy and asserts both the exit status and
# that the report names what moved: the status alone would pass a gate that found drift for the
# wrong reason. The scheduled job runs this before it trusts a clean answer, and `make check` runs
# it on every change.
#
# Usage: scripts/contract-drift-test.sh   (or `make contract-drift-test`)
#
# POSIX sh, plus php and jq, and mktemp.

set -eu

SCRIPTS=$(cd "$(dirname "$0")" && pwd)
ROOT=$(dirname "$SCRIPTS")
ENGINE="$SCRIPTS/contract-drift.php"
GATE="$SCRIPTS/contract-drift.sh"
test -x "$GATE" || { echo "not executable: $GATE"; exit 1; }

# Messages come out in their plain form, not as GitHub annotations, wherever this runs.
unset GITHUB_ACTIONS

WORK=$(mktemp -d "${TMPDIR:-/tmp}/contract-drift-test-XXXXXX")
trap 'rm -rf "$WORK"' EXIT INT TERM

passed=0
failed=0

# check <description> <expected-rc> <expected-substring|-> <command...>
check() {
    desc=$1
    want_rc=$2
    want_text=$3
    shift 3
    out=$("$@" 2>&1) && rc=0 || rc=$?
    if [ "$rc" != "$want_rc" ]; then
        printf 'FAIL  %s\n      expected rc=%s, got rc=%s\n' "$desc" "$want_rc" "$rc"
        printf '%s\n' "$out" | sed 's/^/        /'
        failed=$((failed + 1))
        return 0
    fi
    if [ "$want_text" != "-" ]; then
        case "$out" in
            *"$want_text"*) ;;
            *)
                printf 'FAIL  %s\n      rc=%s as expected, but the output never says %s\n' "$desc" "$rc" "\"$want_text\""
                printf '%s\n' "$out" | sed 's/^/        /'
                failed=$((failed + 1))
                return 0
                ;;
        esac
    fi
    printf 'ok    %s\n' "$desc"
    passed=$((passed + 1))
}

# refute <description> <unexpected-substring> <command...>: the command's output must not say it.
refute() {
    desc=$1
    unwanted=$2
    shift 2
    out=$("$@" 2>&1) || true
    case "$out" in
        *"$unwanted"*)
            printf 'FAIL  %s\n      the output says %s\n' "$desc" "\"$unwanted\""
            printf '%s\n' "$out" | sed 's/^/        /'
            failed=$((failed + 1))
            ;;
        *)
            printf 'ok    %s\n' "$desc"
            passed=$((passed + 1))
            ;;
    esac
}

# edit <json-file> <php statements on $d>: decode with objects kept as objects, run, write back.
edit() {
    php -r '
        $file = $argv[1];
        $d = json_decode((string) file_get_contents($file), false, 512, JSON_THROW_ON_ERROR);
        eval($argv[2]);
        file_put_contents($file, json_encode($d, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES | JSON_PRESERVE_ZERO_FRACTION) . "\n");
    ' "$1" "$2"
}

# seal <dir>: rewrite a side's fixture manifest to describe its files, as a capture writes it. A
# case that edits a fixture stands for a server that sent it that way, so the capture would have
# hashed what it wrote; compare() seals both sides first. A side whose capture stopped has none.
seal() {
    [ -d "$1/fixtures" ] || return 0
    php -r '
        $dir = $argv[1] . "/fixtures";
        $fixtures = [];
        foreach (new RecursiveIteratorIterator(new RecursiveDirectoryIterator($dir, FilesystemIterator::SKIP_DOTS)) as $file) {
            $relative = substr($file->getPathname(), strlen($dir) + 1);
            if ($relative !== "manifest.json") {
                $fixtures[$relative] = "sha256:" . hash_file("sha256", $file->getPathname());
            }
        }
        ksort($fixtures);
        file_put_contents("{$dir}/manifest.json", json_encode(["server" => ["version" => "3.2.1"], "fixtures" => $fixtures]) . "\n");
    ' "$1"
}

# side <dir>: one side of a comparison, the same on both until a case edits it. Small, but shaped
# like the real thing: a parameters list, a numeric status key, a request body, component schemas,
# and fixtures holding an object, an empty object, a list and a status.
side() {
    rm -rf "$1"
    mkdir -p "$1/fixtures/v2/tags" "$1/fixtures/v1/tags"
    printf '%s\n' '{"tag":"v3.2.1","commit":"00edbb9227ad67a55bdaca5bee008f273565293a","image":"ghcr.io/octoverse-id/octonomy:3.2.1@sha256:776dca5f1a5a71e7eee4b389ade7b6c53e4db46bc5f9713384463853a281f137"}' >"$1/source.json"
    for spec in openapi openapi-v2; do
        printf 'openapi: 3.0.3\n' >"$1/$spec.yaml"
        cat >"$1/$spec.json" <<'JSON'
{
 "openapi": "3.0.3",
 "info": {"title": "Octonomy API", "version": "3.2.1"},
 "paths": {
  "/api/v2/tags/": {
   "get": {
    "operationId": "tags_list",
    "parameters": [
     {"in": "query", "name": "limit", "schema": {"type": "integer", "maximum": 200}},
     {"in": "query", "name": "offset", "schema": {"type": "integer"}}
    ],
    "responses": {"200": {"description": "ok"}}
   },
   "post": {
    "operationId": "tags_create",
    "requestBody": {"content": {"application/json": {"schema": {"$ref": "#/components/schemas/TagCreate"}}}},
    "responses": {"201": {"description": "created"}}
   }
  }
 },
 "components": {
  "schemas": {
   "Tag": {"type": "object", "properties": {"id": {"type": "string"}, "name": {"type": "string"}}, "required": ["id", "name"]},
   "TagCreate": {"type": "object", "properties": {"name": {"type": "string"}}}
  }
 }
}
JSON
    done
    cat >"$1/fixtures/v2/tags/get.json" <<'JSON'
{
    "request": {"method": "GET", "path": "/api/v2/tags/1"},
    "response": {"status": 200, "body": {"data": {"id": "1", "name": "Red", "metadata": {}, "usage_count": 1}}}
}
JSON
    cat >"$1/fixtures/v1/tags/list.json" <<'JSON'
{
    "request": {"method": "GET", "path": "/api/v1/tags"},
    "response": {"status": 200, "body": {"data": [{"id": "1"}], "pagination": {"total": 1}}}
}
JSON
    seal "$1"
}

B="$WORK/baseline"
U="$WORK/upstream"
fresh() {
    side "$B"
    side "$U"
}
compare() {
    seal "$B"
    seal "$U"
    php "$ENGINE" compare "$B" "$U"
}
unsealed() {
    php "$ENGINE" compare "$B" "$U"
}

echo "--- no drift ---"
fresh
check "identical sides compare clean" 0 "No contract drift: server v3.2.1 matches the v3.2.1 baseline" compare
edit "$U/openapi-v2.json" '$d->paths->{"/api/v2/tags/"}->get->parameters = array_reverse($d->paths->{"/api/v2/tags/"}->get->parameters);'
check "a reordered parameters list is not drift: parameters are keyed by in and name" 0 "No contract drift" compare

echo "--- specs ---"
fresh
edit "$U/openapi-v2.json" '$d->paths->{"/api/v2/vocabularies/"} = (object) ["get" => (object) ["responses" => (object) ["200" => (object) ["description" => "ok"]]]];'
check "a path added" 1 '- Path `/api/v2/vocabularies/` added.' compare
check "a v2 finding is reported under the v2 spec" 1 '## /api/v2 spec (`docs/openapi-v2.yaml`)' compare
refute "a v2 finding is not reported under the v1 spec" '## /api/v1 spec' compare

fresh
edit "$U/openapi.json" 'unset($d->paths->{"/api/v2/tags/"}->post);'
check "an operation removed" 1 '- Operation `POST /api/v2/tags/` removed.' compare

fresh
edit "$U/openapi-v2.json" '$d->paths->{"/api/v2/tags/"}->get->parameters[0]->schema->maximum = 500;'
check "a parameter changed, named by in and name, with the values" 1 \
    '- `GET /api/v2/tags/`: parameter `query limit`: `schema.maximum` changed: `200` → `500`.' compare

fresh
edit "$U/openapi-v2.json" '$d->paths->{"/api/v2/tags/"}->get->parameters[] = (object) ["in" => "query", "name" => "include_global"];'
check "a parameter added" 1 '- `GET /api/v2/tags/`: parameter `query include_global` added.' compare

fresh
edit "$U/openapi-v2.json" '$d->paths->{"/api/v2/tags/"}->get->parameters[] = (object) ["in" => "header", "name" => "limit"];'
check "a header and a query parameter of one name are two parameters" 1 \
    '- `GET /api/v2/tags/`: parameter `header limit` added.' compare

fresh
edit "$U/openapi-v2.json" '$d->paths->{"/api/v2/tags/"}->get->responses->{"400"} = (object) ["description" => "bad"];'
check "a status added, its numeric key read as a string" 1 '- `GET /api/v2/tags/`: status `400` added.' compare

fresh
edit "$U/openapi-v2.json" 'unset($d->paths->{"/api/v2/tags/"}->post->responses->{"201"}); $d->paths->{"/api/v2/tags/"}->post->responses->{"200"} = (object) ["description" => "ok"];'
check "a status removed" 1 '- `POST /api/v2/tags/`: status `201` removed.' compare
check "and its replacement added" 1 '- `POST /api/v2/tags/`: status `200` added.' compare

fresh
edit "$U/openapi-v2.json" '$d->paths->{"/api/v2/tags/"}->get->responses->{"200"}->description = "fine";'
check "a status's content changed" 1 \
    '- `GET /api/v2/tags/`: status `200`: `description` changed: `"ok"` → `"fine"`.' compare

fresh
edit "$U/openapi-v2.json" '$d->paths->{"/api/v2/tags/"}->post->requestBody->content->{"application/json"}->schema->{"\$ref"} = "#/components/schemas/Tag";'
check "a request body changed" 1 \
    '- `POST /api/v2/tags/`: request body `content.application/json.schema.$ref` changed: `"#/components/schemas/TagCreate"` → `"#/components/schemas/Tag"`.' compare
check "under its own heading" 1 '### Request bodies' compare

fresh
edit "$U/openapi-v2.json" '$d->components->schemas->Tag->properties->color = (object) ["type" => "string"];'
check "a schema property added" 1 '- Schema `Tag`: property `color` added.' compare

fresh
edit "$U/openapi-v2.json" '$d->components->schemas->Tag->required[] = "slug";'
check "a schema's required list changed, compared whole" 1 \
    '- Schema `Tag`: `required` changed: `["id","name"]` → `["id","name","slug"]`.' compare

fresh
edit "$U/openapi-v2.json" '$d->components->schemas->Vocabulary = (object) ["type" => "object"];'
check "a schema added" 1 '- Schema `Vocabulary` added.' compare

fresh
edit "$U/openapi-v2.json" '$d->servers = [(object) ["url" => "/"]];'
check "anything else is still reported" 1 '- `servers` added: `[{"url":"/"}]`.' compare

fresh
edit "$U/openapi.json" '$d->info->version = "3.3.0";'
edit "$U/openapi-v2.json" '$d->info->version = "3.3.0";'
printf '%s\n' '{"tag":"v3.3.0","commit":"1111111111111111111111111111111111111111","image":"ghcr.io/octoverse-id/octonomy:3.3.0@sha256:2222222222222222222222222222222222222222222222222222222222222222"}' >"$U/source.json"
check "a newer release that moved only its version says so" 1 "Only the version moved" compare
check "and names the version" 1 '- `info.version` changed: `"3.2.1"` → `"3.3.0"`.' compare
check "and the issue it belongs to is the baseline's" 1 "<!-- contract-drift-issue-title: Contract drift from the v3.2.1 baseline -->" compare
edit "$U/openapi-v2.json" '$d->components->schemas->Tag->properties->color = (object) ["type" => "string"];'
refute "a newer release that moved more than its version does not say only the version moved" "Only the version moved" compare

fresh
printf 'openapi: 3.0.3 # reformatted\n' >"$U/openapi-v2.yaml"
check "a file whose bytes changed but parse the same is still reported" 1 "parses to the same document" compare

echo "--- the release ---"
fresh
edit "$U/source.json" '$d->image = "ghcr.io/octoverse-id/octonomy:3.2.1@sha256:3333333333333333333333333333333333333333333333333333333333333333";'
check "a re-pushed image for the baseline's own tag" 1 "Release \`v3.2.1\` now resolves to image" compare
fresh
edit "$U/source.json" '$d->commit = "4444444444444444444444444444444444444444";'
check "a moved tag" 1 "Tag \`v3.2.1\` now points at commit \`4444444444444444444444444444444444444444\`" compare
fresh
edit "$U/source.json" '$d->tag = "v3.1.0";'
check "a newest release older than the baseline" 1 "is older than the baseline" compare

echo "--- fixtures ---"
fresh
edit "$U/fixtures/v2/tags/get.json" '$d->response->status = 201; $d->response->body->data->color = "red"; unset($d->response->body->data->usage_count);'
check "a fixture's status changed" 1 '  - `response.status` changed: `200` → `201`.' compare
check "a fixture's field added" 1 '  - `response.body.data.color` added: `"red"`.' compare
check "a fixture's field removed" 1 '  - `response.body.data.usage_count` removed (was `1`).' compare
check "named by file" 1 '- `v2/tags/get.json`:' compare

fresh
edit "$U/fixtures/v2/tags/get.json" '$d->response->body->data->metadata = [];'
check "an empty object that became an empty list" 1 '  - `response.body.data.metadata` changed: `{}` → `[]`.' compare

fresh
edit "$U/fixtures/v1/tags/list.json" '$d->response->body->data[] = (object) ["id" => "2"];'
check "a list compared index by index" 1 '  - `response.body.data[1]` added: `{"id":"2"}`.' compare

fresh
edit "$U/fixtures/v2/tags/get.json" '$d->response = (object) array_reverse(get_object_vars($d->response));'
check "key order alone is still reported" 1 "The bytes changed but every value is the same (key order or formatting)." compare

fresh
cp "$U/fixtures/v2/tags/get.json" "$U/fixtures/v2/tags/new.json"
rm "$U/fixtures/v1/tags/list.json"
check "a fixture only in the re-capture" 1 '- `v2/tags/new.json`: only in the re-capture' compare
check "a fixture only in the baseline" 1 '- `v1/tags/list.json`: only in the baseline corpus' compare

fresh
rm -rf "$U/fixtures"
printf '%s\n' 'capture-fixtures: GET /api/v2/tags/0b7e1c2a-9d4f-4e3b-8a6c-2f1d3e4b5a69 returned HTTP 500, want 200: {"request_id":"req_0123456789abcdef0123456789abcdef","at":"2026-12-01T10:11:12.345678Z","url":"http://127.0.0.1:8010/x","token":"octo_ab12_Zz-9"}' >"$U/capture-error.txt"
check "a capture that stopped on the server's answer is a finding, with its message" 1 "returned HTTP 500, want 200" compare
check "with what changes between runs replaced, so the same failure reads the same" 1 \
    'GET /api/v2/tags/<uuid> returned HTTP 500, want 200: {"request_id":"req_<id>","at":"<timestamp>","url":"<harness>/x","token":"[redacted]"}' compare
refute "and no token left in it" "octo_ab12" compare
printf 'capture-fixtures: GET /api/v2/tags answered 500: {"name":"\304\205 x"}\n' >"$U/capture-error.txt"
check "its UTF-8 is quoted whole" 1 '{"name":"ą x"}' compare
printf 'capture-fixtures: GET /api/v2/tags answered 500: \000\033[31m body\n' >"$U/capture-error.txt"
check "and control characters, a NUL among them, become U+FFFD" 1 "$(printf 'answered 500: \357\277\275\357\277\275[31m body')" compare
printf 'capture-fixtures: GET /api/v2/tags answered 500: ```\n@someone \377 ````\n' >"$U/capture-error.txt"
check "a quoted body cannot close the block it is quoted in" 1 "$(printf '  `````text\n  capture-fixtures: GET /api/v2/tags answered 500: ```\n  @someone \357\277\275 ````\n  `````')" compare

fresh
edit "$U/fixtures/v2/tags/get.json" 'for ($i = 0; $i < 30; $i++) { $d->response->body->data->{"f{$i}"} = $i; }'
check "a long list of changes in one file is cut, and says how much was cut" 1 "…and 10 more." compare

echo "--- synthetic runs ---"
fresh
edit "$U/source.json" '$d->synthetic = "spec";'
edit "$U/openapi-v2.json" '$d->paths->{"/contract-drift-synthetic/"} = (object) ["get" => (object) ["responses" => (object) []]];'
check "a synthetic run is titled as one" 1 "# [synthetic] Contract drift: server v3.2.1" compare
check "and files its own issue" 1 "<!-- contract-drift-issue-title: [synthetic] Contract drift from the v3.2.1 baseline -->" compare
check "and says what it added" 1 "This run added a spec change on purpose" compare

echo "--- could not compare ---"
if [ -w /dev/full ]; then
    fresh
    check "a report that cannot be written whole is a failed run, never a verdict" 2 \
        "could not write the whole report" sh -c 'php "$1" compare "$2" "$3" >/dev/full' sh "$ENGINE" "$B" "$U"
fi
fresh
edit "$U/openapi-v2.json" '$d = (object) ["openapi" => "3.0.3"];'
check "a converted spec without a paths object cannot be compared" 2 "is not an OpenAPI document with a paths object" compare
fresh
edit "$B/source.json" '$d->vendored = true;'
edit "$B/openapi-v2.json" '$d->paths = new stdClass();'
check "nor a vendored baseline with no paths, which would compare clean against a conversion that made none" 2 \
    "has no paths, so a conversion that produced nothing would compare clean" compare
fresh
edit "$B/openapi-v2.json" '$d->paths = new stdClass();'
cp "$B/openapi-v2.json" "$U/openapi-v2.json"
"$GATE" synthesize-spec "$U/openapi-v2.json" contract-drift-canary
check "but the canary's base, a copy of a release with no paths, still compares" 1 '- Path `/contract-drift-canary/` added.' compare
fresh
edit "$U/openapi-v2.json" '$d->paths = new stdClass();'
check "but a release that removed every path is drift, path by path" 1 '- Path `/api/v2/tags/` removed.' compare
fresh
rm -rf "$U/fixtures"
check "a re-capture with neither fixtures nor an error cannot be compared" 2 "has no manifest.json" compare
fresh
printf '{' >"$U/fixtures/v2/tags/get.json"
check "a fixture that is not JSON cannot be compared" 2 "is not valid JSON" compare
fresh
rm "$U/source.json"
check "a side without its source cannot be compared" 2 "could not read" compare
fresh
edit "$B/fixtures/v2/tags/get.json" '$d->response->status = 201;'
check "a corpus whose files do not match its manifest cannot be compared" 2 \
    "the baseline corpus's manifest.json at $B/fixtures does not match its files: v2/tags/get.json does not hash to its manifest entry" unsealed
fresh
rm "$B/fixtures/v1/tags/list.json"
check "nor one whose manifest lists a file it lacks, which would read as a server change" 2 \
    "v1/tags/list.json is in the manifest but not on disk" unsealed

echo "--- which release ---"
releases() {
    printf '%s\n' "$@" | php "$ENGINE" newest-release
}
check "the newest stable release by version, not by order or date" 0 "v3.10.0" releases \
    '{"tag_name":"v3.9.9","draft":false,"prerelease":false}' \
    '{"tag_name":"v3.10.0","draft":false,"prerelease":false}' \
    '{"tag_name":"v3.2.1","draft":false,"prerelease":false}'
check "drafts, prereleases and inexact tags are not stable releases" 0 "v3.2.1" releases \
    '{"tag_name":"v4.0.0","draft":true,"prerelease":false}' \
    '{"tag_name":"v3.11.0","draft":false,"prerelease":true}' \
    '{"tag_name":"v3.12","draft":false,"prerelease":false}' \
    '{"tag_name":"v3.13.0-rc1","draft":false,"prerelease":false}' \
    '{"tag_name":"v3.2.1","draft":false,"prerelease":false}'
check "no stable release cannot be compared" 2 "no stable vX.Y.Z release found" releases \
    '{"tag_name":"v4.0.0","draft":true,"prerelease":false}'
check "a tag holding UTF-8 is read whole, as an inexact tag" 0 "v3.2.1" releases \
    '{"tag_name":"v3.2.1-\u0105","draft":false,"prerelease":false}' \
    "$(printf '{"tag_name":"v9-\304\205","draft":false,"prerelease":false}')" \
    '{"tag_name":"v3.2.1","draft":false,"prerelease":false}'

echo "--- the baseline ---"
tree() {
    rm -rf "$WORK/tree" "$WORK/laid"
    mkdir -p "$WORK/tree/docs" "$WORK/tree/resources/fixtures"
    cp "$ROOT/docs/openapi.yaml" "$ROOT/docs/openapi-v2.yaml" "$WORK/tree/docs/"
    cp "$ROOT/resources/fixtures/manifest.json" "$WORK/tree/resources/fixtures/"
}
tree
check "the vendored baseline lays out" 0 - php "$ENGINE" baseline "$WORK/tree" "$WORK/laid"
check "naming the release both headers name" 0 '"commit":"' cat "$WORK/laid/source.json"
check "and marked as the vendored side, whose specs must hold paths" 0 '"vendored":true' cat "$WORK/laid/source.json"
check "with each spec's body, not its header" 0 "openapi: 3.0.3" head -n 1 "$WORK/laid/openapi-v2.yaml"
tree
printf '# an edit below the header\n' >>"$WORK/tree/docs/openapi.yaml"
check "a spec edited below its header is refused" 2 "does not hash to the sha256 its header records" \
    php "$ENGINE" baseline "$WORK/tree" "$WORK/laid"
tree
edit "$WORK/tree/resources/fixtures/manifest.json" '$d->server->image = "ghcr.io/octoverse-id/octonomy:3.1.0@sha256:5555555555555555555555555555555555555555555555555555555555555555";'
check "fixtures captured from another release than the specs are refused" 2 "but the fixtures were captured from 3.1.0" \
    php "$ENGINE" baseline "$WORK/tree" "$WORK/laid"

echo "--- synthetic changes ---"
fresh
check "a synthetic path goes into the parsed spec" 0 - "$GATE" synthesize-spec "$U/openapi-v2.json" contract-drift-canary
check "as a whole operation, and the comparison names it and nothing else" 1 \
    "$(printf '### Paths\n\n- Path `/contract-drift-canary/` added.\n\n## What to do')" compare
printf '{"openapi": "3.0.3"}\n' >"$WORK/spec.json"
check "a spec with no paths object cannot take one" 2 "is not a spec with a paths object" \
    "$GATE" synthesize-spec "$WORK/spec.json" contract-drift-canary
fresh
check "a synthetic fixture field goes into one captured response" 0 - "$GATE" synthesize-fixture "$U/fixtures" contract-drift-canary
check "the first, in path order, and the manifest moves with it" 1 \
    '- `v1/tags/list.json`:
  - `response.body.contract_drift_canary` added: `true`.' unsealed
fresh
edit "$U/fixtures/v1/tags/list.json" '$d->response->body = [];'
seal "$U"
check "a response whose body is not an object is passed over" 0 - "$GATE" synthesize-fixture "$U/fixtures" contract-drift-canary
check "for the next one" 0 '"contract_drift_canary": true' cat "$U/fixtures/v2/tags/get.json"
rm -rf "$WORK/empty" && mkdir -p "$WORK/empty" && printf '{"fixtures":{}}\n' >"$WORK/empty/manifest.json"
check "a corpus with no object body cannot take one" 2 "holds no captured response with an object body" \
    "$GATE" synthesize-fixture "$WORK/empty" contract-drift-canary

echo "--- the work dir ---"
check "a work dir inside the repository is refused" 2 "is inside the repository; the gate never writes there" \
    "$GATE" run "$ROOT/.contract-drift-test-work"
check "before it is made" 0 - test ! -e "$ROOT/.contract-drift-test-work"
printf 'x\n' >"$WORK/a-file"
check "a work dir that cannot be made is a failed run, not drift" 2 "could not create the work dir" "$GATE" run "$WORK/a-file/work"
check "even with a verdict in the environment, which is not this run's" 2 "could not create the work dir" \
    env RESULT=1 "$GATE" run "$WORK/a-file/work"
ln -s "$ROOT" "$WORK/to-repository"
check "a path that leads into the repository through a symlink is refused" 2 "is inside the repository" \
    "$GATE" run "$WORK/to-repository/.contract-drift-test-work"
check "before it is made" 0 - test ! -e "$ROOT/.contract-drift-test-work"
mkdir -p "$WORK/used" && printf '1\n' >"$WORK/used/status"
check "a work dir holding an earlier run's files is refused" 2 "is not empty; give the gate a new or empty one" \
    "$GATE" run "$WORK/used"
ln -s "$WORK/used" "$WORK/used-link"
check "and so is a symlink standing for one" 2 "could not create the work dir" "$GATE" run "$WORK/used-link"
# The inputs a manual run takes are checked whole and never echoed. Stubs stand in for docker and gh,
# which the checks come before.
mkdir -p "$WORK/stub"
printf '#!/bin/sh\nexit 1\n' >"$WORK/stub/docker"
cp "$WORK/stub/docker" "$WORK/stub/gh"
chmod +x "$WORK/stub/docker" "$WORK/stub/gh"
inputs() {
    rm -rf "$WORK/inputs"
    env PATH="$WORK/stub:$PATH" "$@" "$GATE" run "$WORK/inputs"
}
check "a tag with a second line is refused" 2 "OCTONOMY_DRIFT_TAG must be a vX.Y.Z release tag" \
    inputs OCTONOMY_DRIFT_TAG="$(printf 'v3.2.1\n::error::injected')"
refute "without echoing it" "injected" inputs OCTONOMY_DRIFT_TAG="$(printf 'v3.2.1\n::error::injected')"
check "and so is one that is not exact" 2 "OCTONOMY_DRIFT_TAG must be a vX.Y.Z release tag" inputs OCTONOMY_DRIFT_TAG=v3.2
check "a synthetic kind the gate does not know is refused" 2 "must be spec, fixture or none" \
    inputs OCTONOMY_DRIFT_SYNTHETIC='::error::injected'
refute "without echoing it" "injected" inputs OCTONOMY_DRIFT_SYNTHETIC='::error::injected'

echo "--- the issue ---"
# A fake gh on PATH: it answers from $WORK/gh/ and records each call, so the issue path's outcomes
# can be asserted without GitHub. A file it is asked for and lacks is a failed call.
mkdir -p "$WORK/bin" "$WORK/gh"
cat >"$WORK/bin/gh" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"$FAKE_GH/calls"
case "$*" in
    "api --paginate repos/"*"/comments"*) cat "$FAKE_GH/comments" ;;
    "api --paginate repos/"*"/issues?"*) cat "$FAKE_GH/list" ;;
esac
SH
chmod +x "$WORK/bin/gh"
# issue: run report-issue against the fake, print the calls it made, and exit as it exited.
issue() {
    : >"$WORK/gh/calls"
    env PATH="$WORK/bin:$PATH" FAKE_GH="$WORK/gh" GITHUB_REPOSITORY=octoverse-id/octonomy-php \
        "$GATE" report-issue "$WORK/report.md" >"$WORK/gh/out" 2>&1 && issue_rc=0 || issue_rc=$?
    cat "$WORK/gh/calls" "$WORK/gh/out"
    return "$issue_rc"
}
# open_issue <number> <key line> <body>: one open issue, as the REST API lists it, opened by the job.
open_issue() {
    php -r 'echo json_encode([["number" => (int) $argv[1], "title" => "renamed by someone", "body" => "{$argv[2]}\n{$argv[3]}", "user" => ["login" => "github-actions[bot]"], "pull_request" => null]]);' "$@"
}
# comment <login> <body>: one page of comments, as the REST API lists them.
comment() {
    php -r 'echo json_encode([["user" => ["login" => $argv[1]], "body" => $argv[2]]]);' "$@"
}
fresh
edit "$U/openapi-v2.json" '$d->components->schemas->Tag->properties->color = (object) ["type" => "string"];'
compare >"$WORK/report.md" || true
fingerprint=$(php -r 'echo hash_file("sha256", $argv[1]);' "$WORK/report.md")
key='<!-- contract-drift-issue-title: Contract drift from the v3.2.1 baseline -->'

printf '[]\n' >"$WORK/gh/list"
printf '[]\n' >"$WORK/gh/comments"
check "with no open drift issue, one is opened under the baseline's title" 0 \
    "issue create --repo octoverse-id/octonomy-php --title Contract drift from the v3.2.1 baseline --label contract-drift" issue
{ printf '[]'; open_issue 7 "$key" 'an older report'; } >"$WORK/gh/list"
comment 'github-actions[bot]' "$(printf 'an older report\n<!-- contract-drift-fingerprint: 0000 -->')" >"$WORK/gh/comments"
check "one found on a later page by its body, whatever its title, takes the new report as a comment" 0 \
    "issue comment 7" issue
refute "and no second issue is opened" "issue create" issue
{ printf '[]'; comment 'github-actions[bot]' "$(printf 'the same report\r\n<!-- contract-drift-fingerprint: %s -->\r\n' "$fingerprint")"; } >"$WORK/gh/comments"
check "with one open whose comments already hold this report, it is read" 0 "#7 already holds this report" issue
refute "and nothing is added" "issue comment" issue
comment 'someone' "$(printf 'quoting it\n<!-- contract-drift-fingerprint: %s -->' "$fingerprint")" >"$WORK/gh/comments"
check "but a comment by anyone else, fingerprint and all, does not count as the report" 0 "issue comment 7" issue
comment 'github-actions[bot]' "see <!-- contract-drift-fingerprint: $fingerprint --> inline" >"$WORK/gh/comments"
check "nor does the fingerprint inside a line" 0 "issue comment 7" issue
printf '[]\n' >"$WORK/gh/comments"
open_issue 7 "$key" "the first report
<!-- contract-drift-fingerprint: $fingerprint -->" >"$WORK/gh/list"
check "and so it is when the issue's own body holds it" 0 "#7 already holds this report" issue
open_issue 8 '<!-- contract-drift-issue-title: [synthetic] Contract drift from the v3.2.1 baseline -->' 'a dry run' >"$WORK/gh/list"
check "a synthetic issue is not the real one" 0 "issue create" issue
php -r 'echo json_encode([["number" => 9, "title" => "t", "body" => $argv[1], "pull_request" => ["url" => "u"]]]);' "$key" >"$WORK/gh/list"
check "nor is a pull request" 0 "issue create" issue
rm -f "$WORK/gh/list"
check "a list that fails is a failed run" 2 "could not list the open contract-drift issues" issue
refute "and files nothing" "issue create" issue
printf '[]\n' >"$WORK/gh/list"
rm -f "$WORK/gh/comments"
open_issue 7 "$key" 'an older report' >"$WORK/gh/list"
check "and so are comments that cannot be read" 2 "could not read the comments on #7" issue
refute "which comments nothing" "issue comment" issue
: >"$WORK/gh/comments"
printf '[]\n' >"$WORK/gh/list"
{ printf '%s\n' "$key"; php -r 'echo str_repeat("\u{00e9}", 40000), "\xff";'; } >"$WORK/report.md"
printf '[]\n' >"$WORK/gh/comments"
check "a long report that is not all UTF-8 is still opened" 0 "issue create" issue
check "as UTF-8, cut on a character boundary to fit an issue" 0 "ok" php -r '
    $body = (string) file_get_contents($argv[1]);
    echo preg_match("//u", $body) === 1 && strlen($body) < 61000 && str_contains($body, "cut to fit an issue") ? "ok" : "bad";
' "$WORK/report.md.issue.md"

printf '\n%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" = "0" ] || exit 1

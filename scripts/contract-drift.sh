#!/bin/sh
# The contract drift gate (#31): has the newest stable Octonomy release moved away from the contract
# this SDK is written against?
#
# Usage:
#   scripts/contract-drift.sh run <work-dir>          # check, writing <work-dir>/report.md
#   scripts/contract-drift.sh report-issue <report>   # open the drift issue, or update the open one (CI)
#   scripts/contract-drift.sh synthesize-spec <json> <name>        # add the path /<name>/, in place
#   scripts/contract-drift.sh synthesize-fixture <fixtures> <name> # add a response field, in place
#
# `run` exits 0 when nothing moved, 1 on drift, and 2 when the comparison could not be made. The two
# failures stay apart on purpose: a gate that could not fetch or boot must never be read as one that
# compared and found nothing, nor as one that found drift.
#
# WHAT IT CHECKS. The newest stable release of octoverse-id/octonomy, never its main branch: a run
# pinned to a resolved tag is one anyone can repeat, and a moving branch is not. The tag is resolved to
# its commit and its image to a digest once, up front, and everything after reads those, so one run
# never mixes two builds. Then:
#
#   1. both specs at that commit, against the vendored ones (docs/development.md)
#   2. a fixture capture against that image (scripts/capture-fixtures.php into the work dir, never
#      into resources/fixtures), against the committed corpus
#
# scripts/contract-drift.php does the comparing and writes the report. The specs reach it as JSON
# converted by the release image's own PyYAML, the library that wrote them: PHP has no YAML reader
# of its own, and a dependency added only to read two files once a week would be one more thing to
# keep current. The image is pulled for the capture anyway.
#
# DRIFT OR FAILURE. The harness and the capture both exit 3 when the server ANSWERED but not as a
# conforming one would (a status, a body, an envelope, a count), and 1 for anything else (no answer,
# Docker, a write). A 3 is a finding: the report quotes it and the run exits 1. Anything else is a
# failed run, exit 2.
#
# THE CANARY. Before trusting a clean answer, `run` proves the gate can still give a dirty one: it
# copies the release's side, adds a synthetic path to the copy's v2 spec and a synthetic field to one
# of its responses, compares the copy with the untouched side, and requires both to be named. A
# comparison that silently stopped reading half its input would otherwise stay green every week, and
# a permanently green broken gate looks exactly like a working one.
#
# UNTRUSTED OUTPUT. What the harness, the capture and the release image print can quote a response
# body. It is written to <work-dir>/raw/, which nothing prints, keeps or reads, and only a copy with
# every harness token redacted, written whole, is published beside it; raw/ is removed at exit. In
# GitHub Actions that copy is replayed with workflow commands stopped, so a body cannot pose as
# `::add-mask::` or `::error::`.
#
# THE BASELINE NEVER MOVES HERE. Nothing below writes into the repository: `run` makes its work dir
# itself, new, under a parent resolved through its symlinks, and refuses one inside the repository. Moving the pin, the specs and the corpus is a reviewed PR, which also names the tag
# in docs/versioning.md.
#
# Environment:
#   OCTONOMY_DRIFT_TAG        a vX.Y.Z release to check instead of the newest; the same tag gives
#                             the same report
#   OCTONOMY_DRIFT_SYNTHETIC  spec or fixture: add that synthetic change to the release's side, to
#                             prove the report and the issue path end to end (the report says so)
#   OCTONOMY_DRIFT_REPO       default octoverse-id/octonomy
#   OCTONOMY_DRIFT_IMAGE_REPO default ghcr.io/octoverse-id/octonomy
#   OCTONOMY_HARNESS_PORT     the harness's port, default 8000; OCTONOMY_HARNESS_PREFIX defaults to
#                             octonomy-php-drift here, so a run never removes your own harness
#
# Needs docker (with buildx), curl, php and an authenticated gh. `report-issue` needs jq as well.
# POSIX sh, like the harness it drives.

set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
ENGINE="$ROOT/scripts/contract-drift.php"
HARNESS="$ROOT/scripts/octonomy-harness.sh"

REPO="${OCTONOMY_DRIFT_REPO:-octoverse-id/octonomy}"
IMAGE_REPO="${OCTONOMY_DRIFT_IMAGE_REPO:-ghcr.io/octoverse-id/octonomy}"
ATTEMPTS="${OCTONOMY_DRIFT_ATTEMPTS:-3}"
RETRY_SLEEP="${OCTONOMY_DRIFT_RETRY_SLEEP:-5}"
LABEL=contract-drift

# The run's own state, emptied here so none of it can arrive from the environment: an inherited
# RESULT would stand in for this run's verdict, and an inherited WORK or BOOTED would point
# finish() at someone else's directory or harness.
WORK=
BOOTED=
RESULT=
HARNESS_UP=

# The synthetic changes. The canary's own names differ from a dry run's, so that a dry run cannot
# satisfy the canary by itself.
CANARY=contract-drift-canary
SYNTHETIC=contract-drift-synthetic

log() { printf 'contract-drift: %s\n' "$*" >&2; }

fail() {
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        printf '::error::contract-drift: %s\n' "$*" >&2
    else
        printf 'contract-drift: ERROR: %s\n' "$*" >&2
    fi
    exit 2
}

# retry <command...>: a dropped connection is not drift, so each network step gets three tries.
retry() {
    _attempt=1
    while :; do
        if "$@"; then
            return 0
        fi
        if [ "$_attempt" -ge "$ATTEMPTS" ]; then
            return 1
        fi
        log "attempt ${_attempt}/${ATTEMPTS} failed: $1"
        _attempt=$((_attempt + 1))
        sleep "$RETRY_SLEEP"
    done
}

require() {
    for _tool in "$@"; do
        command -v "$_tool" >/dev/null 2>&1 || fail "$_tool is not installed or not on PATH"
    done
}

# --- Untrusted output ------------------------------------------------------------

# redact <raw> <copy>: <raw> with every harness token removed, written to <copy> whole or not at
# all (a partial file is renamed into place only once it is complete). Each token the harness mints
# is octo_<hex>_<urlsafe>, so the pattern catches them all even when the harness died before writing
# its env file, and the env file's own values are removed by name as well.
redact() {
    php -r '
        [, $in, $out, $envFile] = $argv;
        $text = file_get_contents($in);
        $env = $envFile !== "" && is_file($envFile) ? file_get_contents($envFile) : "";
        if ($text === false || $env === false) {
            exit(1);
        }
        preg_match_all("/^[A-Z_]*_TOKEN=(.+)$/m", $env, $tokens);
        $text = preg_replace("/octo_[A-Za-z0-9_-]+/", "[redacted]", str_replace($tokens[1], "[redacted]", $text));
        $partial = "{$out}.partial";
        if ($text === null || file_put_contents($partial, $text) !== strlen($text) || !rename($partial, $out)) {
            @unlink($partial);
            exit(1);
        }
    ' "$1" "$2" "${OCTONOMY_HARNESS_ENV_FILE:-}"
}

# publish <name>: the redacted copy of raw/<name> as <work-dir>/<name>, printed. That copy is the only
# one ever printed, kept or read for a finding; a redaction that fails stops the run with nothing
# published.
publish() {
    redact "$WORK/raw/$1" "$WORK/$1" || fail "could not redact the $1 log, so it is neither printed nor kept"
    replay "$WORK/$1"
}

# replay <file>: print an untrusted (and already redacted) log. In GitHub Actions the runner would
# otherwise act on any line that looks like a workflow command, so commands are stopped around it,
# on the same stream as the log so the markers cannot be reordered against it.
replay() {
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        _resume=$(php -r 'echo bin2hex(random_bytes(16));')
        [ -n "$_resume" ] || fail "could not make a token to stop workflow commands with"
        {
            printf '::stop-commands::%s\n' "$_resume"
            cat "$1"
            printf '::%s::\n' "$_resume"
        } >&2
    else
        cat "$1" >&2
    fi
}

# finding <log> <file>: the error lines of a harness or capture log that stopped on the contract.
# Read as text (-a) whatever a quoted body holds, or grep would print "binary file matches" alone.
finding() {
    grep -aE '^(harness: ERROR|capture-fixtures): ' "$1" >"$2" || tail -n 20 "$1" >"$2"
}

# --- Which release -------------------------------------------------------------

list_releases() {
    gh api --paginate "repos/${REPO}/releases?per_page=100" --jq '.[] | {tag_name, draft, prerelease}' >"$1"
}

tag_commit() {
    COMMIT=$(gh api "repos/${REPO}/commits/refs/tags/${TAG}" --jq .sha) &&
        printf '%s\n' "$COMMIT" | grep -Eq '^[0-9a-f]{40}$'
}

image_digest() {
    DIGEST=$(docker buildx imagetools inspect "${IMAGE_REPO}:${TAG#v}" --format '{{.Manifest.Digest}}') &&
        printf '%s\n' "$DIGEST" | grep -Eq '^sha256:[0-9a-f]{64}$'
}

resolve() {
    if [ -n "${OCTONOMY_DRIFT_TAG:-}" ]; then
        # The whole value, not each of its lines, and never echoed: it is free text from a manual run,
        # and a line of it could read as a workflow command.
        case "$OCTONOMY_DRIFT_TAG" in
            *[!v0-9.]*) fail "OCTONOMY_DRIFT_TAG must be a vX.Y.Z release tag; the value given is not one" ;;
        esac
        printf '%s\n' "$OCTONOMY_DRIFT_TAG" | grep -Eqx 'v[0-9]+\.[0-9]+\.[0-9]+' ||
            fail "OCTONOMY_DRIFT_TAG must be a vX.Y.Z release tag; the value given is not one"
        TAG=$OCTONOMY_DRIFT_TAG
        log "checking ${TAG}, as OCTONOMY_DRIFT_TAG asks"
    else
        retry list_releases "$WORK/releases.jsonl" || fail "could not list the releases of ${REPO}"
        TAG=$(php "$ENGINE" newest-release <"$WORK/releases.jsonl") || fail "could not pick the newest stable release of ${REPO}"
        log "the newest stable release of ${REPO} is ${TAG}"
    fi
    # Resolved once: every later step reads these, never the tag, which can be moved or re-pushed.
    retry tag_commit || fail "could not resolve ${REPO}@${TAG} to a commit"
    retry image_digest || fail "could not resolve ${IMAGE_REPO}:${TAG#v} to a digest: has the release published its image?"
    IMAGE="${IMAGE_REPO}:${TAG#v}@${DIGEST}"
    log "${TAG} is commit ${COMMIT}, image ${IMAGE}"
}

# --- The specs -------------------------------------------------------------------

# The release's own YAML parser reads the file next, and the engine checks what it made, so this
# asks only that something arrived: any layout of a valid document passes.
fetch_spec() {
    gh api -H 'Accept: application/vnd.github.raw' "repos/${REPO}/contents/docs/${1}.yaml?ref=${COMMIT}" >"$2" &&
        [ -s "$2" ]
}

# to_json <yaml> <json>: offline, in the release image, so the reader is the writer. What the image
# prints is the release's, so it goes through raw/ like the harness's.
to_json() {
    if docker run --rm -i --network none --entrypoint python "$IMAGE" \
        -c 'import json, sys, yaml; json.dump(yaml.safe_load(sys.stdin), sys.stdout, indent=1, default=str)' \
        <"$1" >"$2" 2>"$WORK/raw/to-json.log"; then
        return 0
    fi
    publish to-json.log
    fail "could not convert $1 to JSON in ${IMAGE}; the image's output is above"
}

# synthesize-spec <json> <name>: a path no server serves, added to a converted spec. Added to the
# parsed document rather than its YAML, so no way of writing the YAML can make it fail or misplace it.
cmd_synthesize_spec() {
    [ $# -eq 2 ] || fail "usage: scripts/contract-drift.sh synthesize-spec <json> <name>"
    php -r '
        [, $file, $name] = $argv;
        $spec = json_decode((string) file_get_contents($file));
        if (!(($spec ?? null)->paths ?? null) instanceof stdClass) {
            fwrite(STDERR, "{$file} is not a spec with a paths object to add a synthetic path to\n");
            exit(1);
        }
        $spec->paths->{"/{$name}/"} = (object) ["get" => (object) [
            "operationId" => $name,
            "responses" => (object) ["200" => (object) ["description" => "Added by scripts/contract-drift.sh; no server serves it."]],
        ]];
        $flags = JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_PRESERVE_ZERO_FRACTION | JSON_THROW_ON_ERROR;
        file_put_contents($file, json_encode($spec, $flags) . "\n") !== false || exit(1);
    ' "$1" "$2" || fail "could not add a synthetic path to $1"
}

# --- The fixtures ----------------------------------------------------------------

# synthesize-fixture <fixtures> <name>: one field the server never sent, in the body of the first
# captured response (in path order) whose body is an object, so it needs no particular endpoint or
# envelope. The manifest's hash moves with it, as a capture's would.
cmd_synthesize_fixture() {
    [ $# -eq 2 ] || fail "usage: scripts/contract-drift.sh synthesize-fixture <fixtures-dir> <name>"
    php -r '
        $dir = rtrim($argv[1], "/");
        $field = str_replace("-", "_", $argv[2]);
        $files = [];
        if (is_dir($dir)) {
            foreach (new RecursiveIteratorIterator(new RecursiveDirectoryIterator($dir, FilesystemIterator::SKIP_DOTS)) as $file) {
                $relative = substr($file->getPathname(), strlen($dir) + 1);
                if ($file->isFile() && $relative !== "manifest.json") {
                    $files[] = $relative;
                }
            }
        }
        sort($files);
        foreach ($files as $relative) {
            $fixture = json_decode((string) file_get_contents("{$dir}/{$relative}"));
            if (!(($fixture->response ?? null)->body ?? null) instanceof stdClass) {
                continue;
            }
            $fixture->response->body->{$field} = true;
            $flags = JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_PRESERVE_ZERO_FRACTION;
            file_put_contents("{$dir}/{$relative}", json_encode($fixture, $flags) . "\n");
            $manifest = json_decode((string) file_get_contents("{$dir}/manifest.json"));
            $manifest->fixtures->{$relative} = "sha256:" . hash_file("sha256", "{$dir}/{$relative}");
            file_put_contents("{$dir}/manifest.json", json_encode($manifest, $flags) . "\n");
            exit(0);
        }
        fwrite(STDERR, "{$dir} holds no captured response with an object body to add a synthetic field to\n");
        exit(1);
    ' "$1" "$2" || fail "could not add a synthetic field to $1"
}

# up_harness: boot a harness on the release's image, setting HARNESS_UP to 1 when it is up. Exit 3
# from it is the contract moving, kept as a finding (HARNESS_UP stays empty); anything else is a
# failed run. It answers through a variable, not its status: a function called as an `if`
# condition runs with set -e off.
up_harness() {
    HARNESS_UP=
    OCTONOMY_HARNESS_IMAGE=$IMAGE
    OCTONOMY_HARNESS_PREFIX="${OCTONOMY_HARNESS_PREFIX:-octonomy-php-drift}"
    OCTONOMY_HARNESS_ENV_FILE="$WORK/harness.env"
    export OCTONOMY_HARNESS_IMAGE OCTONOMY_HARNESS_PREFIX OCTONOMY_HARNESS_ENV_FILE
    BOOTED=1
    # GITHUB_ACTIONS is emptied so the harness writes plain lines: its annotations would be replayed
    # with workflow commands stopped anyway, and this script annotates what matters itself.
    if GITHUB_ACTIONS='' "$HARNESS" up >"$WORK/raw/harness.log" 2>&1; then
        _status=0
    else
        _status=$?
    fi
    publish harness.log
    case "$_status" in
        0) ;;
        3)
            log "the harness stopped on the server's answer; reporting it as a finding"
            finding "$WORK/harness.log" "$WORK/upstream/capture-error.txt"
            return 0
            ;;
        *) fail "the harness could not boot ${IMAGE} (exit ${_status}); its log is above" ;;
    esac
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        # The same masking as ci.yml's integration job, for anything later steps print.
        while IFS= read -r _line; do
            case "${_line%%=*}" in
                *_TOKEN) printf '::add-mask::%s\n' "${_line#*=}" ;;
            esac
        done <"$OCTONOMY_HARNESS_ENV_FILE"
    fi
    HARNESS_UP=1
}

# Capture into the work dir. A capture that stopped on the server's answer (exit 3) is a finding: it
# stops on any status or shape a conforming server would not return, which is what a moved contract
# looks like. Any other failure is a failed run.
capture() {
    up_harness
    if [ -n "$HARNESS_UP" ]; then
        if (
            set -a
            . "$OCTONOMY_HARNESS_ENV_FILE"
            set +a
            GITHUB_ACTIONS='' php "$ROOT/scripts/capture-fixtures.php" "$WORK/upstream/fixtures"
        ) >"$WORK/raw/capture.log" 2>&1; then
            _status=0
        else
            _status=$?
        fi
        publish capture.log
        case "$_status" in
            0) ;;
            3)
                log "the capture stopped on the server's answer; reporting it as a finding"
                finding "$WORK/capture.log" "$WORK/upstream/capture-error.txt"
                rm -rf "$WORK/upstream/fixtures"
                ;;
            *) fail "the capture failed (exit ${_status}) for a reason other than the server's answer; its log is above" ;;
        esac
    fi
    "$HARNESS" down
    BOOTED=
}

# --- The run ---------------------------------------------------------------------

# Every exit from `run` comes through here. RESULT is set only once a comparison has completed and
# its report is written, so anything that stops the run before that, `set -e` included, reports
# "could not compare" (2) and never drift (1). It is a variable, not a file, so nothing left in a
# directory can stand in for it.
finish() {
    if [ -n "${BOOTED:-}" ]; then
        "$HARNESS" down >/dev/null 2>&1 || true
    fi
    if [ -n "${WORK:-}" ]; then
        rm -rf "$WORK/raw"
    fi
    exit "${RESULT:-2}"
}

# compare <baseline> <side> <report>: the engine's verdict, as a number, without set -e ending the
# run on drift. The report is written beside its place and moved in only with a verdict, so a
# report that is there is whole; the engine fails (2) rather than leave one partly written.
compare() {
    rm -f "$3"
    if php "$ENGINE" compare "$1" "$2" >"$3.partial"; then
        VERDICT=0
    else
        VERDICT=$?
    fi
    if [ "$VERDICT" -le 1 ]; then
        mv "$3.partial" "$3"
    else
        rm -f "$3.partial"
    fi
}

# The canary compares two copies of the release's side, one untouched and one with a synthetic
# change in each half, so no real finding (and no cap on how many are listed) can hide either. When
# the capture stopped, the corpus stands in for the fixtures.
canary() {
    rm -rf "$WORK/canary-base" "$WORK/canary"
    cp -R "$WORK/upstream" "$WORK/canary-base"
    if [ ! -d "$WORK/canary-base/fixtures" ]; then
        rm -f "$WORK/canary-base/capture-error.txt"
        cp -RL "$WORK/baseline/fixtures" "$WORK/canary-base/fixtures"
    fi
    cp -R "$WORK/canary-base" "$WORK/canary"
    cmd_synthesize_spec "$WORK/canary/openapi-v2.json" "$CANARY"
    cmd_synthesize_fixture "$WORK/canary/fixtures" "$CANARY"
    compare "$WORK/canary-base" "$WORK/canary" "$WORK/canary.md"
    [ "$VERDICT" -eq 1 ] || fail "the gate's canary: a synthetic change compared as exit ${VERDICT}, not as drift, so a clean answer from this gate cannot be trusted"
    grep -qF "/${CANARY}/" "$WORK/canary.md" || fail "the gate's canary: the report does not name the synthetic path /${CANARY}/"
    grep -qF "$(printf '%s' "$CANARY" | tr - _)" "$WORK/canary.md" ||
        fail "the gate's canary: the report does not name the synthetic fixture field"
    log "canary: the gate still reports a synthetic spec change and a synthetic fixture change"
}

inside_repository() {
    case "$1/" in
        "$ROOT/"*) fail "the work dir $1 is inside the repository; the gate never writes there" ;;
    esac
}

cmd_run() {
    # First, so that even a work dir that cannot be made exits 2 and never 1.
    trap finish EXIT
    [ $# -eq 1 ] || fail "usage: scripts/contract-drift.sh run <work-dir>"
    # The parent is resolved through its symlinks before anything is made, so a path that leads into
    # the repository is refused before it is created. The work dir itself must be new or empty, so
    # no file or symlink in it predates the run.
    _name=$(basename -- "$1")
    case "$_name" in
        '' | . | .. | /) fail "the work dir '$1' must name a new directory" ;;
    esac
    _parent=$(cd -- "$(dirname -- "$1")" 2>/dev/null && pwd -P) ||
        fail "could not create the work dir $1: its parent is not a directory"
    _work="${_parent%/}/${_name}"
    inside_repository "$_work"
    if [ -d "$_work" ] && [ ! -L "$_work" ]; then
        _entries=$(ls -A "$_work") || fail "could not read the work dir $1"
        [ -z "$_entries" ] || fail "the work dir $1 is not empty; give the gate a new or empty one"
    else
        mkdir -m 700 "$_work" 2>/dev/null || fail "could not create the work dir $1"
    fi
    WORK=$_work
    mkdir -m 700 "$WORK/raw" "$WORK/raw/tmp"
    # Every temporary file of the run, the harness's response bodies included, is made in here, so
    # none can land in the repository through an inherited TMPDIR, and exit removes them all.
    TMPDIR="$WORK/raw/tmp"
    export TMPDIR
    require php docker gh
    case "${OCTONOMY_DRIFT_SYNTHETIC:-}" in
        '' | none) SYNTHETIC_KIND= ;;
        spec | fixture) SYNTHETIC_KIND=$OCTONOMY_DRIFT_SYNTHETIC ;;
        *) fail "OCTONOMY_DRIFT_SYNTHETIC must be spec, fixture or none; the value given is none of them" ;;
    esac

    resolve
    php "$ENGINE" baseline "$ROOT" "$WORK/baseline" || fail "could not lay out the vendored baseline"
    mkdir -p "$WORK/upstream"
    printf '{"tag":"%s","commit":"%s","image":"%s","synthetic":"%s"}\n' \
        "$TAG" "$COMMIT" "$IMAGE" "$SYNTHETIC_KIND" >"$WORK/upstream/source.json"
    for _spec in openapi openapi-v2; do
        retry fetch_spec "$_spec" "$WORK/upstream/${_spec}.yaml" ||
            fail "could not fetch docs/${_spec}.yaml from ${REPO}@${COMMIT}"
    done
    for _spec in openapi openapi-v2; do
        to_json "$WORK/baseline/${_spec}.yaml" "$WORK/baseline/${_spec}.json"
        to_json "$WORK/upstream/${_spec}.yaml" "$WORK/upstream/${_spec}.json"
    done
    if [ "$SYNTHETIC_KIND" = spec ]; then
        cmd_synthesize_spec "$WORK/upstream/openapi-v2.json" "$SYNTHETIC"
    fi

    capture
    if [ "$SYNTHETIC_KIND" = fixture ]; then
        [ -d "$WORK/upstream/fixtures" ] || fail "the capture stopped, so there is no fixture to add a synthetic change to"
        cmd_synthesize_fixture "$WORK/upstream/fixtures" "$SYNTHETIC"
    fi

    canary
    compare "$WORK/baseline" "$WORK/upstream" "$WORK/report.md"
    [ "$VERDICT" -le 1 ] || fail "the comparison could not be made; the reason is above"
    RESULT=$VERDICT
    if [ "$VERDICT" -eq 1 ]; then
        log "drift: ${TAG} differs from the baseline; see $WORK/report.md"
    else
        log "no drift: ${TAG} matches the baseline"
    fi
}

# --- The issue -------------------------------------------------------------------

# report-issue <report>: one open issue per baseline. The report's first line names it. A run whose
# report is already on that issue, word for word, adds nothing, so a weekly run against an unchanged
# release stays quiet; a different report (a newer release, another finding) becomes a comment.
cmd_report_issue() {
    [ $# -eq 1 ] || fail "usage: scripts/contract-drift.sh report-issue <report>"
    require gh jq php
    _report=$1
    _repo="${GITHUB_REPOSITORY:-}"
    [ -n "$_repo" ] || fail "GITHUB_REPOSITORY must name the repository to open the issue in"
    # The issue is found by this line, which opens its body, and never by its title, which anyone can
    # edit. It names the baseline and whether the run was synthetic.
    _key=$(sed -n '1{/^<!-- contract-drift-issue-title: .* -->$/p;}' "$_report")
    [ -n "$_key" ] || fail "$_report does not start with a contract-drift-issue-title line"
    _title=$(printf '%s\n' "$_key" | sed 's/^<!-- contract-drift-issue-title: \(.*\) -->$/\1/')
    _fingerprint=$(php -r 'echo hash_file("sha256", $argv[1]);' "$_report")
    _marker="<!-- contract-drift-fingerprint: ${_fingerprint} -->"

    # Text whatever bytes a quoted response held, since GitHub refuses a body that is not UTF-8, and
    # cut to fit: an issue body holds 65,536 characters. The cut is by bytes, backed off to a
    # character boundary, so it holds for any report.
    _body="${_report}.issue.md"
    php -r '
        $report = file_get_contents($argv[1]);
        if ($report === false) {
            exit(1);
        }
        $report = (string) json_decode(json_encode($report, JSON_INVALID_UTF8_SUBSTITUTE | JSON_THROW_ON_ERROR));
        if (strlen($report) > 60000) {
            $cut = 60000;
            while ($cut > 0 && (ord($report[$cut]) & 0xC0) === 0x80) {
                $cut--;
            }
            $report = substr($report, 0, $cut) . "\n\n…cut to fit an issue. The run'\''s report artifact holds all of it.\n";
        }
        echo $report;
    ' "$_report" >"$_body" || fail "could not make an issue body of $_report"
    if [ -n "${GITHUB_RUN_ID:-}" ]; then
        printf '\nFound by [this run](%s/%s/actions/runs/%s).\n' "${GITHUB_SERVER_URL:-https://github.com}" "$_repo" "$GITHUB_RUN_ID" >>"$_body"
    fi
    printf '\n%s\n' "$_marker" >>"$_body"

    gh label create "$LABEL" --repo "$_repo" --color D93F0B --force \
        --description "The server moved away from the vendored contract baseline (scripts/contract-drift.sh)" >/dev/null
    # Every page, and each gh answer held in a file before it is read: piped straight into jq or
    # grep, a failed call would read as "no open issue" or "not reported yet" and file a duplicate.
    _open="${_report}.open.json"
    gh api --paginate "repos/${_repo}/issues?labels=${LABEL}&state=open&per_page=100" >"$_open" ||
        fail "could not list the open ${LABEL} issues in ${_repo}"
    _number=$(jq -rs --arg key "$_key" \
        '[.[][] | select(.pull_request == null) | select((.body // "") | startswith($key)) | .number] | min // empty' "$_open") ||
        fail "could not read the open ${LABEL} issues in ${_repo}"
    if [ -z "$_number" ]; then
        gh issue create --repo "$_repo" --title "$_title" --label "$LABEL" --body-file "$_body"
        return
    fi
    # Only what the issue's author wrote counts as reported: that is this job, which opened it, and a
    # comment anyone else posts with a fingerprint in it must not silence a new report.
    _author=$(jq -rs --argjson number "$_number" '.[][] | select(.number == $number) | .user.login // empty' "$_open") ||
        fail "could not read #${_number} in ${_repo}"
    _comments="${_report}.comments.json"
    gh api --paginate "repos/${_repo}/issues/${_number}/comments?per_page=100" >"$_comments" ||
        fail "could not read the comments on #${_number} in ${_repo}"
    # Each step's status is its own (sh has no pipefail), and line endings are made \n so the marker
    # matches as a whole line.
    _seen="${_report}.seen.txt"
    jq -rs --argjson number "$_number" '.[][] | select(.number == $number) | .body // ""' "$_open" >"$_seen.crlf" &&
        jq -rs --arg author "$_author" '.[][] | select(.user.login == $author) | .body // ""' "$_comments" >>"$_seen.crlf" ||
        fail "could not read #${_number} in ${_repo}"
    tr -d '\r' <"$_seen.crlf" >"$_seen"
    if grep -qxF "$_marker" "$_seen"; then
        log "#${_number} already holds this report; nothing to add"
        return
    fi
    gh issue comment "$_number" --repo "$_repo" --body-file "$_body"
}

_command="${1:-}"
[ $# -eq 0 ] || shift
case "$_command" in
    run) cmd_run "$@" ;;
    report-issue) cmd_report_issue "$@" ;;
    synthesize-spec) cmd_synthesize_spec "$@" ;;
    synthesize-fixture) cmd_synthesize_fixture "$@" ;;
    *) fail "unknown command '${_command}' (expected: run, report-issue, synthesize-spec, synthesize-fixture)" ;;
esac

#!/bin/sh
# The contract drift gate (#31): has the newest stable Octonomy release moved away from the contract
# this SDK is written against?
#
# Usage:
#   scripts/contract-drift.sh run <work-dir>          # check, writing <work-dir>/report.md
#   scripts/contract-drift.sh report-issue <report>   # open the drift issue, or update the open one (CI)
#   scripts/contract-drift.sh synthesize-spec <yaml> <name>        # add the path /<name>/, in place
#   scripts/contract-drift.sh synthesize-fixture <fixtures> <name> # add the field <name>, in place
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
# THE CANARY. Before trusting a clean answer, `run` proves the gate can still give a dirty one: it
# copies the release's side, adds a synthetic path to its v2 spec and a synthetic field to one
# fixture, and requires the comparison to name both. A comparison that silently stopped reading
# half its input would otherwise stay green every week, and a permanently green broken gate looks
# exactly like a working one.
#
# THE BASELINE NEVER MOVES HERE. Nothing below writes into the repository. Moving the pin, the
# specs and the corpus is a reviewed PR, which also names the tag in docs/versioning.md.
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

ROOT=$(cd "$(dirname "$0")/.." && pwd)
ENGINE="$ROOT/scripts/contract-drift.php"
HARNESS="$ROOT/scripts/octonomy-harness.sh"

REPO="${OCTONOMY_DRIFT_REPO:-octoverse-id/octonomy}"
IMAGE_REPO="${OCTONOMY_DRIFT_IMAGE_REPO:-ghcr.io/octoverse-id/octonomy}"
ATTEMPTS="${OCTONOMY_DRIFT_ATTEMPTS:-3}"
RETRY_SLEEP="${OCTONOMY_DRIFT_RETRY_SLEEP:-5}"
LABEL=contract-drift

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
        printf '%s\n' "$OCTONOMY_DRIFT_TAG" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$' ||
            fail "OCTONOMY_DRIFT_TAG must be a vX.Y.Z release tag (got '${OCTONOMY_DRIFT_TAG}')"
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

fetch_spec() {
    gh api -H 'Accept: application/vnd.github.raw' "repos/${REPO}/contents/docs/${1}.yaml?ref=${COMMIT}" >"$2" &&
        grep -q '^openapi:' "$2"
}

# to_json <yaml> <json>: offline, in the release image, so the reader is the writer.
to_json() {
    docker run --rm -i --network none --entrypoint python "$IMAGE" \
        -c 'import json, sys, yaml; json.dump(yaml.safe_load(sys.stdin), sys.stdout, indent=1, default=str)' \
        <"$1" >"$2" || fail "could not convert $1 to JSON in ${IMAGE}"
}

# synthesize-spec <yaml> <name>: a path no server serves, directly under `paths:`.
cmd_synthesize_spec() {
    [ $# -eq 2 ] || fail "usage: scripts/contract-drift.sh synthesize-spec <yaml> <name>"
    awk -v name="$2" '
        { print }
        $0 == "paths:" && !done {
            print "  /" name "/:"
            print "    get:"
            print "      operationId: " name
            print "      responses:"
            print "        '\''200'\'':"
            print "          description: Added by scripts/contract-drift.sh; no server serves it."
            done = 1
        }
        END { exit done ? 0 : 1 }
    ' "$1" >"$1.synthetic" || {
        rm -f "$1.synthetic"
        fail "$1 has no top-level 'paths:' line to add a synthetic path under"
    }
    mv "$1.synthetic" "$1"
}

# --- The fixtures ----------------------------------------------------------------

# synthesize-fixture <fixtures> <name>: one field the server never sent, in one captured response.
cmd_synthesize_fixture() {
    [ $# -eq 2 ] || fail "usage: scripts/contract-drift.sh synthesize-fixture <fixtures-dir> <name>"
    php -r '
        $file = $argv[1] . "/v2/tags/get.json";
        $fixture = is_file($file) ? json_decode((string) file_get_contents($file)) : null;
        if (!($fixture->response->body->data ?? null) instanceof stdClass) {
            fwrite(STDERR, "{$file} has no response.body.data object to add a synthetic field to\n");
            exit(1);
        }
        $fixture->response->body->data->{$argv[2]} = true;
        file_put_contents($file, json_encode($fixture, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_PRESERVE_ZERO_FRACTION) . "\n");
    ' "$1" "$(printf '%s' "$2" | tr - _)" || fail "could not add a synthetic field to $1"
}

# Boot a harness on the release's image and capture into the work dir. A capture that stops is a
# finding, not a failed run: capture-fixtures.php stops on any status a conforming server would not
# return, which is what a moved contract looks like. A harness that cannot boot is a failed run.
capture() {
    OCTONOMY_HARNESS_IMAGE=$IMAGE
    OCTONOMY_HARNESS_PREFIX="${OCTONOMY_HARNESS_PREFIX:-octonomy-php-drift}"
    OCTONOMY_HARNESS_ENV_FILE="$WORK/harness.env"
    export OCTONOMY_HARNESS_IMAGE OCTONOMY_HARNESS_PREFIX OCTONOMY_HARNESS_ENV_FILE
    BOOTED=1
    "$HARNESS" up || fail "the harness could not boot ${IMAGE}; its log is above"
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        # The same masking as ci.yml's integration job: the server is ephemeral, but a token in a
        # job log is still a leak.
        while IFS= read -r _line; do
            case "${_line%%=*}" in
                *_TOKEN) printf '::add-mask::%s\n' "${_line#*=}" ;;
            esac
        done <"$OCTONOMY_HARNESS_ENV_FILE"
    fi
    if (
        set -a
        . "$OCTONOMY_HARNESS_ENV_FILE"
        set +a
        php "$ROOT/scripts/capture-fixtures.php" "$WORK/upstream/fixtures"
    ) 2>"$WORK/capture.log"; then
        cat "$WORK/capture.log" >&2
    else
        cat "$WORK/capture.log" >&2
        log "the capture stopped; reporting it as a finding"
        tail -n 40 "$WORK/capture.log" >"$WORK/upstream/capture-error.txt"
        rm -rf "$WORK/upstream/fixtures"
    fi
    "$HARNESS" down
    BOOTED=
}

# --- The run ---------------------------------------------------------------------

# Every exit from `run` comes through here. Only a comparison that completed writes $WORK/status, so
# anything that stops the run before that, `set -e` included, reports "could not compare" (2) and
# never drift (1).
finish() {
    if [ -n "${BOOTED:-}" ]; then
        "$HARNESS" down >/dev/null 2>&1 || true
    fi
    if [ -f "$WORK/status" ]; then
        exit "$(cat "$WORK/status")"
    fi
    exit 2
}

# compare <dir> <report>: the engine's verdict, as a number, without set -e ending the run on drift.
compare() {
    if php "$ENGINE" compare "$WORK/baseline" "$1" >"$2"; then
        VERDICT=0
    else
        VERDICT=$?
    fi
}

canary() {
    rm -rf "$WORK/canary"
    cp -R "$WORK/upstream" "$WORK/canary"
    cmd_synthesize_spec "$WORK/canary/openapi-v2.yaml" "$CANARY"
    to_json "$WORK/canary/openapi-v2.yaml" "$WORK/canary/openapi-v2.json"
    if [ -d "$WORK/canary/fixtures" ]; then
        cmd_synthesize_fixture "$WORK/canary/fixtures" "$CANARY"
    fi
    compare "$WORK/canary" "$WORK/canary.md"
    [ "$VERDICT" -eq 1 ] || fail "the gate's canary: a synthetic change compared as exit ${VERDICT}, not as drift, so a clean answer from this gate cannot be trusted"
    grep -qF "/${CANARY}/" "$WORK/canary.md" || fail "the gate's canary: the report does not name the synthetic path /${CANARY}/"
    if [ -d "$WORK/canary/fixtures" ]; then
        grep -qF "$(printf '%s' "$CANARY" | tr - _)" "$WORK/canary.md" ||
            fail "the gate's canary: the report does not name the synthetic fixture field"
    fi
    log "canary: the gate still reports a synthetic spec change and a synthetic fixture change"
}

cmd_run() {
    [ $# -eq 1 ] || fail "usage: scripts/contract-drift.sh run <work-dir>"
    mkdir -p "$1"
    WORK=$(cd "$1" && pwd)
    rm -rf "$WORK/status" "$WORK/report.md" "$WORK/baseline" "$WORK/upstream" "$WORK/canary" "$WORK/canary.md"
    trap finish EXIT
    require php docker gh
    case "${OCTONOMY_DRIFT_SYNTHETIC:-}" in
        '' | none) SYNTHETIC_KIND= ;;
        spec | fixture) SYNTHETIC_KIND=$OCTONOMY_DRIFT_SYNTHETIC ;;
        *) fail "OCTONOMY_DRIFT_SYNTHETIC must be spec, fixture or none (got '${OCTONOMY_DRIFT_SYNTHETIC}')" ;;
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
    if [ "$SYNTHETIC_KIND" = spec ]; then
        cmd_synthesize_spec "$WORK/upstream/openapi-v2.yaml" "$SYNTHETIC"
    fi
    for _spec in openapi openapi-v2; do
        to_json "$WORK/baseline/${_spec}.yaml" "$WORK/baseline/${_spec}.json"
        to_json "$WORK/upstream/${_spec}.yaml" "$WORK/upstream/${_spec}.json"
    done

    capture
    if [ "$SYNTHETIC_KIND" = fixture ]; then
        [ -d "$WORK/upstream/fixtures" ] || fail "the capture stopped, so there is no fixture to add a synthetic change to"
        cmd_synthesize_fixture "$WORK/upstream/fixtures" "$SYNTHETIC"
    fi

    canary
    compare "$WORK/upstream" "$WORK/report.md"
    [ "$VERDICT" -le 1 ] || fail "the comparison could not be made; the reason is above"
    printf '%s\n' "$VERDICT" >"$WORK/status"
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
    _title=$(sed -n '1s/^<!-- contract-drift-issue-title: \(.*\) -->$/\1/p' "$_report")
    [ -n "$_title" ] || fail "$_report does not start with a contract-drift-issue-title line"
    _fingerprint=$(php -r 'echo hash_file("sha256", $argv[1]);' "$_report")
    _marker="<!-- contract-drift-fingerprint: ${_fingerprint} -->"

    # The report goes in whole when it fits; an issue body holds 65,536 characters.
    _body="${_report}.issue.md"
    php -r '
        $report = (string) file_get_contents($argv[1]);
        if (preg_match("/\\A.{60000}(?=.)/su", $report, $head) === 1) {
            $report = $head[0] . "\n\n…cut to fit an issue. The run'\''s report artifact holds all of it.\n";
        }
        echo $report;
    ' "$_report" >"$_body"
    if [ -n "${GITHUB_RUN_ID:-}" ]; then
        printf '\nFound by [this run](%s/%s/actions/runs/%s).\n' "${GITHUB_SERVER_URL:-https://github.com}" "$_repo" "$GITHUB_RUN_ID" >>"$_body"
    fi
    printf '\n%s\n' "$_marker" >>"$_body"

    gh label create "$LABEL" --repo "$_repo" --color D93F0B --force \
        --description "The server moved away from the vendored contract baseline (scripts/contract-drift.sh)" >/dev/null
    # Each gh answer is held before it is read: piped straight into jq or grep, a failed call would
    # read as "no open issue" or "not reported yet" and file a duplicate.
    _open=$(gh issue list --repo "$_repo" --label "$LABEL" --state open --limit 100 --json number,title) ||
        fail "could not list the open ${LABEL} issues in ${_repo}"
    _number=$(printf '%s\n' "$_open" | jq -r --arg title "$_title" 'map(select(.title == $title)) | first | .number // empty') ||
        fail "could not read the open ${LABEL} issues in ${_repo}"
    if [ -z "$_number" ]; then
        gh issue create --repo "$_repo" --title "$_title" --label "$LABEL" --body-file "$_body"
        return
    fi
    _seen=$(gh issue view "$_number" --repo "$_repo" --json body,comments --jq '.body, .comments[].body') ||
        fail "could not read #${_number} in ${_repo}"
    if printf '%s\n' "$_seen" | grep -qF "$_marker"; then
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

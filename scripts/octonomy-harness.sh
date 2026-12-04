#!/bin/sh
# Reusable Octonomy container harness.
#
# Boots a real Octonomy server (Postgres + the published GHCR image), applies
# migrations, mints service tokens, asserts the environment is genuinely usable,
# seeds a known corpus of rows -- then writes the resulting credentials to an
# env file that both SDK version lines source.
#
# `docker run` alone is not enough. Every step below exists because omitting it
# produces an environment that looks healthy and silently fails, or worse,
# passes tests vacuously. The comments name which one.
#
# Usage:
#   scripts/octonomy-harness.sh up      # boot, verify, seed, write the env file
#                                       # (exit 3: the server answered off-contract)
#   scripts/octonomy-harness.sh down    # tear down containers, network, env file
#   scripts/octonomy-harness.sh logs    # dump container logs
#   scripts/octonomy-harness.sh env     # print the env file path
#   scripts/octonomy-harness.sh status  # exit 0 up, 1 down, 2 held by another env file
#   scripts/octonomy-harness.sh stop-db # stop the database, leaving Octonomy up
#                                       # but not ready (fixture capture only)
#
# POSIX sh on purpose: the PHP 8.2+ line on main and the PHP 7.4 compat line
# both invoke this, as do the test suite and the developer-facing dev-server bin
# (scripts/octonomy-dev-server), and none of them may grow a bootstrap of its own.
#
# PROVENANCE. Ported from octonomy-go/scripts/octonomy-harness.sh at 6770494
# (2026-09-17). The fork is deliberate: one copy here serves both this repo's
# tests and the Composer bin, which cannot reach into a sibling repository. The
# cost is drift, so changes to the shared parts (boot, gates, grants) should be
# offered upstream. What is NOT upstream, and should not be mistaken for drift:
#   * the image is pinned by digest, and an unpinned override is refused
#   * the container prefix defaults to octonomy-php-harness, so this harness
#     never removes a Go harness running on the same machine
#   * seed_corpus, which writes the rows the suites and fixture capture read
#   * status, which scripts/octonomy-dev-server runs to decide whether it may boot
#   * exit 3 from `up` when the server answered but not as a conforming one would
#     (contract_fail), which scripts/contract-drift.sh reports as drift
#   * the server's port is published on 127.0.0.1 only, and Postgres keeps its
#     data on a tmpfs, so no Docker volume is ever created (#82). Both are fixes
#     to shared parts, so offer them upstream.

set -eu

# --- Configuration -------------------------------------------------------------
# Every value is overridable so a caller can run two harnesses side by side, but
# the defaults are what CI uses.

# Pinned by DIGEST, not by tag. A tag is a mutable pointer: `:latest` and
# `:edge` both exist in this registry and move on every release, and even a
# version tag like `:3.2.1` can be re-pushed. A digest names exactly one image,
# so a green run stays reproducible. The `:3.2.1` in the reference is for the
# reader only -- when a reference carries both, Docker resolves the digest and
# ignores the tag.
#
# To move the pin: pull the new release, read its digest with
#   docker inspect --format '{{index .RepoDigests 0}}' ghcr.io/octoverse-id/octonomy:<version>
# and replace both halves below together.
#
# 3.2.1 is a FLOOR, not just a refresh. It is the first release in which
# GET /tags carries an ORDER BY (upstream octonomy#162): before it, the list
# annotates usage_count, which makes the query a GROUP BY, and Django drops
# Meta.ordering from aggregate queries -- so LIMIT/OFFSET over it was undefined
# and a tags walk could repeat or miss rows with no concurrent writes at all.
# octonomy-go's TestIntegration_TagsListPagesInATotalOrder asserts the fix, and
# is built so a pre-3.2.1 server is expected to fail it rather than pass
# vacuously (an unordered query is undefined, not adversarial, so no fixture can
# force that on every run -- 3.1.0 was verified to fail it). Any paged read this
# repo's suites or fixture capture make inherits the same floor.
HARNESS_IMAGE="${OCTONOMY_HARNESS_IMAGE:-ghcr.io/octoverse-id/octonomy:3.2.1@sha256:776dca5f1a5a71e7eee4b389ade7b6c53e4db46bc5f9713384463853a281f137}"
# Postgres is pinned the same way, for the same reason: `postgres:16` moves on
# every 16.x patch, and a database that changes underneath a green run is still
# a run nobody can reproduce. Both pins are enforced by require_pinned_images.
POSTGRES_IMAGE="${OCTONOMY_HARNESS_POSTGRES_IMAGE:-postgres:16@sha256:ca0bd484cb98bf4b24eb1010e73fb3fcbd6714d240fbc1a10eea5b7dbecb641d}"

# Not upstream's `octonomy-harness`: `up` begins by force-removing every
# container under its prefix, so sharing one would make booting this harness
# silently destroy a Go harness someone is using. The port still defaults to the
# same 8000, so running both at once needs OCTONOMY_HARNESS_PORT -- and a clash
# there fails loudly at `docker run -p` rather than removing anything.
PREFIX="${OCTONOMY_HARNESS_PREFIX:-octonomy-php-harness}"
NET="${PREFIX}-net"
DB="${PREFIX}-db"
APP="${PREFIX}-app"

PORT="${OCTONOMY_HARNESS_PORT:-8000}"
BASE_URL="http://127.0.0.1:${PORT}"

ENV_FILE="${OCTONOMY_HARNESS_ENV_FILE:-.octonomy-harness.env}"

# Bounded readiness, in two parts. Both are needed for the ceiling to be real.
#
# READY_TIMEOUT is a true wall-clock ceiling per gate: the loops below run
# against a deadline, not an attempt count, so a slow probe eats into the budget
# instead of silently extending it. (An attempt-based loop advertising
# ATTEMPTS*INTERVAL is wrong the moment a probe takes longer than the interval.)
# Each probe and each inter-probe sleep is clamped to the remaining budget, so
# the gate cannot overshoot by a trailing probe either.
#
# PROBE_TIMEOUT bounds each individual probe. Without it a single request can
# block forever and the deadline is never re-evaluated -- a server that accepts
# the TCP connection but never completes the response does exactly that (a
# wedged gunicorn worker, or a stalled cursor inside /health/ready, which is all
# that view does). Verified: an unbounded `curl` against such a socket was still
# waiting when killed, while `--max-time` returns exit 28 on schedule. Note the
# ordinary startup window is NOT this case -- Docker's published port resets the
# connection until the app binds, so the loop advances normally.
#
# The poll interval is a sleep *between* probes; no gate is ever a blind
# `sleep N && assume up`.
READY_TIMEOUT="${OCTONOMY_HARNESS_READY_TIMEOUT:-120}"
READY_INTERVAL="${OCTONOMY_HARNESS_READY_INTERVAL:-2}"
PROBE_TIMEOUT="${OCTONOMY_HARNESS_PROBE_TIMEOUT:-5}"

# Bound for the real API calls below. Larger than a probe: a namespaced create
# also writes an audit row and an outbox event.
REQUEST_TIMEOUT="${OCTONOMY_HARNESS_REQUEST_TIMEOUT:-30}"

# Real values, not placeholders. config/settings.py:49 and :352 refuse to boot
# when DJANGO_DEBUG=false (the image default) and either the secret key or the
# token pepper is empty or still the documented local-dev default.
#
# The pepper must be IDENTICAL in the mint container and the app container:
# it salts the token hash, so a mismatch yields a token that authenticates
# nowhere, surfacing as a blanket 401 that looks like a bad token rather than a
# bad harness.
SECRET_KEY="${OCTONOMY_HARNESS_SECRET_KEY:-harness-secret-not-a-real-secret}"
TOKEN_PEPPER="${OCTONOMY_HARNESS_TOKEN_PEPPER:-harness-pepper-not-a-real-pepper}"

# The identity the SDK test suites authenticate as.
TENANT_ID="${OCTONOMY_HARNESS_TENANT_ID:-harness-tenant}"
APPLICATION_ID="${OCTONOMY_HARNESS_APPLICATION_ID:-harness-app}"
NAMESPACE_TYPE="${OCTONOMY_HARNESS_NAMESPACE_TYPE:-merchant}"
NAMESPACE_ID="${OCTONOMY_HARNESS_NAMESPACE_ID:-harness-merchant}"

# Two further merchant namespaces, each with a token holding an EXACT grant for
# it and nothing else. The wildcard token above cannot stand in for these, and
# the difference is the whole point of an isolation suite (octonomy-go#17):
#
#   * A wildcard grant matches every partition, global included
#     (grant_matches_namespace, octonomy/core/auth.py:206-213). So a suite
#     driven by it can only ever assert what the SERVER's namespace FILTER does
#     -- never what AUTHORIZATION does, because authorization never says no.
#   * An exact grant matches its own partition alone, so a merchant-A token
#     asking for merchant-B is refused rather than filtered. That is the
#     cross-merchant boundary a caller actually relies on.
#   * include_global is fail-closed against exactly this shape
#     (request_include_global, auth.py:53-67): asking for global rows widens the
#     REQUESTED set, and a token with no global authority still sees none. With a
#     wildcard token the opt-in always succeeds, so the fail-closed branch is
#     unreachable and would be tested vacuously.
#
# An exact namespace grant requires an application (create_service_token refuses
# otherwise), so both are bound to APPLICATION_ID above.
NAMESPACE_A_ID="${OCTONOMY_HARNESS_NAMESPACE_A_ID:-harness-merchant-a}"
NAMESPACE_B_ID="${OCTONOMY_HARNESS_NAMESPACE_B_ID:-harness-merchant-b}"

PG_DB=octonomy
PG_USER=octonomy
PG_PASSWORD=octonomy
DATABASE_URL="postgres://${PG_USER}:${PG_PASSWORD}@${DB}:5432/${PG_DB}"

# --- Output helpers ------------------------------------------------------------

# Through scrub (below), like every failure: a log line can quote a response.
log() { printf 'harness: %s\n' "$*" | scrub >&2; }

fail() {
    fail_with 1 "$*"
}

# The server answered, but not as a conforming one would: a status, a body or a
# count that contradicts the contract. $1 is the HTTP status received. `up` then
# exits 3 instead of 1, so a caller booting a release nobody has vetted yet
# (scripts/contract-drift.sh) can tell the contract moving from the environment
# failing. Every other caller treats any non-zero exit alike. A status of 000 is
# curl's "no answer arrived", and a 5xx the server failing to answer (its
# database gone, a crash): both are the environment, so they stay a 1.
contract_fail() {
    case "$1" in
        000 | 5??)
            shift
            fail_with 1 "$*"
            ;;
    esac
    shift
    fail_with 3 "$*"
}

fail_with() {
    _fw_status="$1"
    shift
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        printf '::error::harness: %s\n' "$*" | scrub >&2
    else
        printf 'harness: ERROR: %s\n' "$*" | scrub >&2
    fi
    exit "$_fw_status"
}

# Every token this harness has minted, removed from what passes through: a
# quoted response or a container log could otherwise carry one into a CI log
# before the env file that names them exists. mint_token has checked that each
# is A-Z a-z 0-9 _ - only, so each is a literal sed pattern.
scrub() {
    _scrub_script=
    for _scrub_token in "${SERVICE_TOKEN:-}" "${NAMESPACE_A_TOKEN:-}" "${NAMESPACE_B_TOKEN:-}"; do
        if [ -n "$_scrub_token" ]; then
            _scrub_script="${_scrub_script}s/${_scrub_token}/[redacted]/g;"
        fi
    done
    if [ -n "$_scrub_script" ]; then
        sed "$_scrub_script"
    else
        cat
    fi
}

# --- Docker plumbing -----------------------------------------------------------

require_docker() {
    command -v docker >/dev/null 2>&1 || fail "docker is not installed or not on PATH"
    docker info >/dev/null 2>&1 || fail "the docker daemon is not reachable"
}

# Hold every overridable value to a charset that is safe in all the places it
# lands unescaped: docker -e flags (word-split by $(octonomy_env_args)), JSON
# bodies, URLs, request headers, and assignments in the env file, which is
# sourced as shell. Encoding each value once per context is more machinery than
# POSIX sh makes reliable, so a value that would need encoding is refused before
# anything runs instead. Upstream does not check; every default here passes.
require_safe_config() {
    for _pair in \
        "OCTONOMY_HARNESS_PREFIX=${PREFIX}" \
        "OCTONOMY_HARNESS_SECRET_KEY=${SECRET_KEY}" \
        "OCTONOMY_HARNESS_TOKEN_PEPPER=${TOKEN_PEPPER}" \
        "OCTONOMY_HARNESS_TENANT_ID=${TENANT_ID}" \
        "OCTONOMY_HARNESS_APPLICATION_ID=${APPLICATION_ID}" \
        "OCTONOMY_HARNESS_NAMESPACE_TYPE=${NAMESPACE_TYPE}" \
        "OCTONOMY_HARNESS_NAMESPACE_ID=${NAMESPACE_ID}" \
        "OCTONOMY_HARNESS_NAMESPACE_A_ID=${NAMESPACE_A_ID}" \
        "OCTONOMY_HARNESS_NAMESPACE_B_ID=${NAMESPACE_B_ID}"; do
        case "${_pair#*=}" in
            '' | *[!A-Za-z0-9._-]*)
                # The secret key and pepper are named but never echoed: a refused
                # value is often a real generated secret, and fail() writes it to
                # stderr and, under CI, to an ::error:: annotation in the job log.
                case "${_pair%%=*}" in
                    *_SECRET_KEY | *_TOKEN_PEPPER) _got='a value that is not shown' ;;
                    *) _got="'${_pair#*=}'" ;;
                esac
                fail "${_pair%%=*} must be non-empty and use only A-Z a-z 0-9 . _ - (got ${_got}): it is written unescaped into docker flags, JSON, URLs and the sourced env file"
                ;;
        esac
    done
    for _pair in \
        "OCTONOMY_HARNESS_PORT=${PORT}" \
        "OCTONOMY_HARNESS_READY_TIMEOUT=${READY_TIMEOUT}" \
        "OCTONOMY_HARNESS_READY_INTERVAL=${READY_INTERVAL}" \
        "OCTONOMY_HARNESS_PROBE_TIMEOUT=${PROBE_TIMEOUT}" \
        "OCTONOMY_HARNESS_REQUEST_TIMEOUT=${REQUEST_TIMEOUT}"; do
        # A leading zero is refused outright, not just a zero: `00` is zero to
        # curl --max-time and pg_isready -t, both of which then mean "no limit",
        # and dash arithmetic reads `08` as malformed octal.
        case "${_pair#*=}" in
            '' | *[!0-9]* | 0*) fail "${_pair%%=*} must be a positive integer without leading zeros (got '${_pair#*=}')" ;;
        esac
    done
    [ "$PORT" -le 65535 ] || fail "OCTONOMY_HARNESS_PORT must be at most 65535 (got ${PORT})"
    # The image references reach the env file too (fixture capture records which
    # server it captured), so they get the same treatment, widened by the three
    # characters a reference needs: / : @.
    for _pair in \
        "OCTONOMY_HARNESS_IMAGE=${HARNESS_IMAGE}" \
        "OCTONOMY_HARNESS_POSTGRES_IMAGE=${POSTGRES_IMAGE}"; do
        case "${_pair#*=}" in
            '' | *[!A-Za-z0-9._/:@-]*)
                fail "${_pair%%=*} must be non-empty and use only A-Z a-z 0-9 . _ - / : @ (got '${_pair#*=}'): it is written unescaped into the sourced env file"
                ;;
        esac
    done
    # The probes and the corpus give each namespace its own rows. Two names for
    # one namespace would merge those rows, and the isolation probe would then
    # fail as "not refused", which reads as a server defect rather than a typo.
    if [ "$NAMESPACE_A_ID" = "$NAMESPACE_B_ID" ] || [ "$NAMESPACE_ID" = "$NAMESPACE_A_ID" ] ||
        [ "$NAMESPACE_ID" = "$NAMESPACE_B_ID" ]; then
        fail "OCTONOMY_HARNESS_NAMESPACE_ID, _NAMESPACE_A_ID and _NAMESPACE_B_ID must be three different namespaces"
    fi
}

# Refuse an image reference that is not pinned by digest. The defaults are; an
# override is where a moving tag creeps back in, because
# OCTONOMY_HARNESS_IMAGE=...:latest boots, goes green today, and means something
# else tomorrow. A locally built image has no registry digest at all, so
# OCTONOMY_HARNESS_ALLOW_UNPINNED=1 is the explicit, per-run way to boot one.
require_pinned_images() {
    for _image in "$HARNESS_IMAGE" "$POSTGRES_IMAGE"; do
        if printf '%s\n' "$_image" | grep -Eq '@sha256:[0-9a-f]{64}$'; then
            continue
        fi
        [ "${OCTONOMY_HARNESS_ALLOW_UNPINNED:-}" = "1" ] ||
            fail "${_image} is not pinned by digest: use <image>@sha256:<digest>, or set OCTONOMY_HARNESS_ALLOW_UNPINNED=1 to boot it anyway"
        log "WARNING: ${_image} is not pinned by digest, so this run is not reproducible"
    done
}

container_running() {
    [ -n "$(docker ps --filter "name=^${1}$" --filter status=running --format '{{.Names}}')" ]
}

# Running or not.
container_exists() {
    [ -n "$(docker ps -a --filter "name=^${1}$" --format '{{.Names}}')" ]
}

# Every Octonomy container -- the two one-shots and the long-running app -- gets
# the same settings environment. Divergence here is how a `manage.py check` that
# passes in the mint container fails in the app container.
# Prints `--tmpfs <path>` for every path the Postgres image declares a VOLUME
# (#82). Without a mount of its own there, Docker creates an anonymous volume
# that outlives the container, so every boot would leave one behind: after
# `down`, and just as much after a run killed before it could tear down. The
# paths come from the image, not from here, because they move between majors:
# postgres:16 declares /var/lib/postgresql/data, while postgres:18 declares
# /var/lib/postgresql and refuses to start with the old path mounted. Nothing
# restarts the database container, so its data never needs to outlive it.
postgres_tmpfs_args() {
    docker image inspect "$POSTGRES_IMAGE" >/dev/null 2>&1 ||
        docker pull -q "$POSTGRES_IMAGE" >/dev/null ||
        fail "could not pull ${POSTGRES_IMAGE}"
    docker image inspect -f '{{range $path, $v := .Config.Volumes}}--tmpfs {{$path}} {{end}}' "$POSTGRES_IMAGE" ||
        fail "could not read the volumes ${POSTGRES_IMAGE} declares"
}

octonomy_env_args() {
    printf '%s\n' \
        "-e" "DJANGO_SECRET_KEY=${SECRET_KEY}" \
        "-e" "SERVICE_TOKEN_PEPPER=${TOKEN_PEPPER}" \
        "-e" "DATABASE_URL=${DATABASE_URL}" \
        "-e" "ALLOWED_HOSTS=localhost,127.0.0.1,0.0.0.0" \
        "-e" "OCTONOMY_NAMESPACE_WRITE_ENABLED=true" \
        "-e" "LOG_LEVEL=WARNING"
}

# Run a one-shot management command inside the harness network.
oneshot() {
    # shellcheck disable=SC2046 # deliberate word splitting of the env flag list
    docker run --rm --network "$NET" $(octonomy_env_args) "$HARNESS_IMAGE" "$@"
}

# Mint one service token and print it on stdout. $1 is the client name; every
# remaining argument is passed to create_service_token verbatim, which is how the
# grant shape (wildcard vs exact) varies between callers.
#
# The scopes are fixed here rather than per-caller: every token this harness
# mints exists to drive the same SDK suites, and a token quietly missing
# audit:read surfaces as a 403 inside an audit assertion rather than as a
# harness fault. Narrowing one token's scopes is a deliberate change to make when
# a suite needs to assert a scope denial, not a knob to leave open.
#
# Called as `TOK="$(mint_token ...)"`: `fail` inside the command substitution
# exits the subshell non-zero, `set -e` then ends the script, and the message
# still reaches the terminal because fail writes to stderr, which is not
# captured. Logging goes to stderr for the same reason -- a log line on stdout
# would be parsed as part of the token.
mint_token() {
    _mint_name="$1"
    shift
    # Its stderr is held, not passed through: until its token is parsed nothing
    # can redact it, and a release that moved the token there would print it.
    _mint_err="$(mktemp)"
    _mint_output="$(
        oneshot python manage.py create_service_token \
            --name "$_mint_name" \
            --tenant "$TENANT_ID" \
            --scope tags:read \
            --scope tags:write \
            --scope audit:read \
            "$@" 2>"$_mint_err"
    )" || {
        _mint_lines="$(wc -l <"$_mint_err" | tr -d ' ')"
        rm -f "$_mint_err"
        fail "could not mint the service token ${_mint_name} (its error output, ${_mint_lines} lines, is not shown since it may hold the credential; run create_service_token in the image by hand to see it)"
    }
    rm -f "$_mint_err"
    _mint_token="$(printf '%s\n' "$_mint_output" | sed -n 's/^Token: //p')"
    # The output is not quoted: a release that renamed the Token: line may still
    # print the credential on another, which nothing could then redact.
    [ -n "$_mint_token" ] ||
        fail "could not find a 'Token: ' line in create_service_token's output for ${_mint_name} ($(printf '%s\n' "$_mint_output" | wc -l | tr -d ' ') lines, not shown since they may hold the credential)"
    # The token is written unquoted into the sourced env file, like every other
    # value, so it gets the same check: octo_<hex>_<token_urlsafe> today.
    case "$_mint_token" in
        *[!A-Za-z0-9_-]*) fail "the token minted for ${_mint_name} has characters outside A-Z a-z 0-9 _ -, so it cannot be written safely to the env file" ;;
    esac
    printf '%s\n' "$_mint_token"
}

dump_logs() {
    for name in "$DB" "$APP"; do
        if docker ps -a --filter "name=^${name}$" --format '{{.Names}}' | grep -q .; then
            printf '\n===== docker logs %s =====\n' "$name" >&2
            { docker logs --tail "${OCTONOMY_HARNESS_LOG_TAIL:-100}" "$name" 2>&1 || true; } | scrub >&2
        fi
    done
}

# --- Bounded gates -------------------------------------------------------------

# Seconds left before $1 (an epoch deadline). Negative once it has passed.
budget_until() { echo $(($1 - $(date +%s))); }

# The smaller of two integers.
min_int() {
    if [ "$1" -lt "$2" ]; then echo "$1"; else echo "$2"; fi
}

# Sleep at most $2 seconds, and never past the deadline in $1. Keeps the poll
# interval from being the thing that overshoots the ceiling.
sleep_within() {
    _left="$(budget_until "$1")"
    [ "$_left" -gt 0 ] || return 0
    sleep "$(min_int "$2" "$_left")"
}

wait_for_postgres() {
    log "waiting for Postgres (bound: ${READY_TIMEOUT}s)"
    deadline=$(($(date +%s) + READY_TIMEOUT))
    while :; do
        container_running "$DB" || fail "the Postgres container exited during startup"
        # Clamp the probe to the budget that is actually left. A fixed probe
        # timeout started just inside the deadline would overshoot the ceiling
        # this function just advertised. Also keeps the value >= 1: `pg_isready
        # -t 0` means wait forever, which is the bug being fixed.
        left="$(budget_until "$deadline")"
        [ "$left" -gt 0 ] || break
        if docker exec "$DB" pg_isready -U "$PG_USER" -d "$PG_DB" \
            -t "$(min_int "$PROBE_TIMEOUT" "$left")" >/dev/null 2>&1; then
            log "Postgres accepting connections"
            return 0
        fi
        sleep_within "$deadline" "$READY_INTERVAL"
    done
    fail "Postgres did not become ready within ${READY_TIMEOUT}s"
}

wait_for_ready() {
    log "waiting for /health/ready (bound: ${READY_TIMEOUT}s)"
    deadline=$(($(date +%s) + READY_TIMEOUT))
    _ready_code=000
    while :; do
        container_running "$APP" || fail "the Octonomy container exited during startup"
        # Same clamp as above, and for the same reason: `curl --max-time 0`
        # also means no limit at all.
        left="$(budget_until "$deadline")"
        [ "$left" -gt 0 ] || break
        _ready_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time "$(min_int "$PROBE_TIMEOUT" "$left")" \
            "${BASE_URL}/health/ready" 2>/dev/null)" || _ready_code=000
        # Any 2xx is ready: a release that answers 204 instead of 200 is still
        # up, and the capture then reports the status it changed to.
        case "$_ready_code" in
            2??)
                log "Octonomy reports ready (HTTP ${_ready_code})"
                return 0
                ;;
        esac
        sleep_within "$deadline" "$READY_INTERVAL"
    done
    # A 3xx or 4xx at the end is a running server answering the probe with
    # something else: the endpoint moved, redirects, or refuses the request.
    # 503 is its readiness report (the database is not there yet), and 000 or
    # another 5xx is a server that is not up, both the environment's.
    case "$_ready_code" in
        3?? | 4??) contract_fail "$_ready_code" "/health/ready answered HTTP ${_ready_code}, not 200, at the end of ${READY_TIMEOUT}s: the readiness probe has moved or refuses the request" ;;
    esac
    fail "/health/ready did not return a 2xx within ${READY_TIMEOUT}s (last answer: HTTP ${_ready_code})"
}

# --- The assertion that makes the harness worth having -------------------------

# /health/ready only opens a database cursor (octonomy/core/views.py:22) -- it
# reports ready on an EMPTY, unmigrated database. It is a liveness gate, not a
# proof the environment works. So prove it: perform the single most
# failure-prone operation the SDK suites depend on and require a real 201.
#
# Two ways this silently degrades if the harness is wrong:
#
#   1. OCTONOMY_NAMESPACE_WRITE_ENABLED defaults to "false"
#      (config/settings.py:393) and is parsed strictly. Without it every
#      namespaced write returns 403 namespaced_writes_disabled -- and a test
#      suite that only asserts "no transport error" passes vacuously while
#      testing nothing about the namespace axis.
#   2. The service token needs a grant that REACHES the namespace partition.
#      A plain grant (the shape `manage.py seed_demo` mints) has
#      namespace_type=NULL and namespace_wildcard=False, and
#      grant_matches_namespace (octonomy/core/auth.py:206-213) then matches
#      global scope ONLY -- every namespaced request 403s. Hence
#      --namespace-wildcard when minting.
#
# Note the request must also carry application_id: octonomy/core/auth.py:197-198
# rejects a namespaced request that does not name its parent application, even
# when the grant itself is tenant-wide.
assert_namespaced_write() {
    log "asserting a namespaced write genuinely succeeds"
    body_file="$(mktemp)"
    code="$(
        curl -sS -o "$body_file" -w '%{http_code}' \
            --max-time "$REQUEST_TIMEOUT" \
            -X POST "${BASE_URL}/api/v2/vocabularies" \
            -H "Authorization: Bearer ${SERVICE_TOKEN}" \
            -H "X-Tenant-ID: ${TENANT_ID}" \
            -H "X-Namespace-Type: ${NAMESPACE_TYPE}" \
            -H "X-Namespace-ID: ${NAMESPACE_ID}" \
            -H "Content-Type: application/json" \
            -d "{\"application_id\":\"${APPLICATION_ID}\",\"name\":\"Harness Probe\",\"slug\":\"harness-probe\"}"
    )" || code=000
    payload="$(cat "$body_file")"
    rm -f "$body_file"

    if [ "$code" != "201" ]; then
        log "expected 201, got ${code}: ${payload}"
        if [ "$code" = "000" ]; then
            fail "the namespaced write probe got no response within ${REQUEST_TIMEOUT}s"
        fi
        case "$payload" in
            *namespaced_writes_disabled*)
                # The harness sets it; whether the release still honours it is
                # the question only when it is there.
                if [ "$(docker exec "$APP" printenv OCTONOMY_NAMESPACE_WRITE_ENABLED 2>/dev/null)" = "true" ]; then
                    contract_fail "$code" "the release refuses namespaced writes although OCTONOMY_NAMESPACE_WRITE_ENABLED=true reached the container"
                fi
                fail "namespaced writes are disabled -- OCTONOMY_NAMESPACE_WRITE_ENABLED did not reach the container"
                ;;
            *)
                contract_fail "$code" "the namespaced write probe failed with HTTP ${code}"
                ;;
        esac
    fi

    # A 201 is necessary but not sufficient: the row must actually carry the
    # namespace. A server that accepted the write but persisted it globally
    # would return 201 with null namespace fields, and every namespace
    # assertion downstream would be testing global behaviour under a
    # namespaced name.
    case "$payload" in
        *"\"namespace_type\":\"${NAMESPACE_TYPE}\""*) ;;
        *) contract_fail "$code" "the write returned 201 but did not persist namespace_type=${NAMESPACE_TYPE}: ${payload}" ;;
    esac
    case "$payload" in
        *"\"namespace_id\":\"${NAMESPACE_ID}\""*) ;;
        *) contract_fail "$code" "the write returned 201 but did not persist namespace_id=${NAMESPACE_ID}: ${payload}" ;;
    esac

    log "namespaced write confirmed (201, namespace persisted)"
}

# Print the HTTP status of one bounded request, discarding the body. "000" is
# curl's own "no response arrived", which --max-time produces on a wedged socket.
probe_status() {
    _ps_method="$1"
    _ps_url="$2"
    _ps_token="$3"
    _ps_namespace="$4"
    shift 4
    curl -sS -o /dev/null -w '%{http_code}' \
        --max-time "$REQUEST_TIMEOUT" \
        -X "$_ps_method" "$_ps_url" \
        -H "Authorization: Bearer ${_ps_token}" \
        -H "X-Tenant-ID: ${TENANT_ID}" \
        -H "X-Namespace-Type: ${NAMESPACE_TYPE}" \
        -H "X-Namespace-ID: ${_ps_namespace}" \
        "$@"
}

# The exact merchant grants, proved in both directions, for BOTH grants.
#
# Unlike assert_namespaced_write above, the failure this guards against is not a
# vacuous pass in the isolation suite -- a token that reached nothing would make
# every assertion there fail loudly. It is a MISDIAGNOSIS: thirty 403s inside
# test assertions read as an SDK defect, and the actual fault is a token minted
# with the wrong grant shape. Four requests here say so in one line instead.
#
# The negative direction is the one worth the round trip. A grant that reached
# every namespace would still satisfy the positive probe, and the whole suite
# rests on it not doing that. Upstream probes only grant A; a B minted with the
# wrong shape would be exported unchecked, so here each grant is probed alike.
#
# Each positive probe is a write and leaves a vocabulary behind (harness-probe-a,
# harness-probe-b). They are part of the corpus, counted by assert_corpus: the
# only vocabularies the merchant partitions hold.
assert_exact_grants() {
    log "asserting each exact merchant grant reaches its own namespace and no other"
    assert_exact_grant "$NAMESPACE_A_TOKEN" "$NAMESPACE_A_ID" "$NAMESPACE_B_ID" a
    assert_exact_grant "$NAMESPACE_B_TOKEN" "$NAMESPACE_B_ID" "$NAMESPACE_A_ID" b
    log "exact merchant grants confirmed (201 inside, 403 across, both grants)"
}

# Prove the exact grant in $1 writes in namespace $2 and is refused in $3. $4
# names its probe vocabulary.
#
# The `|| _eg_code=000` keeps a timed-out curl from ending the script under
# `set -e` before the failure can say which probe hung.
assert_exact_grant() {
    _eg_code="$(
        probe_status POST "${BASE_URL}/api/v2/vocabularies" "$1" "$2" \
            -H "Content-Type: application/json" \
            -d "{\"application_id\":\"${APPLICATION_ID}\",\"name\":\"Harness Probe ${4}\",\"slug\":\"harness-probe-${4}\"}"
    )" || _eg_code=000
    [ "$_eg_code" = "201" ] || contract_fail "$_eg_code" "the ${2} grant could not write in its own namespace (HTTP ${_eg_code}, want 201)"

    # Refused, not merely filtered: an exact grant that does not match the
    # request's partition never reaches a queryset (BearerTokenPermission,
    # octonomy/core/auth.py:402-408).
    _eg_code="$(
        probe_status GET "${BASE_URL}/api/v2/tags?application_id=${APPLICATION_ID}" "$1" "$3"
    )" || _eg_code=000
    [ "$_eg_code" = "403" ] || contract_fail "$_eg_code" "the ${2} grant was not refused in ${3} (HTTP ${_eg_code}, want 403): these tokens are not namespace-isolated, so an isolation suite would be asserting nothing"
}

# --- The seeded corpus ---------------------------------------------------------

# Everything above proves the environment WORKS. Nothing above puts a taxonomy
# in it: the probes leave one vocabulary in each of the three merchant
# namespaces and not one tag, so a fixture captured here would be a fixture of
# empty lists, and a list assertion would pass by finding nothing to check.
#
# `manage.py seed_demo` cannot stand in. It writes tenant_demo (seed_demo.py:14)
# with a token scoped to that tenant, while every credential here is
# harness-tenant -- requests are tenant-scoped, so these tokens would see none of
# its rows -- and it creates no namespaced data at all.
#
# So the corpus is written here, with curl, as the wildcard token. Through curl
# and not through the SDK, on purpose: fixture capture (#9) records what these
# rows look like, and if the SDK wrote them, a defect in the code under repair
# could shape the very fixtures meant to catch it.
#
# It covers both axes, because the bugs live in the difference between them:
#
#   global (no namespace headers; the only partition /api/v1 can see)
#     vocabulary colors (shared)       tags red, green, maroon (child of red)
#     vocabulary sizes  (harness-app)  tag  large
#     aliases     scarlet -> red (shared), big -> large (harness-app)
#     assignments product/sku-001: red, large
#                 product/sku-002: green, and red again via alias_slug scarlet
#   merchant:harness-merchant-a        tags red (in global colors), sale
#     vocabulary  harness-probe-a (left by assert_exact_grants)
#     alias       promo -> sale
#     assignments product/sku-001: red, sale
#   merchant:harness-merchant-b        tags red, clearance
#     vocabulary  harness-probe-b (left by assert_exact_grants)
#     assignments product/sku-001: red
#   merchant:harness-merchant          vocabulary harness-probe only (left by
#                                      assert_namespaced_write; not read back)
#
# `red` exists in all three partitions under the same (type, slug) on purpose.
# Slug uniqueness is per partition (octonomy/tags/models.py), so nothing but the
# namespace tells the three apart -- exactly what a namespace-blind client or a
# namespace-blind fixture gets wrong. product/sku-001 carries a tag in every
# partition for the same reason. Nullable fields are populated on some rows and
# null on others (description, application_id, vocabulary_id, parent_id), so a
# fixture holds both shapes of each.
#
# The database is new on every `up`, so these writes never meet a previous run's
# rows, and assert_corpus can require exact counts rather than minimums. Its
# table of counts must move with this one.

# Send one bounded request as the wildcard token and print "<status> <body>".
# $1 method, $2 path under BASE_URL, $3 namespace id or "" for global, and $4
# the JSON body or "" for none.
#
# The `|| _api_code=000` matters under `set -e`: a curl that times out exits
# non-zero, and without it the assignment would end the script before the
# caller could say which request hung. 000 is curl's own "no response".
api_request() {
    _api_method="$1"
    _api_path="$2"
    _api_namespace="$3"
    _api_body="$4"
    if [ -n "$_api_namespace" ]; then
        set -- -H "X-Namespace-Type: ${NAMESPACE_TYPE}" -H "X-Namespace-ID: ${_api_namespace}"
    else
        set --
    fi
    if [ -n "$_api_body" ]; then
        set -- "$@" -H "Content-Type: application/json" -d "$_api_body"
    fi
    _api_file="$(mktemp)"
    _api_code="$(
        curl -sS -o "$_api_file" -w '%{http_code}' \
            --max-time "$REQUEST_TIMEOUT" \
            -X "$_api_method" "${BASE_URL}${_api_path}" \
            -H "Authorization: Bearer ${SERVICE_TOKEN}" \
            -H "X-Tenant-ID: ${TENANT_ID}" \
            "$@"
    )" || _api_code=000
    printf '%s %s\n' "$_api_code" "$(cat "$_api_file")"
    rm -f "$_api_file"
}

# POST one corpus row to /api/v2/$1, require a 201, and print the new row's id.
# $2 is the namespace id ("" for global) and $3 the JSON body.
#
# Called as `ID="$(seed_write ...)"`, like mint_token: `fail` exits the
# subshell, `set -e` then ends the script, and the message reaches the terminal
# on stderr. Every response serializer lists `id` first, so the id is read from
# the head of the envelope; a 201 whose body does not open {"data":{"id":...}}
# is a contract change, and failing on it here is cheaper than hydrating it later.
seed_write() {
    _sw_where="${2:-global}"
    _sw_response="$(api_request POST "/api/v2/${1}" "$2" "$3")"
    _sw_code="${_sw_response%% *}"
    _sw_payload="${_sw_response#* }"
    [ "$_sw_code" = "201" ] ||
        contract_fail "$_sw_code" "seeding POST /api/v2/${1} (${_sw_where}) returned HTTP ${_sw_code}, want 201: ${_sw_payload} -- sent: ${3}"
    # The id is read from the compact form the server has always written,
    # {"data":{"id":"<uuid>",...}}, without a JSON parser (the harness needs
    # only docker and curl). A body in any other form is still the server's
    # answer moving, so it stops with exit 3 and says which form it expected.
    _sw_id="$(printf '%s\n' "$_sw_payload" | sed -n 's/^{"data":{"id":"\([0-9a-f-]\{36\}\)".*/\1/p')"
    [ -n "$_sw_id" ] ||
        contract_fail "$_sw_code" "seeding POST /api/v2/${1} (${_sw_where}) returned 201 with a body not in the form {\"data\":{\"id\":\"<uuid>\",...}} that the server has written until now (no envelope, another id, or another layout): ${_sw_payload}"
    printf '%s\n' "$_sw_id"
}

# Global rows that omit application_id are SHARED across every application in
# the tenant. Only a tenant-wide grant may write one, which the wildcard token
# is: it was minted without --application. A namespaced row always names its
# application (octonomy/core/auth.py:195-198), and an assignment always does.
seed_corpus() {
    log "seeding the corpus (global, ${NAMESPACE_A_ID}, ${NAMESPACE_B_ID})"
    _app="$APPLICATION_ID"
    _a="$NAMESPACE_A_ID"
    _b="$NAMESPACE_B_ID"

    # Global.
    _colors="$(seed_write vocabularies "" \
        '{"name":"Colors","slug":"colors","description":"Shared by every application in the tenant"}')"
    _sizes="$(seed_write vocabularies "" \
        "$(printf '{"application_id":"%s","name":"Sizes","slug":"sizes"}' "$_app")")"
    _red="$(seed_write tags "" \
        "$(printf '{"name":"Red","slug":"red","type":"color","vocabulary_id":"%s","description":"Primary red","metadata":{"hex":"#cc0000"}}' "$_colors")")"
    _green="$(seed_write tags "" \
        "$(printf '{"name":"Green","slug":"green","type":"color","vocabulary_id":"%s"}' "$_colors")")"
    seed_write tags "" \
        "$(printf '{"name":"Maroon","slug":"maroon","type":"color","vocabulary_id":"%s","parent_id":"%s"}' "$_colors" "$_red")" >/dev/null
    _large="$(seed_write tags "" \
        "$(printf '{"application_id":"%s","name":"Large","slug":"large","type":"size","vocabulary_id":"%s"}' "$_app" "$_sizes")")"
    seed_write tag-aliases "" \
        "$(printf '{"tag_id":"%s","name":"Scarlet","slug":"scarlet"}' "$_red")" >/dev/null
    # An alias of an application-scoped tag must name that same application.
    seed_write tag-aliases "" \
        "$(printf '{"application_id":"%s","tag_id":"%s","name":"Big","slug":"big"}' "$_app" "$_large")" >/dev/null
    seed_assignment "" "tag_id" "$_red" sku-001
    seed_assignment "" "tag_id" "$_large" sku-001
    seed_assignment "" "tag_id" "$_green" sku-002
    seed_assignment "" "alias_slug" scarlet sku-002

    # merchant A. Its red hangs off the GLOBAL colors vocabulary: a namespaced
    # row may reference a global one, and that cross-partition reference is a
    # shape worth having on record.
    _a_red="$(seed_write tags "$_a" \
        "$(printf '{"application_id":"%s","name":"Red","slug":"red","type":"color","vocabulary_id":"%s"}' "$_app" "$_colors")")"
    _a_sale="$(seed_write tags "$_a" \
        "$(printf '{"application_id":"%s","name":"Sale","slug":"sale","type":"label","description":"Merchant A promotion"}' "$_app")")"
    seed_write tag-aliases "$_a" \
        "$(printf '{"application_id":"%s","tag_id":"%s","name":"Promo","slug":"promo"}' "$_app" "$_a_sale")" >/dev/null
    seed_assignment "$_a" "tag_id" "$_a_red" sku-001
    seed_assignment "$_a" "tag_id" "$_a_sale" sku-001

    # merchant B.
    _b_red="$(seed_write tags "$_b" \
        "$(printf '{"application_id":"%s","name":"Red","slug":"red","type":"color"}' "$_app")")"
    seed_write tags "$_b" \
        "$(printf '{"application_id":"%s","name":"Clearance","slug":"clearance","type":"label"}' "$_app")" >/dev/null
    seed_assignment "$_b" "tag_id" "$_b_red" sku-001

    log "corpus seeded"
}

# Assign one tag to product/$4 in partition $1. $2 names how the tag is
# identified (tag_id or alias_slug) and $3 is its value. A 201 means a new
# assignment; the server answers 200 for one that already existed, which on a
# fresh database means the corpus assigned the same tag twice by mistake.
seed_assignment() {
    seed_write tag-assignments "$1" \
        "$(printf '{"application_id":"%s","%s":"%s","resource_type":"product","resource_id":"%s","assigned_by":"octonomy-php-harness"}' \
            "$APPLICATION_ID" "$2" "$3" "$4")" >/dev/null
}

# One UUID, as an extended regular expression.
UUID_ERE='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'

# Count the matches of the extended regular expression $2 in $1.
count_matches() {
    printf '%s\n' "$1" | grep -o -E -- "$2" | wc -l | tr -d ' '
}

# $1 with its dots escaped for an ERE. require_safe_config limits every value
# that reaches here to A-Z a-z 0-9 . _ -, so the dot is the only metacharacter.
ere_quote() {
    printf '%s\n' "$1" | sed 's/\./\\./g'
}

# Read one list back from partition $2 and require exactly $4 rows in it, each
# in that partition. $1 is the API version and $3 the path under /api/$1.
#
# Three numbers must agree, because each can be right while the corpus is
# wrong: the pagination count (the server's total), the rows actually on the
# page, and the rows whose OWN namespace fields name the partition. A namespaced
# list that leaked global rows would pass the first two and fail the third.
#
# "Own" fields, because a row can nest another resource: a /resources/.../tags
# row is an assignment wrapping a full tag, and both carry namespace fields. So
# the namespace is matched only where it directly follows the start of a row,
# and the start of a row is anchored on that resource's leading keys -- the
# serializer field order, as in seed_write.
#
# On /api/v1 there are no namespace fields at all (octonomy/core/serializers.py),
# and their absence is the assertion: v1 cannot address a namespace, so it must
# show global rows and nothing that says otherwise.
assert_partition() {
    _ap_where="/api/${1}/${3} (${2:-global})"
    case "$3" in
        resources/*) _ap_row="\"assignment_id\":\"${UUID_ERE}\"" ;;
        *) _ap_row="\"id\":\"${UUID_ERE}\",\"tenant_id\":\"$(ere_quote "$TENANT_ID")\",\"application_id\":(null|\"[^\"]*\")" ;;
    esac
    if [ -n "$2" ]; then
        _ap_marker="${_ap_row},\"namespace_type\":\"$(ere_quote "$NAMESPACE_TYPE")\",\"namespace_id\":\"$(ere_quote "$2")\""
    else
        _ap_marker="${_ap_row},\"namespace_type\":null,\"namespace_id\":null"
    fi

    _ap_response="$(api_request GET "/api/${1}/${3}" "$2" "")"
    _ap_code="${_ap_response%% *}"
    _ap_payload="${_ap_response#* }"
    [ "$_ap_code" = "200" ] || contract_fail "$_ap_code" "reading back ${_ap_where} returned HTTP ${_ap_code}: ${_ap_payload}"

    _ap_total="$(printf '%s\n' "$_ap_payload" | sed -n 's/.*"pagination":{[^}]*"count":\([0-9][0-9]*\).*/\1/p')"
    [ "$_ap_total" = "$4" ] ||
        contract_fail "$_ap_code" "${_ap_where} reports ${_ap_total:-no} total rows, want ${4}: ${_ap_payload}"
    _ap_rows="$(count_matches "$_ap_payload" "$_ap_row")"
    [ "$_ap_rows" = "$4" ] ||
        contract_fail "$_ap_code" "${_ap_where} returned ${_ap_rows} rows on the page, want ${4}: ${_ap_payload}"
    if [ "$1" = "v1" ]; then
        _ap_marked="$(count_matches "$_ap_payload" '"namespace_(type|id)"')"
        [ "$_ap_marked" = "0" ] ||
            contract_fail "$_ap_code" "${_ap_where} emitted namespace fields, which /api/v1 must never do: ${_ap_payload}"
    else
        _ap_marked="$(count_matches "$_ap_payload" "$_ap_marker")"
        [ "$_ap_marked" = "$4" ] ||
            contract_fail "$_ap_code" "${_ap_where}: ${_ap_marked} of ${4} rows are in the ${2:-global} partition, so it is not what was seeded: ${_ap_payload}"
    fi
}

# Every seed write returned 201, which proves each row exists. It does not prove
# the rows landed in the partitions the corpus table claims, and that placement
# is the whole value of the corpus. So read every resource back from every
# partition, including the empty ones: a partition that should hold nothing is
# exactly where a scope leak would show.
#
# application_id is required on a namespaced read (auth.py:195-198) and on any
# resource-tags read; on a global list it is harmless, and include_shared (on by
# default) keeps the shared rows in view.
assert_corpus() {
    log "asserting each partition reads back exactly as seeded"
    _q="application_id=${APPLICATION_ID}&limit=200"
    _a="$NAMESPACE_A_ID"
    _b="$NAMESPACE_B_ID"
    _sku1="resources/product/sku-001/tags?${_q}"
    _sku2="resources/product/sku-002/tags?${_q}"

    # version  partition  path                    rows
    assert_partition v2 "" "vocabularies?${_q}" 2
    assert_partition v2 "" "tags?${_q}" 4
    assert_partition v2 "" "tag-aliases?${_q}" 2
    assert_partition v2 "" "$_sku1" 2
    assert_partition v2 "" "$_sku2" 2

    assert_partition v2 "$_a" "vocabularies?${_q}" 1
    assert_partition v2 "$_a" "tags?${_q}" 2
    assert_partition v2 "$_a" "tag-aliases?${_q}" 1
    assert_partition v2 "$_a" "$_sku1" 2
    assert_partition v2 "$_a" "$_sku2" 0

    assert_partition v2 "$_b" "vocabularies?${_q}" 1
    assert_partition v2 "$_b" "tags?${_q}" 2
    assert_partition v2 "$_b" "tag-aliases?${_q}" 0
    assert_partition v2 "$_b" "$_sku1" 1
    assert_partition v2 "$_b" "$_sku2" 0

    # v1 cannot address a namespace (namespace headers are a 400 there), so it
    # sees exactly the global partition.
    assert_partition v1 "" "vocabularies?${_q}" 2
    assert_partition v1 "" "tags?${_q}" 4
    assert_partition v1 "" "tag-aliases?${_q}" 2
    assert_partition v1 "" "$_sku1" 2
    assert_partition v1 "" "$_sku2" 2

    log "corpus confirmed: every resource in global, ${_a} and ${_b} reads back as seeded, and /api/v1 sees only global"
}

# --- Commands ------------------------------------------------------------------

# Removes both containers and the network, ignoring what is already gone.
# Deliberately without -v. The database creates no volume to remove (see
# postgres_tmpfs_args), and these names are all that identifies a
# container here, so -v would also destroy the data of an unrelated container
# that happened to carry one of them (#82).
remove_containers() {
    docker rm -f "$APP" >/dev/null 2>&1 || true
    docker rm -f "$DB" >/dev/null 2>&1 || true
    docker network rm "$NET" >/dev/null 2>&1 || true
}

cmd_down() {
    remove_containers
    rm -f "$ENV_FILE"
    log "torn down"
}

# Stops the database and leaves the Octonomy container running, so
# /health/ready can be captured answering 503 (scripts/capture-fixtures.php).
# The harness serves nothing useful afterwards: `down` removes it.
cmd_stop_db() {
    docker stop "$DB" >/dev/null || fail "could not stop the database container ${DB}"
    log "database stopped; Octonomy is up but not ready"
}

# Say, by exit status alone, what `up` would do here:
#
#   0  up: this env file exists and both containers are running. Nothing about
#      the server's health (`up` proved that), only that what it built is still
#      there.
#   1  down: `up` would replace nothing but this harness's own remains. A reboot
#      of the host stops both containers, so a stale env file reads as down.
#   2  held: a container under this prefix exists but this env file does not, so
#      it was booted with another env file, and `up` would remove a server whose
#      credentials someone else holds. Two installations of the SDK each keep
#      their dev server's env file in their own package directory, under one
#      prefix: the second one's `up` would destroy the first's data and leave the
#      first holding tokens for a server that no longer exists, which reads later
#      as a bad token rather than as a replaced server.
#
# `up` itself does not check: the integration harness and fixture capture replace
# a running harness on purpose. scripts/octonomy-dev-server refuses a 2.
cmd_status() {
    command -v docker >/dev/null 2>&1 || return 1
    if [ -f "$ENV_FILE" ]; then
        container_running "$DB" 2>/dev/null && container_running "$APP" 2>/dev/null && return 0
        return 1
    fi
    if container_exists "$DB" 2>/dev/null || container_exists "$APP" 2>/dev/null; then
        return 2
    fi
    return 1
}

cmd_up() {
    require_safe_config
    require_docker
    require_pinned_images
    command -v curl >/dev/null 2>&1 || fail "curl is not installed or not on PATH"

    # Any failure from here on dumps container logs before exiting -- a bare
    # "exit 1" from CI with the containers already reaped is undebuggable.
    trap 'dump_logs; cmd_down' EXIT

    # Idempotent: a previous interrupted run leaves containers behind, and
    # `docker run --name` fails on a name clash rather than reusing it.
    remove_containers

    log "using image ${HARNESS_IMAGE}"
    docker network create "$NET" >/dev/null || fail "could not create the docker network ${NET}"

    # Assigned first, so that set -e stops the boot if the image's volumes
    # cannot be read, rather than starting Postgres without its tmpfs.
    PG_TMPFS_ARGS="$(postgres_tmpfs_args)"
    log "starting Postgres"
    # shellcheck disable=SC2086 # deliberate word splitting of the tmpfs flag list
    docker run -d --name "$DB" --network "$NET" \
        $PG_TMPFS_ARGS \
        -e "POSTGRES_DB=${PG_DB}" \
        -e "POSTGRES_USER=${PG_USER}" \
        -e "POSTGRES_PASSWORD=${PG_PASSWORD}" \
        "$POSTGRES_IMAGE" >/dev/null || fail "could not start Postgres"
    wait_for_postgres

    # The image entrypoint runs `manage.py check` but NOT `migrate`
    # (docker-entrypoint.sh, and the Dockerfile says so explicitly: migrations
    # are a deploy step). Without this the app boots, /health/ready returns 200
    # because a cursor opens fine, and the first API call dies on a missing
    # relation.
    log "applying migrations"
    oneshot python manage.py migrate --noinput >/dev/null || fail "migrations failed"

    # --namespace-wildcard is load-bearing; see assert_namespaced_write.
    log "minting the wildcard service token"
    SERVICE_TOKEN="$(
        mint_token octonomy-php-harness --namespace-wildcard
    )"

    # The two exact merchant grants. See NAMESPACE_A_ID above for why a wildcard
    # token cannot stand in for them.
    log "minting the exact merchant grants (${NAMESPACE_A_ID}, ${NAMESPACE_B_ID})"
    NAMESPACE_A_TOKEN="$(
        mint_token octonomy-php-harness-ns-a \
            --application "$APPLICATION_ID" \
            --namespace-type "$NAMESPACE_TYPE" --namespace-id "$NAMESPACE_A_ID"
    )"
    NAMESPACE_B_TOKEN="$(
        mint_token octonomy-php-harness-ns-b \
            --application "$APPLICATION_ID" \
            --namespace-type "$NAMESPACE_TYPE" --namespace-id "$NAMESPACE_B_ID"
    )"

    # Published on 127.0.0.1 only (#82). A bare -p binds every interface, which
    # would put a seeded server and its unauthenticated health probes on the
    # network for as long as it runs. Every client the env file serves reaches
    # it through BASE_URL, which is 127.0.0.1 already.
    log "starting Octonomy on 127.0.0.1:${PORT}"
    # shellcheck disable=SC2046 # deliberate word splitting of the env flag list
    docker run -d --name "$APP" --network "$NET" \
        $(octonomy_env_args) \
        -p "127.0.0.1:${PORT}:8000" \
        "$HARNESS_IMAGE" >/dev/null ||
        fail "could not start the Octonomy container on port ${PORT}: if Docker says the port is already allocated, set OCTONOMY_HARNESS_PORT to a free one"
    wait_for_ready

    assert_namespaced_write
    assert_exact_grants
    seed_corpus
    assert_corpus

    # Remove first, then create under a restrictive umask: `>` truncates an
    # existing file but leaves its old mode, so a previously world-readable
    # env file would keep leaking the token it now holds.
    rm -f "$ENV_FILE"
    umask 077
    # The heredoc is unquoted so the values below expand -- which means its
    # comment lines are live shell too. A backtick or a dollar-paren in one of
    # them runs as a command during `up` and writes its output into this file.
    cat > "$ENV_FILE" <<ENV_EOF
# Generated by scripts/octonomy-harness.sh -- do not commit.
# Source this (make test-integration does) before running the integration
# suite. OCTONOMY_TEST_BASE_URL is the gate: when it is empty the suite skips
# rather than fails. The seeded corpus these credentials can read is documented
# at seed_corpus in the script.
OCTONOMY_TEST_BASE_URL=${BASE_URL}
OCTONOMY_TEST_TOKEN=${SERVICE_TOKEN}
OCTONOMY_TEST_TENANT_ID=${TENANT_ID}
OCTONOMY_TEST_APPLICATION_ID=${APPLICATION_ID}
OCTONOMY_TEST_NAMESPACE_TYPE=${NAMESPACE_TYPE}
OCTONOMY_TEST_NAMESPACE_ID=${NAMESPACE_ID}
# Two merchant namespaces under the same type, each with a token holding an
# EXACT grant for it alone, for isolation assertions: a wildcard token can never
# be refused, so it cannot prove a cross-merchant boundary holds. Callers that
# need only the wildcard credentials above can ignore these.
OCTONOMY_TEST_NAMESPACE_A_ID=${NAMESPACE_A_ID}
OCTONOMY_TEST_NAMESPACE_A_TOKEN=${NAMESPACE_A_TOKEN}
OCTONOMY_TEST_NAMESPACE_B_ID=${NAMESPACE_B_ID}
OCTONOMY_TEST_NAMESPACE_B_TOKEN=${NAMESPACE_B_TOKEN}
# The server image this harness runs. Fixture capture records it in the
# manifest, so a fixture set always names the build it came from.
OCTONOMY_TEST_SERVER_IMAGE=${HARNESS_IMAGE}
ENV_EOF

    trap - EXIT
    log "ready at ${BASE_URL}; credentials written to ${ENV_FILE}"
}

case "${1:-up}" in
    up) cmd_up ;;
    down) cmd_down ;;
    logs) dump_logs ;;
    env) printf '%s\n' "$ENV_FILE" ;;
    status)
        # Off, so the three statuses come back as they are rather than as set -e
        # ending the script on the first command that fails.
        set +e
        cmd_status
        exit $?
        ;;
    stop-db) cmd_stop_db ;;
    *) fail "unknown command '${1}' (expected: up, down, logs, env, status, stop-db)" ;;
esac

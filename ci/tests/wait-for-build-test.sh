#!/usr/bin/env bash
# ci/wait-for-build.sh waits on the detached build container and reports the
# state of it. This checks that it returns as soon as the container stops, that
# it returns when its window ends while the container still runs, and that both
# reach the step outputs.
set -euo pipefail

HELPER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="${HELPER_DIR}/wait-for-build.sh"

fail() {
  echo "wait-for-build test: $1" >&2
  exit 1
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/kibaos-wait-build-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# A docker that answers the two commands the helper runs. The state file names
# what the container is doing, and the counter makes the next inspect answer
# something else, which is a container that stops while the job waits.
mkdir -p "${tmp}/bin"
cat >"${tmp}/bin/docker" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
counter=${FAKE_DOCKER_COUNTER:?}
case "${1:-}" in
  inspect)
    count=$(cat "${counter}" 2>/dev/null || echo 0)
    echo $((count + 1)) >"${counter}"
    if (( count >= ${FAKE_DOCKER_STOP_AFTER:-0} )); then
      printf '%s\n' "${FAKE_DOCKER_AFTER:-false 0}"
    else
      printf '%s\n' "${FAKE_DOCKER_FIRST:-true 0}"
    fi
    ;;
  logs)
    # The build writes its errors to stderr, and docker logs puts those on the
    # command's own stderr. Both have to come out of the helper.
    printf '%s\n' "${FAKE_DOCKER_LOG:-a compiled object}"
    printf '%s\n' '==> ERROR: A failure occurred in build().' >&2
    ;;
  *)
    printf 'unexpected docker %s\n' "$*" >&2
    exit 2
    ;;
esac
SH
chmod +x "${tmp}/bin/docker"

run_helper() {
  local minutes=$1
  : >"${tmp}/counter"
  : >"${tmp}/output"
  env PATH="${tmp}/bin:${PATH}" \
    GITHUB_OUTPUT="${tmp}/output" \
    KIBAOS_BUILD_POLL_SECONDS=0 \
    KIBAOS_BUILD_LOG_STAMP="${tmp}/stamp" \
    FAKE_DOCKER_COUNTER="${tmp}/counter" \
    bash "${HELPER}" kibaos-build "${minutes}"
}

# 1: the container stops during the window, so the wait returns at once with
# the exit code, and the build's log is printed
: >"${tmp}/counter"
export FAKE_DOCKER_STOP_AFTER=1
export FAKE_DOCKER_AFTER='false 7'
export FAKE_DOCKER_FIRST='true 0'
export FAKE_DOCKER_LOG='a compiled object'
out="$(run_helper 45)"
grep -qx 'running=false' "${tmp}/output" ||
  fail "the stopped container did not report running=false"
grep -qx 'exit-code=7' "${tmp}/output" ||
  fail "the stopped container did not report its exit code"
grep -q '^a compiled object$' <<<"${out}" ||
  fail "the container's log was not printed"
grep -q '^==> ERROR: A failure occurred in build().$' <<<"${out}" ||
  fail "the container's stderr was dropped from the log"

# 2: the window ends while the container still runs, so the wait returns with
# running=true after the minutes it was given
export FAKE_DOCKER_STOP_AFTER=99
export FAKE_DOCKER_AFTER='true 0'
out="$(run_helper 0)"
grep -qx 'running=true' "${tmp}/output" ||
  fail "a running container did not report running=true"
grep -qx 'exit-code=0' "${tmp}/output" ||
  fail "a running container did not report its exit code"

# 3: a container that cannot be inspected is stopped, not running forever, so
# a removed container ends the wait instead of holding the job
run_helper_stopped=1
: >"${tmp}/counter"
: >"${tmp}/output"
out="$(
  env PATH="${tmp}/missing-bin:${PATH}" \
    GITHUB_OUTPUT="${tmp}/output" \
    KIBAOS_BUILD_POLL_SECONDS=0 \
    KIBAOS_BUILD_LOG_STAMP="${tmp}/stamp" \
    bash "${HELPER}" kibaos-build 45 2>/dev/null
)"
grep -qx 'running=false' "${tmp}/output" ||
  fail "a container docker cannot inspect did not report running=false"

echo 'wait-for-build test passed'

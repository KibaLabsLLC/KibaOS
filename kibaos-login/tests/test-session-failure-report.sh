#!/bin/bash
# The reason a sign in did not reach the desktop has to be somewhere the login
# screen can read it, and it has to survive the greeter coming back.
#
# This drives the real supervisor against a stub desktop. No greetd, no
# compositor, no root, and nothing on the machine running this is touched: the
# runtime directory, the state directory, the log and the note all live in one
# temporary directory this case names.
set -u

here="${KIBAOS_TEST_ROOT:-$(cd -- "$(dirname -- "$0")/.." && pwd -P)}"
supervisor="${here}/kibaos-session-supervisor"
reporter="${here}/../chromiumos-ash/kibaos-session-error"
work="$(mktemp -d)"
trap 'rm -rf -- "${work}"' EXIT

fail() {
  printf 'session failure report test: %s\n' "$*" >&2
  printf -- '--- supervisor output ---\n' >&2
  cat "${work}/output" 2>/dev/null >&2 || true
  exit 1
}

[[ -r ${supervisor} ]] || fail 'the session supervisor is missing'
bash -n "${supervisor}" || fail 'the session supervisor does not parse'

mkdir -p "${work}/bin" "${work}/runtime" "${work}/home" "${work}/state/kibaos"
#: The desktop's own log. The reason and the lines that produced it belong
#: together, and those lines are the screen the person saw.
printf 'previous session output\n' >"${work}/state/kibaos/ash.log"

# A stub desktop that records each start and exits how the case asks.
cat >"${work}/bin/session" <<'EOF'
#!/bin/bash
printf 'start\n' >>"${KIBAOS_TEST_STARTS:?}"
exit "${KIBAOS_TEST_STATUS:-7}"
EOF
chmod 0755 "${work}/bin/session"

# The lock is what stops a second session starting in the same scope. KibaOS
# runs on Linux, where flock holds a descriptor the shell opened; a machine
# whose flock cannot do that (Windows' emulation, say) cannot start any
# session at all, so it says so rather than reporting a pass it did not earn.
if ! ( exec 9>"${work}/flock-probe"; flock -n 9 ) 2>/dev/null; then
  printf '%s\n' \
    'session failure report test: SKIP (this machine cannot hold an inherited' \
    'descriptor open, so the supervisor would refuse every session here)'
  exit 0
fi

# The note and the log are written by both the supervisor and
# kibaos-session-error, and the note is the only one of the two the greeter
# user may read. So the case names them, rather than letting a test run write
# into /dev/shm or into the home of whoever ran it.
run_supervisor() {
  local failures="${1:-2}" desktop_status="${2:-7}"
  : >"${work}/starts"
  env XDG_RUNTIME_DIR="${work}/runtime" \
      XDG_SESSION_ID=kibaos-report \
      XDG_STATE_HOME="${work}/state" \
      HOME="${work}/home" \
      USER=kibaos-test \
      KIBAOS_TEST_STARTS="${work}/starts" \
      KIBAOS_TEST_STATUS="${desktop_status}" \
      KIBAOS_SESSION_LOG="${work}/session.log" \
      KIBAOS_SESSION_FAILURE_FILE="${work}/note" \
      KIBAOS_SESSION_OUTPUT_LOG="${work}/state/kibaos/ash.log" \
      KIBAOS_SUPERVISOR_MAX_SESSION_FAILURES="${failures}" \
      KIBAOS_SUPERVISOR_RETRY_DELAY_SECONDS=0 \
      KIBAOS_SESSION_ERROR_COMMAND="${work}/bin/no-such-reporter" \
      bash "${supervisor}" "${work}/bin/session" >"${work}/output" 2>&1
  status=$?
}

note_has() {
  grep -Fq -- "$1" "${work}/note" 2>/dev/null || \
    fail "the note does not say '$1' (it says: $(tr '\n' ' ' <"${work}/note" 2>/dev/null))"
}

# --- A: a desktop that dies leaves a reason the login screen can read --------

rm -f "${work}/note" "${work}/session.log"
run_supervisor 2 7
[[ "${status}" == 7 ]] || fail "A: the supervisor returned ${status}, expected 7"
[[ "$(grep -c '^start$' "${work}/starts")" == 2 ]] || \
  fail 'A: the desktop was not retried once before the reason was written'
[[ -f "${work}/note" ]] || fail 'A: no note was written, so the screen comes back identical'
[[ ! -L "${work}/note" ]] || fail 'A: the note is a link'
[[ "$(stat -c %a "${work}/note")" == 644 ]] || \
  fail 'A: the note is not readable by the greeter user'
note_has 'kind=session-failed'
note_has 'reason=The desktop exited 2 times without becoming usable.'
note_has 'advice='
note_has 'detail=exit_status=7 attempts=2'
note_has 'command='
note_has 'log='
note_has 'text=previous session output'
note_has 'user='
note_has 'session=kibaos-report'
grep -Eq '^epoch=[0-9]+$' "${work}/note" || fail 'A: the note has no epoch'
grep -Eq '^time=' "${work}/note" || fail 'A: the note has no time'

# The same reason, in the account of every attempt, together with the last
# lines of the desktop's own log. That is the file that survives a reboot.
[[ -f "${work}/session.log" ]] || fail 'A: no session log was written'
grep -Fq '=== KibaOS session failed ' "${work}/session.log" || \
  fail 'A: the session log has no attempt marker'
grep -Fq 'kind=session-failed' "${work}/session.log" || \
  fail 'A: the session log does not name the failure'
grep -Fq -- '--- ' "${work}/session.log" || \
  fail 'A: the session log does not name the desktop log it read'
grep -Fq 'previous session output' "${work}/session.log" || \
  fail 'A: the session log does not hold the last lines the person saw'

# --- B: a clean sign out is not a failure ----------------------------------

rm -f "${work}/note" "${work}/session.log"
run_supervisor 2 0
[[ "${status}" == 0 ]] || fail "B: a clean exit returned ${status}"
[[ ! -e "${work}/note" ]] || \
  fail 'B: a sign out wrote a failure note, so the next sign in is accused'
[[ ! -e "${work}/session.log" ]] || \
  fail 'B: a sign out wrote a session failure, so the log lies'

# --- C: the better reason wins ---------------------------------------------
#
# The session script and the compositor know more than the supervisor does: the
# note they write names the fault (a missing render device, say) where an exit
# status only names the number. The supervisor must not replace it.

rm -f "${work}/note"
printf 'epoch=%s\nkind=missing-render\nreason=No usable DRM render device was found.\n' \
  "$(( $(date +%s) + 5 ))" >"${work}/note"
run_supervisor 2 78
[[ "${status}" == 78 ]] || fail "C: a preflight refusal returned ${status}"
note_has 'kind=missing-render'
if grep -Fq 'kind=session-failed' "${work}/note"; then
  fail 'C: the supervisor replaced the reason the session gave with its own'
fi
[[ "$(grep -c '^start$' "${work}/starts")" == 1 ]] || \
  fail 'C: a preflight refusal was retried'

# --- D: a preflight refusal of its own still leaves a reason ----------------

rm -f "${work}/note" "${work}/session.log"
run_supervisor 2 78
[[ "${status}" == 78 ]] || fail "D: a preflight refusal returned ${status}"
[[ -f "${work}/note" ]] || fail 'D: a refusal with no note is a kickout'
note_has 'reason=The desktop refused to start on this machine.'
note_has 'kibaos.session=safe'

# --- E: nobody may be left with a note from an attempt that worked ----------

rm -f "${work}/session.log"
printf 'epoch=%s\nuser=kibaos-test\nreason=an older failure\n' \
  "$(date +%s)" >"${work}/note"
run_supervisor 2 0
[[ ! -e "${work}/note" ]] || \
  fail 'E: the note from an earlier attempt survived this one starting'

# --- F: a supervisor that cannot start still says why ----------------------
#
# The lock is what a second sign in meets when the first session is still
# running. That used to be an exit status and nothing else, which is the
# reason a person sees a login screen that ignores the password.

rm -f "${work}/note"
lock_dir="${work}/runtime/kibaos/sessions/kibaos-busy"
mkdir -p "${lock_dir}"
(
  exec 9>"${lock_dir}/session-supervisor.pid.lock"
  flock -x 9
  sleep 20
) &
holder=$!
sleep 0.3
env XDG_RUNTIME_DIR="${work}/runtime" \
    XDG_SESSION_ID=kibaos-busy \
    XDG_STATE_HOME="${work}/state" \
    HOME="${work}/home" \
    KIBAOS_SESSION_LOG="${work}/session.log" \
    KIBAOS_SESSION_FAILURE_FILE="${work}/note" \
    KIBAOS_SESSION_ERROR_COMMAND="${work}/bin/no-such-reporter" \
    bash "${supervisor}" "${work}/bin/session" >"${work}/output" 2>&1
status=$?
kill "${holder}" 2>/dev/null || true
wait "${holder}" 2>/dev/null || true
[[ "${status}" == 1 ]] || fail "F: a busy scope returned ${status}"
[[ -f "${work}/note" ]] || fail 'F: a session that never started wrote no note'
note_has 'kind=session-busy'
note_has 'reason=This account already has a session running'

# --- G: a test run creates nothing in anybody's home ------------------------
#
# The log directory belongs to the session child, which makes it for every
# session that got far enough to start a desktop. A supervisor that invented
# one would leave a directory behind for every person who ever signed in.

rm -rf "${work}/absent" "${work}/note"
env XDG_RUNTIME_DIR="${work}/runtime" \
    XDG_SESSION_ID=kibaos-absent \
    XDG_STATE_HOME="${work}/absent" \
    HOME="${work}/home" \
    KIBAOS_TEST_STARTS="${work}/starts" \
    KIBAOS_TEST_STATUS=7 \
    KIBAOS_SESSION_FAILURE_FILE="${work}/note" \
    KIBAOS_SESSION_OUTPUT_LOG="${work}/state/kibaos/ash.log" \
    KIBAOS_SUPERVISOR_MAX_SESSION_FAILURES=2 \
    KIBAOS_SUPERVISOR_RETRY_DELAY_SECONDS=0 \
    KIBAOS_SESSION_ERROR_COMMAND="${work}/bin/no-such-reporter" \
    bash "${supervisor}" "${work}/bin/session" >"${work}/output" 2>&1
status=$?
[[ "${status}" == 7 ]] || fail "G: the supervisor returned ${status}"
[[ ! -e "${work}/absent" ]] || \
  fail 'G: the supervisor invented a state directory in a home'
[[ -f "${work}/note" ]] || fail 'G: the note was lost with the log'

# --- H: the wait between attempts grows, and stops growing ------------------
#
# A desktop that dies on every start used to be retried as fast as it could
# fail, which is a login screen that flashes rather than one that can be read.

eval "$(sed -n '/^backoff_seconds() {$/,/^}$/p' "${supervisor}")"
[[ "$(type -t backoff_seconds)" == function ]] || \
  fail 'H: cannot read the backoff from the supervisor'
retry_delay_seconds=1
max_retry_delay_seconds=30
[[ "$(backoff_seconds 1)" == 1 ]] || fail 'H: the first wait is not the base delay'
[[ "$(backoff_seconds 2)" == 2 ]] || fail 'H: the second wait did not double'
[[ "$(backoff_seconds 3)" == 4 ]] || fail 'H: the third wait did not double'
[[ "$(backoff_seconds 9)" == 30 ]] || fail 'H: the wait grew past its bound'
retry_delay_seconds=0
[[ "$(backoff_seconds 5)" == 0 ]] || \
  fail 'H: a configured wait of zero was turned into a wait'

# --- I: house style -------------------------------------------------------

for file in "${supervisor}" "${reporter}"; do
  [[ -r ${file} ]] || continue
  if grep -Pq '[\x{2013}\x{2014}]' "${file}"; then
    fail "I: ${file##*/} contains an em or en dash"
  fi
done

printf '%s\n' \
  'session failure report test: PASS (a reason the login screen reads, the log' \
  'that survives a reboot, a clean sign out left alone, the better reason kept,' \
  'a busy scope explained, nothing created in a home, a bounded backoff)'

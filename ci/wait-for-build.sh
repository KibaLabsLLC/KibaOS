#!/usr/bin/env bash
# wait-for-build.sh: wait on the detached build container for at most MINUTES,
# then report whether it is still running.
#
# The build does not run in a foreground step: a foreground step holds the job
# until the build ends, and a job that is cancelled or reaches its timeout
# there takes the whole compile with it. Started detached, the build keeps
# compiling while the job waits here, for at most the minutes it is given.
#
# The log lines the build printed since the last window are printed here, so
# the compile is followed in the Actions logs instead of only when the build
# ends, and the next window starts where this one stopped. Duplicate lines are
# possible at a window boundary, and nothing else is lost.
#
# Outputs:
#   running     true while the container is still building, false once it has
#               stopped or as soon as it is gone
#   exit-code   the container's exit status
#
# Usage:
#   wait-for-build.sh [container] [minutes]
set -Eeuo pipefail

container=${1:-kibaos-build}
minutes=${2:-45}
[[ $minutes =~ ^[0-9]+$ ]] || {
    printf 'ci/wait-for-build.sh: minutes must be a count: %s\n' "$minutes" >&2
    exit 2
}

# The poll interval and the log position are overridable so the test can run
# without waiting ten seconds per poll or touching the real build directory.
poll=${KIBAOS_BUILD_POLL_SECONDS:-10}
# The log position belongs in a temporary directory, not in the checkout: a
# build that ran as root can leave .build unwritable, and a stamp that cannot
# be written costs only the window, because every print then covers the whole
# log. A missing stamp is a slower log, never a failed step.
stamp=${KIBAOS_BUILD_LOG_STAMP:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/kibaos-build-log-stamp}
if ! { mkdir -p "$(dirname "$stamp")" 2>/dev/null && : >"$stamp" 2>/dev/null; }; then
    stamp=''
fi

# The state of the container, as "running exit-code". A container that is
# gone reports "false ?", which the caller reads as stopped.
read_state() {
    local running=true code='?'
    IFS=$' \t' read -r running code < <(
        docker inspect -f '{{.State.Running}} {{.State.ExitCode}}' "$container" 2>/dev/null ||
            printf 'false ?\n'
    )
    [[ $running == true || $running == false ]] || running=false
    printf '%s %s\n' "$running" "$code"
}

# The lines the container printed since the last window. The position is
# written after the lines are printed, one second back so a line written
# between the query and the write is still printed next time.
print_new_logs() {
    local since=''
    if [[ -n $stamp && -s $stamp ]]; then
        since=$(cat "$stamp") || since=''
    fi
    if [[ -n $since ]]; then
        docker logs --since "$since" "$container" 2>/dev/null || true
    else
        docker logs "$container" 2>/dev/null || true
    fi
    if [[ -n $stamp ]]; then
        { date -u -d '-1 second' +%Y-%m-%dT%H:%M:%SZ >"$stamp" ||
          date -u +%Y-%m-%dT%H:%M:%SZ >"$stamp"; } 2>/dev/null || stamp=''
    fi
}

read -r running exit_code <<<"$(read_state)"
deadline=$((SECONDS + minutes * 60))

print_new_logs
while [[ $running == true ]]; do
    (( SECONDS < deadline )) || break
    sleep "$poll"
    read -r running exit_code <<<"$(read_state)"
    print_new_logs
done

printf 'Build container %s: running=%s exit-code=%s\n' \
    "$container" "$running" "$exit_code"

# A build that stopped with a code is a failed build, and the code on its own
# says nothing about where it stopped. An annotation puts it in the run's
# summary, beside the log lines that came before it.
if [[ $running == false && $exit_code != 0 && $exit_code != '?' ]]; then
    # A container that has just stopped can still have its last lines in the
    # daemon's log copier rather than in the file docker logs reads. The window
    # above then ends at whatever was written a moment earlier, and the message
    # that says why the build stopped is missing from it: the log ends at the
    # last command that started, with no error and nothing to read. A second
    # read after a short pause has those lines.
    sleep "${KIBAOS_BUILD_TAIL_PAUSE:-2}"
    printf '\n===== tail of the build log =====\n'
    docker logs --tail 60 "$container" 2>/dev/null || true
    printf '::error::the build container exited with code %s; the failing step is in the log above\n' \
        "$exit_code"
fi

if [[ -n ${GITHUB_OUTPUT:-} ]]; then
    {
        printf 'running=%s\n' "$running"
        printf 'exit-code=%s\n' "$exit_code"
    } >>"$GITHUB_OUTPUT"
fi

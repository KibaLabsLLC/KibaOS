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

# docker logs splits the container's two streams onto its own: the container's
# stdout goes to this script's stdout, its stderr to this script's stderr. So
# `2>/dev/null` does not hide an error from the docker command, it drops every
# line the build itself wrote to stderr. That is where `set -x` traces, every
# `echo >&2` and makepkg's own "a failure occurred in build()" go, and the log
# printed without them ends at the last line written to stdout, which is always
# the line just before the reason. Both streams are kept here.
container_logs() {
    docker logs "$@" 2>&1 || true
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
        container_logs --since "$since" "$container"
    else
        container_logs "$container"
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

# The step's outputs are written before any verdict below: the workflow reads
# them from a step that failed too, and a missing output reads as a success in
# the conditions that use it.
if [[ -n ${GITHUB_OUTPUT:-} ]]; then
    {
        printf 'running=%s\n' "$running"
        printf 'exit-code=%s\n' "$exit_code"
    } >>"$GITHUB_OUTPUT"
fi

# The reason a stopped build gives, from the lines the build wrote. ninja
# writes "FAILED: <output>" and then the compiler's first diagnostic under
# it; makepkg writes "==> ERROR: A failure occurred in <function>". Neither
# is written by a finished build: the patch-series step prints its own
# "error: patch failed:" for every patch it skips and carries on, and that
# line is not one of these.
build_verdict() {
    awk '
      /^FAILED: / { failed = $0; next }
      failed != "" && /:[0-9]+:[0-9]+: (error|fatal error): / {
        print failed
        print
        exit
      }
      /^==> ERROR: A failure occurred in/ { print; exit }
    ' "$1"
}

# The log position belongs in a temporary directory, not in the checkout, and
# the way the whole log is read once here belongs beside it.
verdict_file="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/kibaos-build-verdict.log"
verdict=''
if [[ $running == false ]]; then
    container_logs "$container" >"$verdict_file" 2>&1 || true
    verdict="$(build_verdict "$verdict_file")"
fi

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
    container_logs --tail 60 "$container"
    if [[ -z $verdict ]]; then
        verdict="$(build_verdict "$verdict_file")"
    fi
    # The annotation is what a reader of the run sees without the job log, and
    # an exit code alone sends them into twenty thousand lines to find the one
    # FAILED line that stopped it.
    printf '\n===== what stopped the build =====\n'
    printf '%s\n' "${verdict:-no FAILED: line and no failure in build() in the log}"
    reason=${verdict:-the reason is not in the log, see the tail above}
    printf '::error::the build container exited with code %s: %s\n' \
        "$exit_code" "${reason//$'\n'/ | }"
    if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
        {
            printf '### The build container exited with code %s\n\n' "$exit_code"
            printf '```\n%s\n```\n' \
                "${verdict:-no FAILED: line and no failure in build() in the log}"
        } >>"$GITHUB_STEP_SUMMARY"
    fi
fi

# A build that wrote its failure and still exited 0 is a failed build whose
# status does not describe it. The package build refuses this on its own side
# (chromiumos-ash/PKGBUILD reads ninja's status, and the resumed build
# refuses an output no finished build recorded); this is the same refusal for
# any step in the container that reported success around a failure.
if [[ $running == false && $exit_code == 0 && -n $verdict ]]; then
    printf '\n===== a build that reported success wrote this =====\n'
    printf '%s\n' "$verdict"
    printf '::error::the build container exited with code 0 but wrote a failure: %s\n' \
        "${verdict//$'\n'/ | }"
    if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
        {
            printf '### The build reported success and wrote a failure\n\n'
            printf '```\n%s\n```\n' "$verdict"
        } >>"$GITHUB_STEP_SUMMARY"
    fi
    exit 1
fi

# The window is the time this job has for the compile, and it is shorter than
# the job on purpose. A build still running when it ends has no artifact to
# collect, and the steps after this one would fail on a file that was never
# written; say that here instead.
if [[ $running == true ]]; then
    printf '::error::the build container was still running after %s minutes; this job has no artifact from it\n' \
        "$minutes"
    exit 1
fi

#!/usr/bin/env bash
# Which patches in patches/SERIES still apply to a bootstrapped Lumen tree.
#
# CI used to report "Patch series applied cleanly: 20 patches (9 skipped)" and
# count a skip as clean, so nine patches stopped applying to Lumen while that
# line stayed green. The compile then stopped on the member a skipped patch was
# written to add ("no member named 'kShellWindowId_DefaultContainer' in
# namespace 'ash'"), which is forty thousand lines after the line that hid it.
#
# This is the worklist that line should have been: one line per patch, the
# status the series check gives it, and for a patch that no longer applies
# without a decision in patches/STATUS, the first file and hunk that does not
# fit. It exits 1 when anything is drift, so it can be run in a loop while a
# series is rebased, and 0 when every patch applies or is recorded as carried
# or obsolete.
#
# The patches are checked against the tree's index, which the bootstrap leaves
# at the pinned revision. A working copy that already carries the series, which
# ci/refresh-bootstrap-series.sh leaves behind, therefore does not change the
# answer, and nothing in the tree is written.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PATCH_DIR="${PATCH_DIR:-${REPO_ROOT}/patches}"
SERIES_FILE="${SERIES_FILE:-${PATCH_DIR}/SERIES}"
STATUS_FILE="${STATUS_FILE:-${PATCH_DIR}/STATUS}"

# The tree the bootstrap leaves behind. --tree wins, then the two names the
# other scripts use for the same directory, so a person who has one of them
# exported does not have to say it twice.
if [[ -n "${KIBAOS_LUMEN_TREE:-}" ]]; then
  TREE="${KIBAOS_LUMEN_TREE}"
elif [[ -n "${KIBAOS_BOOTSTRAP_TARGET:-}" ]]; then
  TREE="${KIBAOS_BOOTSTRAP_TARGET}/src"
else
  TREE="${KIBAOS_WORKDIR:-/mnt/build/kibaos-work}/lumen-bootstrap/src"
fi

verbose=0
json=0

usage() {
  cat <<'EOF'
Usage: ci/diagnose-patch-drift.sh [options]

Prints, for every patch in patches/SERIES, whether it applies to a
bootstrapped Lumen tree, and where the first failure is when it does not.

One line per patch, tab separated:

  apply	<name>
  carried	<name>	<file>	<line>
  obsolete	<name>	<file>	<line>
  drift	<name>	<file>	<line>

<file> and <line> are "-" for an applied patch, and <line> is "-" when the
failure names no file of its own (a missing file, for example). `carried` and
`obsolete` are decisions recorded in patches/STATUS; `drift` is a patch that
no longer applies and has no decision. The last line is the count,
"21 apply, 2 carried, 0 obsolete, 0 drift".

Options:
  --tree PATH   Lumen tree to check. Default: $KIBAOS_LUMEN_TREE, else
                $KIBAOS_BOOTSTRAP_TARGET/src, else the bootstrap default.
  --verbose     Print the tree and revision, and the failure output for each
                patch that does not apply.
  --json        Print one JSON object instead of those lines.
  -h, --help    Show this help.

Exit: 0 when no patch is drift, 1 when any is, 2 on a usage error.

Environment:
  KIBAOS_LUMEN_TREE=/path/to/src
  PATCH_DIR=/path/to/patches
  SERIES_FILE=/path/to/patches/SERIES
  STATUS_FILE=/path/to/patches/STATUS
EOF
}

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --tree)
      if [[ "$#" -lt 2 || -z "${2:-}" ]]; then
        echo "--tree needs a path" >&2
        usage >&2
        exit 2
      fi
      TREE="$2"
      shift 2
      ;;
    --verbose)
      verbose=1
      shift
      ;;
    --json)
      json=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

command -v git >/dev/null 2>&1 || {
  echo "diagnose-patch-drift: git is required" >&2
  exit 2
}

[[ -d "${TREE}" ]] || {
  echo "diagnose-patch-drift: no Lumen tree at ${TREE}" >&2
  echo "Bootstrap it first, or pass --tree." >&2
  exit 2
}
[[ -r "${SERIES_FILE}" ]] || {
  echo "diagnose-patch-drift: no patch series at ${SERIES_FILE}" >&2
  exit 2
}

# A tree of files is not a tree the series can be checked against: the check
# needs the revision the patches were written for, and git is what holds it.
if ! git -C "${TREE}" rev-parse --git-dir >/dev/null 2>&1; then
  echo "diagnose-patch-drift: ${TREE} is not a git checkout" >&2
  exit 2
fi
revision="$(git -C "${TREE}" rev-parse HEAD 2>/dev/null)" || {
  echo "diagnose-patch-drift: ${TREE} has no HEAD to check against" >&2
  exit 2
}

mapfile -t series < <(
  sed -E 's/[[:space:]]+#.*$//; /^[[:space:]]*($|#)/d; s/^[[:space:]]+//; s/[[:space:]]+$//' \
    "${SERIES_FILE}"
)
if [[ "${#series[@]}" -eq 0 ]]; then
  echo "diagnose-patch-drift: the series is empty: ${SERIES_FILE}" >&2
  exit 2
fi

declare -A status_of=()
if [[ -r "${STATUS_FILE}" ]]; then
  while IFS=$'\t' read -r state name evidence; do
    [[ -z "${state}" || "${state}" == \#* ]] && continue
    case "${state}" in
      carried|obsolete) status_of["${name}"]="${state}" ;;
      *)
        echo "diagnose-patch-drift: unknown status '${state}' in ${STATUS_FILE}" >&2
        exit 2
        ;;
    esac
  done <"${STATUS_FILE}"
fi

if (( verbose )); then
  echo "diagnose-patch-drift: ${TREE} at ${revision:0:12}" >&2
  echo "diagnose-patch-drift: ${#series[@]} patches in ${SERIES_FILE}" >&2
fi

# The check runs against a scratch index seeded from HEAD.
#
# Applying each patch to the index, rather than checking each one against the
# pinned tree alone, is what makes the answer the one CI got: a patch may reach
# for a line a patch before it added, and checking it alone would report a skip
# that a real series does not have. The tree's own index is never touched, and
# neither is its working copy, so the compile tree stays as it was.
work="$(mktemp -d "${TMPDIR:-/tmp}/kibaos-drift.XXXXXX")"
index="${work}/index"
err="${work}/error"
trap 'rm -rf "${work}"' EXIT

(
  export GIT_INDEX_FILE="${index}"
  git -C "${TREE}" read-tree HEAD
)

applied=0
carried=0
obsolete=0
drift=0
records=()
drift_names=()

escape_json() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  value="${value//$'\t'/\\t}"
  printf '%s' "${value}"
}

for patch_name in "${series[@]}"; do
  patch_path="${PATCH_DIR}/${patch_name}"
  file="-"
  line="-"

  if [[ ! -r "${patch_path}" ]]; then
    state="drift"
    file="missing"
    printf 'diagnose-patch-drift: %s is listed in the series but there is no file at %s\n' \
      "${patch_name}" "${patch_path}" >&2
    records+=("drift	${patch_name}	${file}	${line}")
    drift=$((drift + 1))
    drift_names+=("${patch_name}")
    continue
  fi

  if GIT_INDEX_FILE="${index}" git -C "${TREE}" apply --cached --check \
      --whitespace=error-all "${patch_path}" 2>"${err}"; then
    # Applied to the scratch index only, so the patch after this one sees the
    # tree this one produces.
    GIT_INDEX_FILE="${index}" git -C "${TREE}" apply --cached \
      --whitespace=error-all "${patch_path}"
    state="apply"
    if [[ -n "${status_of[${patch_name}]:-}" ]]; then
      # The STATUS line says this patch does not apply, and it does: the
      # decision has to be re-read, which the series check calls a failure.
      state="stale"
      file="${STATUS_FILE}"
    fi
    records+=("${state}	${patch_name}	-	-")
    if [[ ${state} == "stale" ]]; then
      drift=$((drift + 1))
      drift_names+=("${patch_name}")
    else
      applied=$((applied + 1))
    fi
    continue
  fi

  # "error: patch failed: <file>:<line>" names both halves of the answer, and
  # that is the first line git apply writes about a hunk that does not fit.
  # The rest of the output is printed by --verbose, and it is the message a
  # person needs when the line is not enough.
  while IFS= read -r failure; do
    if [[ "${failure}" =~ ^error:\ patch\ failed:\ (.*):([0-9]+)$ ]]; then
      file="${BASH_REMATCH[1]}"
      line="${BASH_REMATCH[2]}"
      break
    fi
    if [[ "${file}" == "-" && "${failure}" =~ ^error:\ ([^:]+):\ (.*)$ ]]; then
      # No hunk line: a missing file or a whitespace error. The file is still
      # worth naming, because it is the path the rebase has to look at.
      file="${BASH_REMATCH[1]}"
    fi
  done <"${err}"

  if [[ -n "${status_of[${patch_name}]:-}" ]]; then
    state="${status_of[${patch_name}]}"
    case "${state}" in
      carried) carried=$((carried + 1)) ;;
      obsolete) obsolete=$((obsolete + 1)) ;;
    esac
    if (( verbose )); then
      echo "diagnose-patch-drift: ${patch_name} is ${state}:" >&2
      sed 's/^/  /' "${err}" >&2
    fi
  else
    state="drift"
    drift=$((drift + 1))
    drift_names+=("${patch_name}")
    if (( verbose )); then
      echo "diagnose-patch-drift: ${patch_name} is drift:" >&2
      sed 's/^/  /' "${err}" >&2
    fi
  fi

  records+=("${state}	${patch_name}	${file}	${line}")
done

if (( json )); then
  printf '{"tree":"%s","revision":"%s","apply":%d,"carried":%d,"obsolete":%d,"drift":%d,"patches":[' \
    "$(escape_json "${TREE}")" "$(escape_json "${revision}")" \
    "${applied}" "${carried}" "${obsolete}" "${drift}"
  first=1
  for record in "${records[@]}"; do
    IFS=$'\t' read -r status name file line <<<"${record}"
    (( first )) || printf ','
    first=0
    printf '{"status":"%s","patch":"%s","file":"%s","line":"%s"}' \
      "${status}" "$(escape_json "${name}")" \
      "$(escape_json "${file}")" "$(escape_json "${line}")"
  done
  printf ']}\n'
else
  for record in "${records[@]}"; do
    printf '%s\n' "${record}"
  done
  printf '%d apply, %d carried, %d obsolete, %d drift\n' \
    "${applied}" "${carried}" "${obsolete}" "${drift}"
fi

if (( drift )); then
  # Named again, in the one sentence a person reads before opening a patch: the
  # count alone does not say which patches, and which ones are the worklist.
  printf 'diagnose-patch-drift: %d patch(es) are drift: %s\n' \
    "${drift}" "${drift_names[*]}" >&2
  exit 1
fi

exit 0

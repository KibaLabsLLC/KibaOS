#!/bin/bash
# Verify that patches/SERIES applies to the pinned Lumen source.
#
# The line this script printed used to count a patch that no longer applied as
# part of a series that applied "cleanly": CI said "Patch series applied
# cleanly: 20 patches (9 skipped)" and stayed green while nine patches were
# dropped from the build. A dropped patch is not a warning. Either the pinned
# tree already carries the change, or the file the patch edits is not in this
# fork at all; both are decisions, and patches/STATUS is where they are
# written down with the evidence that was checked. Everything else is drift,
# and drift fails this script.
#
# So each patch in the series is one of four things:
#
#   applied    it applies to the tree, and it is applied.
#   carried    it does not apply because the pinned tree already has the
#              change. patches/STATUS says so.
#   obsolete   it does not apply because the file or subsystem it edits does
#              not exist in the pinned tree. patches/STATUS says so.
#   drift      it does not apply and patches/STATUS says nothing about it.
#
# Only drift fails, and a STATUS entry that has gone stale (the patch applies
# after all) fails too, so a line here cannot sit in front of a real skip. The
# run carries on past a drift so a rebase gets the whole worklist at once
# rather than one patch per dispatch.
#
# The scratch worktree is made from CHROME_SRC, and the patches are applied in
# series order to it, so a patch may build on what the patch before it added.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CHROME_SRC="${CHROME_SRC:-${REPO_ROOT}/chromium_dev/src}"
PATCH_DIR="${PATCH_DIR:-${REPO_ROOT}/patches}"
SERIES_FILE="${SERIES_FILE:-${PATCH_DIR}/SERIES}"
STATUS_FILE="${STATUS_FILE:-${PATCH_DIR}/STATUS}"
WORKDIR="${KIBAOS_WORKDIR:-/mnt/build/kibaos-work}"
BASE_REF="${KIBAOS_PATCH_BASE_REF:-HEAD}"
VERIFY_DIR="${KIBAOS_PATCH_VERIFY_DIR:-}"
keep=0
expect_tree_match=0

usage() {
  cat <<'EOF'
Usage: ci/verify-patch-series.sh [options]

Creates a detached scratch git worktree from CHROME_SRC, then applies every
patch listed in patches/SERIES in order. It exits non-zero on the first
unreadable series, and at the end on any patch that no longer applies unless
patches/STATUS records it as carried or obsolete.

Options:
  --base-ref REF  Git ref in CHROME_SRC to verify against. Default: HEAD.
  --keep          Keep the scratch worktree for inspection after failure/success.
  --expect-tree-match
                  After applying the series, require every file changed in the
                  CHROME_SRC working tree (tracked modifications and untracked
                  additions) to byte-match the patched scratch worktree. This
                  proves the series fully reproduces the current source state.
  -h, --help      Show this help.

Environment:
  CHROME_SRC=/path/to/chromium/src
  PATCH_DIR=/path/to/patches
  SERIES_FILE=/path/to/patches/SERIES
  STATUS_FILE=/path/to/patches/STATUS
  KIBAOS_WORKDIR=/mnt/build/kibaos-work
  KIBAOS_PATCH_VERIFY_DIR=/explicit/scratch/worktree
  KIBAOS_PATCH_BASE_REF=HEAD
EOF
}

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --base-ref)
      if [[ "$#" -lt 2 ]]; then
        echo "--base-ref requires a value" >&2
        exit 2
      fi
      BASE_REF="$2"
      shift 2
      ;;
    --keep)
      keep=1
      shift
      ;;
    --expect-tree-match)
      expect_tree_match=1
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

need() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing required command: $1" >&2
    exit 1
  }
}

need git

if ! git -C "${CHROME_SRC}" rev-parse --git-dir >/dev/null 2>&1; then
  echo "Chromium source git repo not found: ${CHROME_SRC}" >&2
  exit 1
fi
if [[ ! -r "${SERIES_FILE}" ]]; then
  echo "Patch series file not found: ${SERIES_FILE}" >&2
  exit 1
fi

mapfile -t series < <(
  sed -E 's/[[:space:]]+#.*$//; /^[[:space:]]*($|#)/d; s/^[[:space:]]+//; s/[[:space:]]+$//' \
    "${SERIES_FILE}"
)
if [[ "${#series[@]}" -eq 0 ]]; then
  echo "Patch series is empty: ${SERIES_FILE}" >&2
  exit 1
fi

declare -A status_of=()
declare -A evidence_of=()
if [[ -r "${STATUS_FILE}" ]]; then
  while IFS=$'\t' read -r state name evidence; do
    [[ -z "${state}" || "${state}" == \#* ]] && continue
    case "${state}" in
      carried|obsolete) ;;
      *)
        echo "Unknown status '${state}' in ${STATUS_FILE}" >&2
        exit 2
        ;;
    esac
    if [[ -z "${name}" || -z "${evidence}" ]]; then
      echo "Incomplete line in ${STATUS_FILE}: ${state} ${name}" >&2
      echo "Expected: <status> <TAB> <patch> <TAB> <what was checked>" >&2
      exit 2
    fi
    if [[ -n "${status_of[${name}]:-}" ]]; then
      echo "Duplicate status entry in ${STATUS_FILE}: ${name}" >&2
      exit 2
    fi
    status_of["${name}"]="${state}"
    evidence_of["${name}"]="${evidence}"
  done <"${STATUS_FILE}"
fi

declare -A seen=()
for patch_name in "${series[@]}"; do
  if [[ -n "${seen[${patch_name}]:-}" ]]; then
    echo "Duplicate patch in series: ${patch_name}" >&2
    exit 1
  fi
  seen["${patch_name}"]=1

  case "${patch_name}" in
    /*|*..*|*//*)
      echo "Unsafe patch path in series: ${patch_name}" >&2
      exit 1
      ;;
  esac

  if [[ ! -r "${PATCH_DIR}/${patch_name}" ]]; then
    echo "Patch listed in series is missing: ${PATCH_DIR}/${patch_name}" >&2
    exit 1
  fi
done

# A status entry for a patch the series does not name is a typo that would
# leave the patch it meant to decide undecided, so it is a usage error.
for patch_name in "${!status_of[@]}"; do
  if [[ -z "${seen[${patch_name}]:-}" ]]; then
    echo "Status recorded for a patch that is not in the series: ${patch_name}" >&2
    echo "Both sides are in ${STATUS_FILE} and ${SERIES_FILE}." >&2
    exit 2
  fi
done

created_worktree=0
if [[ -z "${VERIFY_DIR}" ]]; then
  install -d -m 755 "${WORKDIR}"
  VERIFY_DIR="$(mktemp -d "${WORKDIR}/kibaos-patch-verify.XXXXXX")"
  rmdir "${VERIFY_DIR}"
  created_worktree=1
fi

cleanup() {
  # Set only once the tree-match block runs; empty otherwise, and `rm -f`
  # is content with that.
  rm -f -- "${series_paths:-}" "${not_applied_paths:-}" "${status_out:-}" "${reported:-}" "${VERIFY_DIR}.err" 2>/dev/null || true
  if [[ "${keep}" == "1" ]]; then
    echo "Keeping patch verification worktree: ${VERIFY_DIR}" >&2
    return
  fi
  if [[ "${created_worktree}" == "1" && -d "${VERIFY_DIR}" ]]; then
    git -C "${CHROME_SRC}" worktree remove --force "${VERIFY_DIR}" >/dev/null 2>&1 || \
      rm -rf "${VERIFY_DIR}"
  fi
}
trap cleanup EXIT

if [[ -e "${VERIFY_DIR}" ]]; then
  echo "Verification directory already exists: ${VERIFY_DIR}" >&2
  exit 1
fi

git -C "${CHROME_SRC}" worktree add --detach --quiet "${VERIFY_DIR}" "${BASE_REF}"

applied=0
carried=0
obsolete=0
drift=0
stale_status=0
applied_patches=()
not_applied_patches=()
drift_patches=()
drift_reasons=()
stale_patches=()

for patch_name in "${series[@]}"; do
  patch_path="${PATCH_DIR}/${patch_name}"
  echo "==> Checking ${patch_name}"
  if git -C "${VERIFY_DIR}" apply --check --whitespace=error-all "${patch_path}" 2>"${VERIFY_DIR}.err"; then
    if [[ -n "${status_of[${patch_name}]:-}" ]]; then
      # A STATUS line that says a patch does not apply while it does is a
      # decision to re-read, not a failure to paper over: the next reader
      # would take the line as still true.
      echo "  ${patch_name} applies, but ${STATUS_FILE} records it as ${status_of[${patch_name}]}" >&2
      stale_patches+=("${patch_name}")
      stale_status=$((stale_status + 1))
    fi
    git -C "${VERIFY_DIR}" apply --whitespace=error-all "${patch_path}"
    applied_patches+=("${patch_name}")
    applied=$((applied + 1))
    continue
  fi

  if [[ -n "${status_of[${patch_name}]:-}" ]]; then
    echo "  ${status_of[${patch_name}]}: ${evidence_of[${patch_name}]}"
    not_applied_patches+=("${patch_name}")
    case "${status_of[${patch_name}]}" in
      carried) carried=$((carried + 1)) ;;
      obsolete) obsolete=$((obsolete + 1)) ;;
    esac
    continue
  fi

  # A patch that has stopped applying and has no decision recorded is drift,
  # which is the failure this script exists for. The run carries on so the
  # report is the whole worklist.
  echo "  ${patch_name} does not apply to ${BASE_REF}" >&2
  sed 's/^/    /' "${VERIFY_DIR}.err" >&2
  drift_patches+=("${patch_name}")
  drift_reasons+=("$(grep -m1 -E '^error: ' "${VERIFY_DIR}.err" || head -1 "${VERIFY_DIR}.err")")
  drift=$((drift + 1))
done
rm -f -- "${VERIFY_DIR}.err"

git -C "${VERIFY_DIR}" diff --check

if [[ "${expect_tree_match}" == "1" ]]; then
  echo "==> Checking patched worktree against CHROME_SRC working tree"
  # What this compares, and what it deliberately does not.
  #
  # A Chromium checkout is two things in one directory: a git tree, and a set
  # of directories gclient puts there. `git status` reports the second kind as
  # typechanges and untracked directories, because git recorded a file or a
  # gitlink where a real directory now sits. On this tree that is 134 entries,
  # none of which any patch touches.
  #
  # The old check asked `[[ -f ]]` and called everything that was not a
  # regular file a working tree delete, so all 134 counted as mismatches and
  # the gate read FAIL whatever the patches did. It could not distinguish a
  # patch that failed to reproduce a file from a toolchain directory gclient
  # had checked out, which means it never answered the question it was asked.
  #
  # The status code answers it instead. A typechange or an untracked directory
  # is gclient's business and is counted, not failed. A regular file has to
  # byte-match, whether or not the series claims it: a modified file that no
  # patch records is drift, and catching that is most of the value here. A
  # delete fails only when the series touches the path, because a file deleted
  # for unrelated reasons is not the series' problem and a file the series is
  # supposed to produce going missing is.
  mismatches=0
  external=0
  compared=0
  series_paths="${TMPDIR:-/tmp}/kibaos-series-paths.$$"
  not_applied_paths="${TMPDIR:-/tmp}/kibaos-not-applied-paths.$$"
  status_out="${TMPDIR:-/tmp}/kibaos-series-status.$$"
  reported="${TMPDIR:-/tmp}/kibaos-series-reported.$$"
  # Only the patches this run applied own their files. A patch the tree
  # already carries, or one whose files are gone, says nothing about a tree it
  # does not fit, so its paths are neither claimed by the series nor required
  # to match; they are recorded separately and counted as external below.
  : >"${series_paths}"
  for patch_name in "${applied_patches[@]}"; do
    sed -n 's|^+++ b/||p' "${PATCH_DIR}/${patch_name}" >>"${series_paths}"
  done
  sort -u -o "${series_paths}" "${series_paths}"
  : >"${not_applied_paths}"
  for patch_name in "${not_applied_patches[@]}"; do
    sed -n 's|^+++ b/||p' "${PATCH_DIR}/${patch_name}" >>"${not_applied_paths}"
  done
  sort -u -o "${not_applied_paths}" "${not_applied_paths}"
  # One enumeration. `git status` over a Chromium checkout is not cheap, and
  # asking it once per patched path would take hours.
  git -C "${CHROME_SRC}" status --porcelain --untracked-files=all >"${status_out}"
  cut -c4- "${status_out}" | sort -u >"${reported}"

  while IFS= read -r line; do
    code="${line:0:2}"
    src_file="${line:3}"
    case "${code}" in
      *T*)
        external=$((external + 1))
        continue
        ;;
      *D*)
        if grep -Fxq -- "${src_file}" "${series_paths}"; then
          echo "The series touches a file the working tree deleted: ${src_file}" >&2
          mismatches=$((mismatches + 1))
        else
          external=$((external + 1))
        fi
        continue
        ;;
    esac
    if grep -Fxq -- "${src_file}" "${not_applied_paths}" &&
       ! grep -Fxq -- "${src_file}" "${series_paths}"; then
      external=$((external + 1))
      continue
    fi
    if [[ -d "${CHROME_SRC}/${src_file}" ]]; then
      external=$((external + 1))
      continue
    fi
    if [[ ! -f "${CHROME_SRC}/${src_file}" ]]; then
      echo "Not a regular file and not reported as a delete: ${src_file}" >&2
      mismatches=$((mismatches + 1))
      continue
    fi
    compared=$((compared + 1))
    if ! cmp -s "${CHROME_SRC}/${src_file}" "${VERIFY_DIR}/${src_file}"; then
      echo "Series does not reproduce working tree file: ${src_file}" >&2
      mismatches=$((mismatches + 1))
    fi
  done <"${status_out}"

  # A patch that changes nothing in the tree it is supposed to change is a
  # patch that has quietly stopped doing its job. The comparison above cannot
  # see that, because a file nobody modified never reaches `git status` at all.
  missing=0
  while IFS= read -r src_file; do
    [[ -n "${src_file}" ]] || continue
    echo "The series claims a file the working tree does not carry: ${src_file}" >&2
    missing=$((missing + 1))
  done < <(comm -23 "${series_paths}" "${reported}")
  if (( missing )); then
    mismatches=$((mismatches + missing))
  fi

  if [[ "${mismatches}" -gt 0 ]]; then
    echo "Series/tree mismatch count: ${mismatches}" >&2
    echo "Scratch worktree: ${VERIFY_DIR}" >&2
    keep=1
    exit 1
  fi
  echo "Series reproduces the working tree: OK" \
    "(${compared} files compared, ${external} gclient paths skipped)"
fi

total="${#series[@]}"

if (( stale_status )); then
  printf 'Patch status entries that no longer hold: %d\n' "${stale_status}" >&2
  for patch_name in "${stale_patches[@]}"; do
    printf '  %s: it applies; remove it from %s or explain why\n' \
      "${patch_name}" "${STATUS_FILE}" >&2
  done
fi

if (( drift )); then
  printf 'Patch series does not apply to %s: %d applied, %d carried, %d obsolete, %d without a decision\n' \
    "${BASE_REF}" "${applied}" "${carried}" "${obsolete}" "${drift}" >&2
  printf 'Patch that no longer applies: %s\n' "${drift_patches[@]}" >&2
  for i in "${!drift_patches[@]}"; do
    printf '  %s: %s\n' "${drift_patches[i]}" "${drift_reasons[i]}" >&2
  done
  printf '  rebase it, or record it as carried or obsolete in %s\n' "${STATUS_FILE}" >&2
  exit 1
fi

if (( stale_status )); then
  exit 1
fi

if (( carried + obsolete )); then
  printf 'Patch series verified against %s: %d applied, %d carried, %d obsolete (%d in the series)\n' \
    "${BASE_REF}" "${applied}" "${carried}" "${obsolete}" "${total}"
else
  printf 'Patch series applies cleanly: %d patches\n' "${applied}"
fi

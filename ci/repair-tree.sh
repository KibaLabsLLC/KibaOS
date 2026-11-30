#!/usr/bin/env bash
# Repair, in every directory, the GN files the Lumen pruner broke.
#
# The pruner removed value lines from the GN files gn loads, and emptied or
# short-listed the `sources`/`inputs` lists gnrt generates. The first stops gn
# evaluating the graph; the second only surfaces in rustc_wrapper.py, on files
# rustc discovered and GN never declared, thousands of targets later.
# ci/repair-pruned-gn.py repairs both. This script is the entry point the
# package build and the wrappers call, so a file found broken in one directory
# is repaired in every directory in the same pass.
#
# The repair puts lines back from upstream, so the pass takes a mirror by
# default -- Chromium's own tree at pins/chromium.sha, fetched blobless into
# chromium-mirror/ at this repository's root the way the CI jobs do, and never
# the checkout being repaired: aligning a file against the tree it sits in
# would adopt the pruner's own copy. A mirror that cannot be fetched is a
# warning. The rust crate lists are still refilled from the vendored crates
# without one; a file only upstream can align is then reported as skipped
# rather than guessed at.
#
# The GN repair is fatal: a file that does not parse, or one rustc finds more
# files in than GN declares, fails here instead of hours into ninja nowhere
# near the cause. --strict is accepted so the callers that pass it keep
# working; there is no advisory stage left to promote.
set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(cd -- "${script_dir}/.." && pwd -P)

tree=
chromium=${KIBAOS_CHROMIUM_MIRROR:-}
mirror_given=${chromium:+1}
ref=${KIBAOS_CHROMIUM_REF:-}
default_mirror=${KIBAOS_CHROMIUM_MIRROR_DIR:-${repo_root}/chromium-mirror}
chromium_remote=${KIBAOS_CHROMIUM_REMOTE:-https://github.com/chromium/chromium.git}
report_only=0
jobs=
discovery_procs=

usage() {
    cat <<'EOF'
usage: ci/repair-tree.sh --tree DIR [options]

Repair, in place and in every directory, the GN files the Lumen pruner
broke: value lines it deleted, and the rust crate `sources`/`inputs` lists
it emptied or left short of the vendored crate.

  --tree DIR          the synced, patched source root (required)
  --chromium DIR      chromium mirror checkout, for the lines only upstream
                      carries (default: chromium-mirror/ at this repository's
                      root, fetched at the pin when it is not there yet)
  --ref REF           the revision the mirror carries (default: the one
                      pins/chromium.sha names)
  --jobs N            files read at once; discovery walks the tree on a
                      thread of its own while N workers repair what it finds
                      (default: the tool's own, from the processor count)
  --discovery-procs N processes that classify files; parsing holds the GIL,
                      so processes are what overlap it (default: the tool's,
                      up to 4; 1 stays in one process)
  --report-only       name what would be repaired and write nothing
  --strict            accepted for the callers that pass it; the GN repair is
                      always fatal
  -h, --help          this text

KIBAOS_CHROMIUM_MIRROR and KIBAOS_CHROMIUM_REF are read as --chromium and
--ref, so the package build passes its pair through unchanged;
KIBAOS_CHROMIUM_MIRROR_DIR names where the default mirror is fetched and
KIBAOS_CHROMIUM_REMOTE the Chromium repository it comes from.
EOF
}

die() {
    printf 'repair-tree: %s\n' "$*" >&2
    exit 2
}

while (( $# )); do
    case $1 in
        --tree)
            [[ $# -ge 2 && -n $2 ]] || die "--tree needs a directory"
            tree=$2
            shift 2
            ;;
        --chromium)
            [[ $# -ge 2 && -n $2 ]] || die "--chromium needs a directory"
            chromium=$2
            mirror_given=1
            shift 2
            ;;
        --ref)
            [[ $# -ge 2 && -n $2 ]] || die "--ref needs a revision"
            ref=$2
            shift 2
            ;;
        --jobs)
            [[ $# -ge 2 && $2 =~ ^[0-9]+$ ]] || die "--jobs needs a number"
            (( 10#$2 >= 1 )) || die "--jobs must be at least 1"
            jobs=$2
            shift 2
            ;;
        --discovery-procs)
            [[ $# -ge 2 && $2 =~ ^[0-9]+$ ]] ||
                die "--discovery-procs needs a number"
            (( 10#$2 >= 1 )) || die "--discovery-procs must be at least 1"
            discovery_procs=$2
            shift 2
            ;;
        --report-only)
            report_only=1
            shift
            ;;
        --strict)
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage >&2
            die "unknown argument: $1"
            ;;
    esac
done

# ---------------------------------------------------------------------------
# Setup checks: stop before touching a tree rather than half way through it.
# ---------------------------------------------------------------------------

[[ -n ${tree} ]] || { usage >&2; die "--tree is required"; }
[[ -d ${tree} ]] || die "no such tree: ${tree}"
tree=$(cd -- "${tree}" && pwd -P)
[[ -f ${tree}/BUILD.gn ]] ||
    die "${tree} does not look like a Chromium/Lumen checkout (no BUILD.gn)"

command -v python3 >/dev/null 2>&1 || die "python3 is required"
command -v git >/dev/null 2>&1 || die "git is required"

for tool in repair-pruned-gn.py mirror_warm.py; do
    [[ -r ${script_dir}/${tool} ]] || die "missing ${script_dir}/${tool}"
done

# The mirror the GN repair aligns upstream lines against: Chromium's tree,
# never the tree being repaired.
mirror_has_ref() {
    [[ -d $1 ]] && git -C "$1" rev-parse --git-dir >/dev/null 2>&1 &&
        git -C "$1" cat-file -e "$2^{commit}" >/dev/null 2>&1
}

# A blobless, checkout-less clone: a repair only ever needs file contents, read
# by path at one revision through `ls-tree`, `cat-file` and `git show`, so the
# clone carries the pinned tree's entries and no file content at all. The
# pinned revision is fetched into it afterwards.
fetch_default_mirror() {
    local dir=$1 want=$2
    if [[ -e ${dir} && ! -d ${dir} ]]; then
        printf 'repair-tree: %s is not a directory\n' "${dir}" >&2
        return 1
    fi
    if [[ ! -d ${dir} ]]; then
        printf '==> repair-tree: fetching the chromium mirror into %s\n' "${dir}"
        git clone --filter=blob:none --no-checkout --depth 1 --quiet \
            "${chromium_remote}" "${dir}" || return 1
    fi
    if ! git -C "${dir}" rev-parse --git-dir >/dev/null 2>&1; then
        printf 'repair-tree: %s is not a git checkout\n' "${dir}" >&2
        return 1
    fi
    if git -C "${dir}" cat-file -e "${want}^{commit}" >/dev/null 2>&1; then
        return 0
    fi
    printf '==> repair-tree: fetching %s into the chromium mirror\n' "${want}"
    git -C "${dir}" fetch --depth 1 --quiet origin "${want}" || return 1
    git -C "${dir}" cat-file -e "${want}^{commit}" >/dev/null 2>&1
}

ref_given=${ref:+1}
if [[ -z ${chromium} ]]; then
    chromium=${default_mirror}
    if [[ -z ${ref} ]]; then
        pin_file=${repo_root}/pins/chromium.sha
        [[ -r ${pin_file} ]] ||
            die "no ${pin_file} to take the chromium mirror's revision from"
        ref=$(tr -d '[:space:]' <"${pin_file}")
        [[ ${ref} =~ ^[0-9a-f]{40}$ ]] ||
            die "${pin_file} does not name one revision"
    fi
    if mirror_has_ref "${chromium}" "${ref}"; then
        printf '==> repair-tree: chromium mirror %s at %s\n' \
            "${chromium}" "${ref}"
    elif (( report_only )); then
        # --report-only writes nothing, and a mirror is hundreds of megabytes.
        printf 'repair-tree: WARNING: %s does not carry %s yet, and report only does not fetch it\n' \
            "${chromium}" "${ref}" >&2
        chromium=
        ref=
    elif fetch_default_mirror "${chromium}" "${ref}"; then
        printf '==> repair-tree: chromium mirror %s at %s\n' \
            "${chromium}" "${ref}"
    elif [[ -n ${ref_given} ]]; then
        die "${ref} could not be fetched into ${chromium} (see above)"
    else
        printf 'repair-tree: WARNING: no chromium mirror at %s from %s; the repair aligns nothing upstream and reports what it cannot\n' \
            "${chromium}" "${chromium_remote}" >&2
        chromium=
        ref=
    fi
fi

if [[ -n ${mirror_given} && -n ${chromium} && -z ${ref} ]]; then
    die "--chromium needs --ref (the revision the mirror carries)"
fi
if [[ -n ${chromium} ]]; then
    [[ -d ${chromium} ]] || die "no chromium mirror at ${chromium}"
    git -C "${chromium}" rev-parse --git-dir >/dev/null 2>&1 ||
        die "${chromium} is not a git checkout"
fi

# ---------------------------------------------------------------------------
# Stage runner: run it, record it, keep going, and decide at the end.
# ---------------------------------------------------------------------------

declare -a summary=()
fatal_failed=0
work_found=0

stage() {
    local name=$1 severity=$2
    shift 2
    printf '==> repair-tree: %s\n' "${name}"
    local rc=0
    "$@" || rc=$?
    if (( rc == 0 )); then
        summary+=("$(printf '    %-28s ok' "${name}")")
        return 0
    fi
    work_found=1
    if (( report_only )); then
        summary+=("$(printf '    %-28s needs repair (exit %d)' "${name}" "${rc}")")
        return 0
    fi
    summary+=("$(printf '    %-28s could not finish (exit %d)' "${name}" "${rc}")")
    if [[ ${severity} == fatal ]]; then
        fatal_failed=1
        printf 'error: repair-tree: %s could not finish (exit %d)\n' \
            "${name}" "${rc}" >&2
    fi
}

skip() {
    printf '==> repair-tree: %s: skipped (%s)\n' "$1" "$2"
    summary+=("$(printf '    %-28s skipped (%s)' "$1" "$2")")
}

declare -a gn_tree_args=(--lumen "${tree}")
if [[ -n ${chromium} ]]; then
    gn_tree_args+=(--chromium "${chromium}" --ref "${ref}")
fi
if [[ -n ${jobs} ]]; then
    gn_tree_args+=(--jobs "${jobs}")
fi
if [[ -n ${discovery_procs} ]]; then
    gn_tree_args+=(--discovery-procs "${discovery_procs}")
fi
declare -a gn_mode_args=(--apply)
if (( report_only )); then
    gn_mode_args=(--check)
fi

# ---------------------------------------------------------------------------
# The GN files: stripped values, rust crate lists, deleted imports.
# ---------------------------------------------------------------------------
stage gn fatal \
    python3 "${script_dir}/repair-pruned-gn.py" \
    "${gn_tree_args[@]}" "${gn_mode_args[@]}"

if (( report_only )); then
    # verify-imports has no read-only mode: it writes the file gn loads.
    skip gn-imports "report only (it writes)"
elif [[ -n ${chromium} ]]; then
    stage gn-imports fatal \
        python3 "${script_dir}/repair-pruned-gn.py" \
        --lumen "${tree}" --chromium "${chromium}" --ref "${ref}" \
        --verify-imports
else
    skip gn-imports "no chromium mirror"
fi

# ---------------------------------------------------------------------------
# Report.
# ---------------------------------------------------------------------------
printf '==> repair-tree: summary\n'
printf '%s\n' "${summary[@]}"

if (( report_only )); then
    if (( work_found )); then
        printf '==> repair-tree: the tree needs repair; rerun without --report-only\n'
        exit 1
    fi
    printf '==> repair-tree: nothing to repair\n'
    exit 0
fi

if (( fatal_failed )); then
    printf '==> repair-tree: the tree still needs attention (see the failed stages above)\n' >&2
    exit 1
fi
printf '==> repair-tree: tree repaired\n'

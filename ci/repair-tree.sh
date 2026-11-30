#!/usr/bin/env bash
# Repair, in every directory, the damage the Lumen source import left.
#
# The import did not fail one way:
#
#   * it deleted whole lines, so files that survived lost the `#include` lines
#     that made them self-contained (abseil, protobuf, base/, build/,
#     partition_alloc, zlib), and it deleted whole files those lines name
#     (mojo's handle_signal_tracker.h);
#   * it emptied or deleted files the build needs whole, so a vendored subtree
#     stopped defining what it declares (third_party/abseil-cpp);
#   * it truncated or emptied tracked files in the tree's own checkouts and in
#     every DEPS dependency checkout nested inside it;
#   * it stripped value lines out of GN files and emptied or short-listed the
#     `sources`/`inputs` lists gnrt generates, which only rustc discovers,
#     thousands of targets later;
#   * it deleted `import()` targets, which only gn discovers.
#
# Each of those has a tool beside this one -- restore-truncated-sources.py,
# restore-imported-includes.py and repair-pruned-gn.py -- and each was written
# after the build stopped on that class. They are never useful alone: fixing
# the directory in the last report leaves the next one waiting, and they undo
# each other in the wrong order, because the source check restores a file from
# HEAD and would throw away includes repaired before it. This script is the
# one entry point. It walks the tree, every directory and every nested
# checkout, and runs the repairs in the one order that survives the next
# stage:
#
#   1. the vendored subtrees the build needs whole, restored from HEAD
#   2. the tree-wide source check, which restores tracked files from HEAD
#   3. the include lines the import took: from the manifests beside
#      restore-imported-includes.py, and with a mirror from every file in the
#      tree, so a directory nobody has written a manifest for is repaired in
#      the same run, then the headers those includes name that the tree no
#      longer holds, restored from the same mirror
#   4. the GN files: stripped values, emptied and short rust crate lists, and
#      the import() targets the pruner deleted
#   5. optionally, gn gen convergence with --gn, which needs a configured
#      build and is the last word because real gn is the referee
#
# A class found in one directory is repaired in every directory in the same
# run. That is the point of the script: the import did not damage one file,
# and every failure it leaves behind costs another full build to find.
#
# A repair that needs the mirror cannot be repeated without it: the GN aligner
# and the include sweep read upstream content. The source check leaves GN files
# alone when there is no mirror, because restoring one from HEAD would replace
# a repair that can only be repeated from upstream with the import's own copy.
# So the pass has one by default: Chromium's own tree at pins/chromium.sha,
# fetched blobless into chromium-mirror/ at this repository's root the way the
# CI jobs do, and never the checkout being repaired -- restoring a file from
# the tree it sits in would put the import's own copy back. A mirror that
# cannot be fetched is a warning, and the stages that read it stay skipped,
# which is what a build without network had before. The header a quoted include
# names is the exception: a mirror that is not there is not a mirror that lacks
# it, so missing-includes/ beside this script holds the pinned copies and that
# stage runs with or without a mirror. Skipping it is what let a build compile
# for hours after the include it restored came back without the header it
# names, and stop at the first translation unit that reached the connector.
#
# Stages the package build has always only warned about (the source check and
# the vendored subtrees) stay warnings: the tree can still build around a file
# nothing here can restore, and stopping would turn a warning into a failure
# at the first hollow header. The include and GN repairs are fatal, because a
# file that looks intact and is not fails hours into ninja nowhere near the
# cause. --strict makes every stage fatal, and --report-only writes nothing.
#
# Usage: see --help. The package build and the warm-checkout wrappers call
# this rather than the individual tools, so a class repaired here is repaired
# on every path into the build.
set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(cd -- "${script_dir}/.." && pwd -P)

tree=
patches=${repo_root}/patches
no_patches=0
chromium=${KIBAOS_CHROMIUM_MIRROR:-}
mirror_given=${chromium:+1}
ref=${KIBAOS_CHROMIUM_REF:-}
default_mirror=${KIBAOS_CHROMIUM_MIRROR_DIR:-${repo_root}/chromium-mirror}
chromium_remote=${KIBAOS_CHROMIUM_REMOTE:-https://github.com/chromium/chromium.git}
report_only=0
strict=0
gn=
out_dir=out/Ash
jobs=
discovery_procs=
no_restore_dirs=0
restore_dirs_given=0
declare -a restore_dirs=()
declare -a manifests=()

usage() {
    cat <<'EOF'
usage: ci/repair-tree.sh --tree DIR [options]

Repair, in place and in every directory, the damage the Lumen source import
left in a synced and patched tree: truncated or emptied files, dropped include
lines, GN files the pruner stripped, emptied or short rust crate lists, and
import() targets that were deleted.

  --tree DIR          the synced, patched source root (required)
  --patches DIR       the patch series (default: <this repo>/patches)
  --no-patches        the tree carries no series, so every modification is
                      damage
  --chromium DIR      chromium mirror checkout, for the repairs that need
                      upstream content (default: chromium-mirror/ at this
                      repository's root, fetched at the pin when it is not
                      there yet)
  --ref REF           the revision the mirror carries (default: the one
                      pins/chromium.sha names)
  --restore-dir PATH  a subtree the build needs whole, restored from HEAD
                      (repeatable; default: third_party/abseil-cpp unless
                      KIBAOS_RESTORE_ABSEIL=0)
  --no-restore-dirs   restore no subtree whole
  --manifest FILE     an include manifest (repeatable; default: every
                      *-includes.json beside restore-imported-includes.py)
  --gn PATH           also converge gn gen with this gn binary; needs
                      --chromium and --ref
  --out-dir DIR       build directory for --gn (default: out/Ash)
  --jobs N            files read at once by every stage that reads them, and
                      repair threads for the GN stage; discovery walks the
                      tree on a thread of its own while N workers repair what
                      it finds (default: each tool's own, from the machine's
                      processor count)
  --discovery-procs N processes that classify files for the GN stage;
                      parsing holds the GIL, so processes are what overlap it
                      (default: the tool's, up to 4; 1 stays in one process)
  --report-only       name what would be repaired and write nothing
  --strict            a stage that cannot finish fails the run; without it the
                      source check and the whole-subtree restores warn
  -h, --help          this text

KIBAOS_CHROMIUM_MIRROR and KIBAOS_CHROMIUM_REF are read as --chromium and
--ref, so the package build passes its pair through unchanged;
KIBAOS_CHROMIUM_MIRROR_DIR names where the default mirror is fetched and
KIBAOS_CHROMIUM_REMOTE the Chromium repository it comes from; and
KIBAOS_RESTORE_ABSEIL=0 keeps the abseil subtree as it is.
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
        --patches)
            [[ $# -ge 2 && -n $2 ]] || die "--patches needs a directory"
            patches=$2
            shift 2
            ;;
        --no-patches)
            no_patches=1
            shift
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
        --restore-dir)
            [[ $# -ge 2 && -n $2 ]] || die "--restore-dir needs a path"
            restore_dirs+=("$2")
            restore_dirs_given=1
            shift 2
            ;;
        --no-restore-dirs)
            no_restore_dirs=1
            shift
            ;;
        --manifest)
            [[ $# -ge 2 && -n $2 ]] || die "--manifest needs a file"
            manifests+=("$2")
            shift 2
            ;;
        --gn)
            [[ $# -ge 2 && -n $2 ]] || die "--gn needs a path"
            gn=$2
            shift 2
            ;;
        --out-dir)
            [[ $# -ge 2 && -n $2 ]] || die "--out-dir needs a directory"
            out_dir=$2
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
            strict=1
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

for tool in restore-truncated-sources.py restore-imported-includes.py \
        restore-missing-includes.py repair-pruned-gn.py mirror_warm.py; do
    [[ -r ${script_dir}/${tool} ]] || die "missing ${script_dir}/${tool}"
done

if [[ ${no_patches} -eq 0 ]]; then
    [[ -d ${patches} ]] || die "no patch series at ${patches} (see --patches)"
    [[ -r ${patches}/SERIES ]] ||
        die "${patches} has no SERIES; pass --no-patches for a tree without one"
fi

# The mirror the include sweep and the GN aligner read upstream content from.
# Without one they stay skipped, and the GN files only upstream can restore
# stay broken until a build with one runs, so the pass takes the same checkout
# the CI jobs do: Chromium's tree, never the tree being repaired.
mirror_has_ref() {
    [[ -d $1 ]] && git -C "$1" rev-parse --git-dir >/dev/null 2>&1 &&
        git -C "$1" cat-file -e "$2^{commit}" >/dev/null 2>&1
}

# A blobless, checkout-less clone: a repair only ever needs file contents, read
# by path at one revision through `ls-tree`, `cat-file` and `git show`, so the
# clone carries the pinned tree's entries and no file content at all. Git
# fetches a file the first time a repair reads it, which keeps the download to
# the files the pass compares instead of a checkout of Chromium. The pinned
# revision is fetched into it afterwards.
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
        printf 'repair-tree: WARNING: no chromium mirror at %s from %s; the stages that read upstream content stay skipped\n' \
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

if [[ -n ${gn} ]]; then
    [[ -x ${gn} ]] || die "--gn is not executable: ${gn}"
    [[ -n ${chromium} ]] || die "--gn needs --chromium and --ref"
fi

# The default is the one subtree a build cannot survive damaged: every
# translation unit includes abseil, and a header that is gone or empty there
# fails as undefined ABSL_* macros far from the file that lost it.
if [[ ${restore_dirs_given} -eq 0 && ${no_restore_dirs} -eq 0 ]]; then
    if [[ ${KIBAOS_RESTORE_ABSEIL:-1} != 0 ]]; then
        restore_dirs=(third_party/abseil-cpp)
    fi
fi

# ---------------------------------------------------------------------------
# Stage runner: run it, record it, keep going, and decide at the end.
# ---------------------------------------------------------------------------

declare -a summary=()
fatal_failed=0
advisory_failed=0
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
    else
        advisory_failed=1
        printf 'repair-tree: WARNING: %s could not finish (exit %d); the build will fail on what it reported\n' \
            "${name}" "${rc}" >&2
    fi
}

skip() {
    printf '==> repair-tree: %s: skipped (%s)\n' "$1" "$2"
    summary+=("$(printf '    %-28s skipped (%s)' "$1" "$2")")
}

declare -a apply_args=()
if (( report_only == 0 )); then
    apply_args=(--apply)
fi

declare -a jobs_args=()
if [[ -n ${jobs} ]]; then
    jobs_args=(--jobs "${jobs}")
fi

declare -a series_args=()
if (( no_patches )); then
    series_args=(--no-patches)
else
    series_args=(--patches "${patches}")
fi

# ---------------------------------------------------------------------------
# 1. Subtrees the build needs whole.
# ---------------------------------------------------------------------------
for dir in "${restore_dirs[@]}"; do
    stage "restore-dir ${dir}" advisory \
        python3 "${script_dir}/restore-truncated-sources.py" \
        --tree "${tree}" "${series_args[@]}" --restore-dir "${dir}" \
        "${jobs_args[@]}" "${apply_args[@]}"
done

# ---------------------------------------------------------------------------
# 2. The tree-wide source check: every checkout, nested ones included.
# ---------------------------------------------------------------------------
declare -a skip_gn_args=()
if [[ -z ${chromium} ]]; then
    # Without a mirror the GN repair cannot be repeated: its aligner needs the
    # upstream content. Restoring a GN file from HEAD here would replace the
    # repair a mirror-backed run made with the import's own broken copy, so
    # without a mirror the check leaves GN files to the GN stage, which says
    # what it cannot align.
    skip_gn_args=(--skip-gn)
fi
stage source-check advisory \
    python3 "${script_dir}/restore-truncated-sources.py" \
    --tree "${tree}" "${series_args[@]}" --quiet-chrome "${skip_gn_args[@]}" \
    "${jobs_args[@]}" "${apply_args[@]}"

# ---------------------------------------------------------------------------
# 3. The include lines the import deleted.
# ---------------------------------------------------------------------------
declare -a manifest_args=()
for file in "${manifests[@]}"; do
    manifest_args+=(--manifest "${file}")
done
stage includes fatal \
    python3 "${script_dir}/restore-imported-includes.py" \
    --tree "${tree}" "${manifest_args[@]}" "${jobs_args[@]}" \
    "${apply_args[@]}"

if [[ -n ${chromium} ]]; then
    stage includes-sweep fatal \
        python3 "${script_dir}/restore-imported-includes.py" \
        --tree "${tree}" --sweep --chromium "${chromium}" --ref "${ref}" \
        "${jobs_args[@]}" "${apply_args[@]}"
else
    skip includes-sweep "no chromium mirror"
fi

# A restored include can name a header the tree does not hold at all: the
# import deleted the file, not only the line. Restore it after the include
# stages, so the include that names it is already back, from the mirror when
# there is one and from the pinned copies beside this script when there is not.
# The stage runs either way: a build with no network still reaches compilation,
# and a header nothing restored is a fatal finding here rather than a ninja
# failure thousands of targets later.
declare -a missing_args=(--tree "${tree}")
if [[ -n ${chromium} ]]; then
    missing_args+=(--chromium "${chromium}" --ref "${ref}")
fi
if (( report_only == 0 )); then
    missing_args+=(--apply)
fi
stage missing-includes fatal \
    python3 "${script_dir}/restore-missing-includes.py" "${missing_args[@]}"

# ---------------------------------------------------------------------------
# 4. The GN files: stripped values, rust crate lists, deleted imports.
# ---------------------------------------------------------------------------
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
# 5. What only real gn finds, when the caller has one configured.
# ---------------------------------------------------------------------------
if [[ -n ${gn} ]]; then
    if (( report_only )); then
        skip gn-converge "report only (it writes)"
    else
        stage gn-converge fatal \
            python3 "${script_dir}/converge-gn.py" \
            --lumen "${tree}" --gn "${gn}" --out-dir "${out_dir}" \
            --chromium "${chromium}" --ref "${ref}"
    fi
else
    skip gn-converge "no --gn"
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

if (( fatal_failed )) || { (( strict )) && (( advisory_failed )); }; then
    printf '==> repair-tree: the tree still needs attention (see the failed stages above)\n' >&2
    exit 1
fi
if (( advisory_failed )); then
    printf '==> repair-tree: repaired what it could; the warnings above are damage nothing here can restore\n'
    exit 0
fi
printf '==> repair-tree: tree repaired\n'

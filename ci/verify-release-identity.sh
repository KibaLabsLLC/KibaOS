#!/usr/bin/env bash
# One Lumen tree, one version, and a package that carries it.
#
# There used to be a second pin in this directory: pins/chromium.sha, a
# Chromium revision, with pins/chromium.version and pins/chromium.provenance
# beside it. Lumen is not a Chromium checkout any more: it deletes chrome/ and
# the rest of the browser tree, so a Chromium revision names a tree this build
# never fetches, and the two pins were free to drift while nothing compared
# them. They did: a 152 revision sat next to a 154 package and a third tree was
# actually built. The fork carries its own version now, so the version is read
# from the tree, the only pin is pins/lumen.sha, and nothing here asks for a
# Chromium revision.
#
# What is checked:
#
#   1. pins/lumen.sha is forty hex characters. It is the one file that decides
#      which tree a build compiles, and a build without it follows a branch,
#      which is the failure this check exists to stop. Absent or malformed is a
#      failure, never a skip.
#   2. chromiumos-ash's PKGBUILD declares a real dotted version, and the
#      generated .SRCINFO declares the same one. Both files are in this tree,
#      so this half always runs.
#   3. When a tree is given, it has to prove the pin and the version:
#        - it is a git checkout,
#        - its HEAD is pins/lumen.sha,
#        - it carries VERSION or chrome/VERSION, and it is a real version.
#      A tree named with --tree must be there: a named tree that is absent is a
#      failure. A tree that is only implied by the environment and is not there
#      yet is the state before the bootstrap, and that is skipped by name.
#
#      chrome/VERSION is what the series adds (patches/0170) and what the built
#      binary and the package carry; the root VERSION is the version the fork's
#      upstream history is at. When both exist and differ the package is
#      versioned by chrome/VERSION and the difference is printed as a note,
#      because a tree ahead of its pin is what a pin bump is for.
#   4. When the tree carries a version, no document in this repository may
#      name a different one: a version in prose is a claim somebody believes.
#
# The patch series is not verified here. ci/verify-patch-series.sh is that
# check, it reads patches/STATUS to tell a patch that is already carried or
# obsolete from one that has quietly stopped applying, and it is run against the
# bootstrapped tree by ci/bootstrap-chromium-src.sh --verify-series.
set -Eeuo pipefail

# Overridable so the gate can be pointed at a fixture tree. A gate nobody can
# aim at a broken repository is a gate nobody has watched fail.
ROOT=${KIBAOS_IDENTITY_ROOT:-$(cd -- "$(dirname -- "$0")/.." && pwd -P)}
FAILURES=0
TREE=""
TREE_EXPLICIT=0

usage() {
  cat <<'EOF'
Usage: ci/verify-release-identity.sh [options]

Checks that pins/lumen.sha, the version the tree carries and the package
version all describe the same build. Exits 0 when they agree, 1 when they do
not, 2 on a usage error.

Options:
  --tree PATH     Tree to check. Default: $KIBAOS_LUMEN_TREE, else
                  $KIBAOS_CHROMIUM_SRC, else $KIBAOS_BOOTSTRAP_TARGET/src,
                  else no tree, and the tree checks are skipped by name.
                  A tree given here has to exist.
  -h, --help      Show this help.

Environment:
  KIBAOS_IDENTITY_ROOT=/path/to/tree   (a fixture tree for the gate's own test)
  KIBAOS_LUMEN_TREE=/path/to/src
  KIBAOS_CHROMIUM_SRC=/path/to/src     (the name this script used before the
                                        tree it is given became a Lumen one)
  KIBAOS_BOOTSTRAP_TARGET=/path/to/bootstrap
EOF
}

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --tree)
      if [[ "$#" -lt 2 || -z "${2:-}" ]]; then
        echo "--tree needs a path" >&2
        exit 2
      fi
      TREE="$2"
      TREE_EXPLICIT=1
      shift 2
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

if [[ -z ${TREE} ]]; then
  if [[ -n ${KIBAOS_LUMEN_TREE:-} ]]; then
    TREE=${KIBAOS_LUMEN_TREE}
  elif [[ -n ${KIBAOS_CHROMIUM_SRC:-} ]]; then
    TREE=${KIBAOS_CHROMIUM_SRC}
  elif [[ -n ${KIBAOS_BOOTSTRAP_TARGET:-} ]]; then
    TREE=${KIBAOS_BOOTSTRAP_TARGET}/src
  fi
fi

fail() {
  printf 'release identity: %s\n' "$1" >&2
  FAILURES=$((FAILURES + 1))
}

note() {
  printf 'release identity: note: %s\n' "$1" >&2
}

read_pin() {
  local file="${ROOT}/pins/$1"
  [[ -r ${file} ]] || { fail "pins/$1 is missing"; return 1; }
  tr -d '[:space:]' < "${file}"
}

# The dotted version a VERSION file carries, or nothing.
read_version_file() {
  local file=$1
  [[ -r ${file} ]] || return 1
  local version
  version=$(awk -F= '/^MAJOR/{a=$2} /^MINOR/{b=$2} /^BUILD/{c=$2} /^PATCH/{d=$2}
           END{printf "%s.%s.%s.%s", a, b, c, d}' "${file}")
  [[ ${version} =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  printf '%s\n' "${version}"
}

# A package version, or nothing.
read_pkgver() {
  local file=$1 key=$2 value
  [[ -r ${file} ]] || return 1
  value=$(sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*\(.*\)$/\1/p" \
    "${file}" | head -1)
  [[ ${value} =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  printf '%s\n' "${value}"
}

# --- the Lumen pin ---------------------------------------------------------

lumen_revision=$(read_pin lumen.sha || true)
if [[ -n ${lumen_revision} && ! ${lumen_revision} =~ ^[0-9a-f]{40}$ ]]; then
  fail "pins/lumen.sha is not a 40 character git revision: '${lumen_revision}'"
fi

# --- the package -----------------------------------------------------------

pkgbuild="${ROOT}/chromiumos-ash/PKGBUILD"
if [[ ! -r ${pkgbuild} ]]; then
  fail "chromiumos-ash/PKGBUILD is missing"
  pkgver=""
else
  pkgver=$(read_pkgver "${pkgbuild}" pkgver || true)
  if [[ -z ${pkgver} ]]; then
    fail "chromiumos-ash/PKGBUILD declares no dotted version in pkgver"
  fi
fi

srcinfo="${ROOT}/chromiumos-ash/.SRCINFO"
if [[ ! -r ${srcinfo} ]]; then
  fail "chromiumos-ash/.SRCINFO is missing"
else
  srcver=$(read_pkgver "${srcinfo}" pkgver || true)
  if [[ -z ${srcver} ]]; then
    fail "chromiumos-ash/.SRCINFO declares no dotted version in pkgver"
  elif [[ -n ${pkgver} && ${srcver} != "${pkgver}" ]]; then
    fail "chromiumos-ash/.SRCINFO declares pkgver = ${srcver}, PKGBUILD declares ${pkgver}"
  fi
fi

# --- the tree, when there is one -------------------------------------------

tree_summary="skipped, no tree was given (--tree, KIBAOS_LUMEN_TREE, or KIBAOS_BOOTSTRAP_TARGET/src)"
tree_version=""

if [[ -n ${TREE} && ! -d ${TREE} ]]; then
  if (( TREE_EXPLICIT )); then
    fail "${TREE} was given with --tree, but it is not there"
  fi
  tree_summary="skipped, ${TREE} does not exist yet"
elif [[ -n ${TREE} ]]; then
  if ! git -C "${TREE}" rev-parse --git-dir >/dev/null 2>&1; then
    fail "${TREE} was given as the tree, but it is not a git checkout"
    tree_summary="skipped, ${TREE} is not a git checkout"
  else
    tree_head=$(git -C "${TREE}" rev-parse HEAD 2>/dev/null || true)
    tree_parts=("Lumen checkout at ${tree_head:0:12}")
    if [[ ${tree_head} != "${lumen_revision}" ]]; then
      fail "the Lumen checkout is at ${tree_head:0:12}, pins/lumen.sha says ${lumen_revision:0:12}"
    fi

    chrome_version=$(read_version_file "${TREE}/chrome/VERSION" || true)
    root_version=$(read_version_file "${TREE}/VERSION" || true)
    tree_version=${chrome_version:-${root_version}}

    if [[ -z ${tree_version} ]]; then
      fail "${TREE} carries neither a usable VERSION nor a usable chrome/VERSION"
      tree_summary="$(printf '%s; ' "${tree_parts[@]}")no version file"
    else
      tree_parts+=("version ${tree_version}")
      if [[ -n ${chrome_version} && -n ${root_version} && ${chrome_version} != "${root_version}" ]]; then
        note "the tree's VERSION is ${root_version} and its chrome/VERSION is ${chrome_version}; the series writes chrome/VERSION, so that is the version the binary and the package carry"
      fi
      if [[ -z ${chrome_version} ]]; then
        note "the tree has no chrome/VERSION (patches/0170 adds it), so its VERSION ${root_version} is what was checked"
      fi
      if [[ -n ${pkgver} && ${tree_version} != "${pkgver}" ]]; then
        fail "the tree carries version ${tree_version}, PKGBUILD declares ${pkgver}"
      fi
    fi

    tree_summary=$(printf '%s; ' "${tree_parts[@]}")
    tree_summary=${tree_summary%; }
  fi
fi

# --- nothing else in the tree names a different version ---------------------
#
# Only possible once the tree has said which version this is. Without one there
# is nothing to compare a document against, and the skip is named rather than
# read as a pass.

if [[ -n ${tree_version} ]]; then
  stray=$(
    grep -rIn --exclude-dir=.git --exclude-dir=patches \
      --include='*.md' -oE '\b1[0-9]{2}\.0\.[0-9]{4}\.[0-9]+\b' "${ROOT}" 2>/dev/null \
      | grep -v ":${tree_version}\$" || true
  )
  if [[ -n ${stray} ]]; then
    while IFS= read -r line; do
      fail "a document names a version the tree does not carry: ${line#"${ROOT}/"}"
    done <<< "${stray}"
  fi
else
  note "no tree version is known, so no document could be checked against one"
fi

if (( FAILURES > 0 )); then
  printf 'release identity: %d disagreement(s); the artifact is not traceable to a source\n' \
    "${FAILURES}" >&2
  exit 1
fi

printf 'release identity: PASS (version %s; Lumen %s; tree: %s)\n' \
  "${tree_version:-unknown}" "${lumen_revision:0:12}" "${tree_summary}"

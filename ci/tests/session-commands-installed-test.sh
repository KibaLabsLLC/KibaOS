#!/usr/bin/env bash
# Every command a sign in runs has to be a path some package installs.
#
# On 11 Dec 2026 a session script was changed to `exec /usr/bin/chrome`, a path
# no package in this tree installs: chromiumos-ash ships its binary at
# /usr/lib/chromiumos-ash/chrome, and the command that assembles the flags for
# it is /usr/bin/chromiumos-ash. The sign in then starts nothing, exits at
# once, and greetd shows the login screen again, which cannot be told apart
# from a refused password. That is exactly the shape of the empty package: a
# path that reads right and is never installed, with nothing anywhere saying
# so.
#
# So this reads the session entries, the greetd configurations, and the scripts
# they reach, and refuses a path that no package in this tree installs. A
# binary from an Arch package is named one at a time below, because a list that
# can be extended without an argument is a list that grows to hide the next
# one.
set -u

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
cd "$ROOT" || exit 1

fail() {
  printf 'session commands installed test: %s\n' "$*" >&2
  exit 1
}

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
installed="${work}/installed"

# Everything some recipe installs, from the install lines themselves. A path
# built from a shell variable (`${rel}`, `${module}`) is a family rather than a
# file, and is not a path anything can exec.
{
  grep -oh '\${pkgdir}/[^"[:space:]]*' */PKGBUILD 2>/dev/null
  grep -oh '\$pkgdir/[^"[:space:]]*' */PKGBUILD 2>/dev/null
} | sed -e 's|^${pkgdir}||' -e 's|^\$pkgdir||' |
  grep -E '^/usr/' | grep -v '\$' | sort -u >"${installed}"

# The providers that are not in this tree. One per line, with what provides
# it, because the argument about adding one is the point of the list.
EXTERNAL=(
  '/usr/bin/tuigreet'        # greetd-tuigreet, the text greeter
  '/usr/bin/weston'          # weston, the compositor both sessions draw on
  '/usr/bin/bash'            # bash
  '/usr/bin/sh'              # bash
  '/usr/bin/dbus-run-session' # dbus
  '/usr/bin/Xwayland'        # xorg-xwayland, the X11 bridge
  '/usr/bin/logger'          # util-linux
)

is_installed() {
  local path="$1" name
  # chromiumos-ash copies the runtime dependency tree of the browser into
  # /usr/lib/chromiumos-ash, and its fallback list names ./chrome itself.
  case ${path} in
    /usr/lib/chromiumos-ash/?*) return 0 ;;
  esac
  grep -Fxq -- "${path}" "${installed}" && return 0
  for name in "${EXTERNAL[@]}"; do
    [ "${path}" = "${name}" ] && return 0
  done
  return 1
}

check_path() {  # path, what names it
  local path="$1" where="$2"
  is_installed "${path}" && return 0
  fail "${where} runs ${path}, and no package in this tree installs it, so \
that sign in starts nothing and the login screen comes back"
}

# The script behind an installed path. The same basename, with or without the
# .sh the recipe renames, in any directory of the tree.
sources_for() {
  local base="${1##*/}" candidate
  for candidate in */"${base}" */"${base}.sh" */*/"${base}" */*/"${base}.sh"; do
    [ -f "${candidate}" ] || continue
    printf '%s\n' "${candidate}"
  done
}

# Follow what a command execs, so a session entry that starts a script which
# starts something missing is not a pass. Three deep and no further: this is a
# chain of wrappers, not a call graph.
follow() {  # path, depth, what named it, visited
  local path="$1" depth="$2" where="$3" visited="${4:- }"
  local base="${path##*/}" source target
  case ${visited} in *" ${path} "*) return 0 ;; esac
  visited+="${path} "
  while IFS= read -r source; do
    [ -n "${source}" ] || continue
    # The exec targets with a path written out. An exec of a variable is the
    # launcher's own, and its default is named in the file above it.
    while IFS= read -r target; do
      [ -n "${target}" ] || continue
      check_path "${target}" "${source} (reached from ${where})"
      (( depth < 3 )) && follow "${target}" "$((depth + 1))" "${where}" \
        "${visited}"
    done < <(grep -ohE "exec[[:space:]]+/[^\"'[:space:]]+" "${source}" 2>/dev/null |
             sed -E 's|^exec[[:space:]]+||' | sort -u)
  done < <(sources_for "${base}")
}

# The command inside a command line, and every path it needs.
#
# Not every absolute path on the line is a command: tuigreet's --sessions names
# a directory, and a rule that checked it would fail on a machine that works.
# These are the positions that run something: the first word, and the value of
# --cmd or --session-wrapper, which are the two other commands on one line.
check_command_line() {  # command line, what names it
  local line="$1" where="$2" expect=1 token
  # The quotes around a quoted value are not part of the path, and a path with
  # one on the end is a path that exists nowhere.
  line=${line//\"/}
  line=${line//\'/}
  for token in ${line}; do
    if (( expect )); then
      case ${token} in
        /*) check_path "${token}" "${where}"
            follow "${token}" 1 "${where}" ;;
      esac
      expect=0
      continue
    fi
    case ${token} in
      --cmd|--session-wrapper) expect=1 ;;
      --cmd=*|--session-wrapper=*)
        check_path "${token#*=}" "${where}"
        follow "${token#*=}" 1 "${where}" ;;
    esac
  done
}

# --- the session entries ---------------------------------------------------
#
# Every desktop file a recipe installs, because a session entry and an
# application entry are both an Exec that has to exist.
found=0
for desktop in */*.desktop */*/*.desktop; do
  [ -f "${desktop}" ] || continue
  base="${desktop##*/}"
  grep -Fq -- "${base}" */PKGBUILD 2>/dev/null || continue
  line=$(grep -m1 '^Exec=' "${desktop}" 2>/dev/null | cut -d= -f2-)
  [ -n "${line}" ] || continue
  found=$((found + 1))
  check_command_line "${line}" "${desktop}"
done
(( found > 0 )) || fail 'no packaged desktop entry was found to check, so this
test would pass on nothing'

# --- the greetd configurations --------------------------------------------
#
# The command each one starts, and every path inside it, because tuigreet's
# --session-wrapper and --cmd are two commands on one line.
configs=0
for config in kibaos-login/kibaos.toml kibaos-greeter/kibaos.toml.example; do
  [ -r "${config}" ] || continue
  configs=$((configs + 1))
  line=$(grep -m1 '^command[[:space:]]*=' "${config}" | cut -d= -f2-)
  check_command_line "${line}" "${config}"
done
(( configs > 0 )) || fail 'no greetd configuration was found to check'

# And the one build-kibaos.sh writes into the live image, which is the config
# an installation is made from. Read from between the markers of the script
# that writes it, so the literal in the heredoc is what is checked.
if [ -r build-kibaos.sh ]; then
  awk "/<<'GREETDCFGSCRIPT'/{inside=1; next} /^GREETDCFGSCRIPT\$/{inside=0}
       inside && /command/ {print}" build-kibaos.sh >"${work}/greetd-config"
  if [ -s "${work}/greetd-config" ]; then
    while IFS= read -r line; do
      check_command_line "${line#*command}" 'build-kibaos.sh (the live image config)'
    done <"${work}/greetd-config"
  fi
fi

printf '%s\n' \
  "session commands installed test: PASS (${found} packaged desktop entries and" \
  "${configs} greetd configurations, and every command they reach is installed)"

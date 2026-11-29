#!/usr/bin/env bash
# Verify that GCS dependencies are installed the way the build needs them.
#
# Chromium's DEPS delivers third_party/node/node_modules as a GCS tarball with
# an explicit output_file name. The resolver must extract that archive into the
# destination directory, not leave the tarball sitting next to the expected
# contents. It also delivers buildtools/linux64-format as a single unarchived
# object (clang-format), which has to end up executable -- a file written from
# the download's tempfile keeps its 0600 and the build fails on `Failed to
# spawn clang-format ... Permission denied` -- and a tree synced before that
# fix must have the bit repaired in place instead of being downloaded again.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RESOLVER="${SCRIPT_DIR}/resolve-deps.py"

fail() {
  echo "resolve-deps gcs test: $1" >&2
  exit 1
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/kibaos-resolver-gcs-test.XXXXXX")"
trap 'rm -rf "${tmp}"' EXIT

root="${tmp}/root"
mkdir -p "${root}/src"

# Stand up a tiny HTTP server that serves the tarball from a bucket path.
port_file="${tmp}/port"
python3 - "${tmp}" "${port_file}" <<'PY' &
import http.server
import os
import sys
import tarfile
import io

root = sys.argv[1]
port_file = sys.argv[2]
bucket_dir = os.path.join(root, "chromium-nodejs")
os.makedirs(bucket_dir, exist_ok=True)
archive = os.path.join(bucket_dir, "node_modules.tar.gz")
with tarfile.open(archive, "w:gz") as tar:
    content = b"// test protobuf create.js\n"
    info = tarfile.TarInfo(name="@bufbuild/protobuf/dist/cjs/create.js")
    info.size = len(content)
    tar.addfile(info, fileobj=io.BytesIO(content))

# The unarchived object: a stand-in for the clang-format binary DEPS pins.
bucket_dir = os.path.join(root, "chromium-clang-format")
os.makedirs(bucket_dir, exist_ok=True)
with open(os.path.join(bucket_dir, "f5485c39451137ee943021a0fb63738b306c5026"),
          "wb") as f:
    f.write(b"#!/bin/sh\nexit 0\n")

class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=root, **kwargs)
    def log_message(self, format, *args):
        pass

server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
PY
server_pid=$!
trap 'kill "${server_pid}" 2>/dev/null || true; rm -rf "${tmp}"' EXIT

# Wait for the server to write its port.
for _ in $(seq 1 50); do
  [[ -f "${port_file}" ]] && break
  sleep 0.1
done
[[ -f "${port_file}" ]] || fail "GCS mock server did not start"
port="$(cat "${port_file}")"

# Compute the tarball's sha256 and size.
archive="${tmp}/chromium-nodejs/node_modules.tar.gz"
size="$(stat -c %s "${archive}" 2>/dev/null || stat -f %z "${archive}")"
sha256="$(sha256sum "${archive}" | cut -d' ' -f1)"

# The unarchived object's, too.
format_object="${tmp}/chromium-clang-format/f5485c39451137ee943021a0fb63738b306c5026"
format_size="$(stat -c %s "${format_object}" 2>/dev/null || stat -f %z "${format_object}")"
format_sha256="$(sha256sum "${format_object}" | cut -d' ' -f1)"

cat > "${root}/src/DEPS" <<EOF
vars = {}
deps = {
  'src/third_party/node/node_modules': {
    'bucket': 'chromium-nodejs',
    'dep_type': 'gcs',
    'objects': [
      {
        'object_name': 'node_modules.tar.gz',
        'output_file': 'node_modules.tar.gz',
        'sha256sum': '${sha256}',
        'size_bytes': ${size},
      },
    ],
  },
  'src/buildtools/linux64-format': {
    'bucket': 'chromium-clang-format',
    'dep_type': 'gcs',
    'objects': [
      {
        'object_name': 'f5485c39451137ee943021a0fb63738b306c5026',
        'output_file': 'clang-format',
        'sha256sum': '${format_sha256}',
        'size_bytes': ${format_size},
      },
    ],
  },
}
EOF

# Point the resolver at the mock server.
KIBAOS_GCS_BASE="http://127.0.0.1:${port}" \
  python3 "${RESOLVER}" --root "${root}" --jobs 1 --skip-hooks \
  > "${tmp}/resolver.log"

extracted="${root}/src/third_party/node/node_modules/@bufbuild/protobuf/dist/cjs/create.js"
[[ -f "${extracted}" ]] || fail "tarball was not extracted; missing ${extracted}"

archive_leftover="${root}/src/third_party/node/node_modules/node_modules.tar.gz"
[[ ! -f "${archive_leftover}" ]] || fail "tarball archive was left behind after extraction"

# The unarchived object is a tool, and a tool that cannot be spawned is not
# installed.
clang_format="${root}/src/buildtools/linux64-format/clang-format"
[[ -x "${clang_format}" ]] ||
  fail "the unarchived GCS artifact was left without its executable bit"
cmp -s "${format_object}" "${clang_format}" ||
  fail "the unarchived GCS artifact's content changed"

# A tree synced before that fix is up to date, so it must be repaired in place
# and not downloaded again: the server is gone before the second run.
kill "${server_pid}" 2>/dev/null || true
wait "${server_pid}" 2>/dev/null || true
chmod 0600 "${clang_format}"
KIBAOS_GCS_BASE="http://127.0.0.1:${port}" \
  python3 "${RESOLVER}" --root "${root}" --jobs 1 --skip-hooks \
  > "${tmp}/resolver-again.log"
[[ -x "${clang_format}" ]] ||
  fail "an already-synced artifact's executable bit was not restored in place"
grep -q 'executable bit restored' "${tmp}/resolver-again.log" ||
  fail "the in-place repair was not reported"

echo "resolve-deps gcs test passed"

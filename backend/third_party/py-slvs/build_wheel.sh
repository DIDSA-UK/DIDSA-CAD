#!/usr/bin/env bash
# Builds the backend's py-slvs: py-slvs 1.0.6's PyPI sdist with this folder's patch, as a wheel versioned 1.0.6+didsa.2.
# Why, and what the patch changes: README.md next to this file.
#
# Usage: backend/third_party/py-slvs/build_wheel.sh PYTHON OUT_DIR
#   PYTHON   the interpreter the wheel is for (the backend environment's python, 3.11)
#   OUT_DIR  where the wheel is written; install it with:  PYTHON -m pip install --no-deps --force-reinstall OUT_DIR/py_slvs-*.whl
# Needs a C and a C++ compiler, `patch`, and HTTPS access to PyPI: the sdist (checked against its sha256 below) and the pinned build
# requirements (scikit-build, CMake, Ninja, SWIG: the patch pins them in the sdist's pyproject.toml) both come from there.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
python="${1:?usage: build_wheel.sh PYTHON OUT_DIR}"
out="${2:?usage: build_wheel.sh PYTHON OUT_DIR}"
sdist_url="https://files.pythonhosted.org/packages/source/p/py-slvs/py_slvs-1.0.6.tar.gz"
sdist_sha256="53a4ff697cb42530b5a6d2f9a0199c874cad48f98891103c5ce8b7d4da40ae72"

for tool in patch "${CC:-cc}" "${CXX:-c++}"; do
  command -v "$tool" >/dev/null || { echo "build_wheel.sh: '$tool' not found (needs a C and a C++ compiler, and patch)" >&2; exit 1; }
done

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$out"
out="$(cd "$out" && pwd)"

# Download, check and unpack with the target python (no curl/sha256sum needed; honours HTTPS_PROXY and SSL_CERT_FILE).
"$python" - "$sdist_url" "$sdist_sha256" "$work" <<'PY'
import hashlib, os, sys, tarfile, urllib.request
url, want, work = sys.argv[1:4]
data = urllib.request.urlopen(url, timeout=120).read()
got = hashlib.sha256(data).hexdigest()
if got != want:
    sys.exit(f"py-slvs sdist sha256 {got}, expected {want}")
path = f"{work}/py_slvs-1.0.6.tar.gz"
with open(path, "wb") as f:
    f.write(data)
with tarfile.open(path) as tar:
    if hasattr(tarfile, "data_filter"):
        tar.extractall(work, filter="data")
    else:  # Python before 3.11.4 has no extraction filters: refuse any member that would land outside `work`, or a link
        root = os.path.realpath(work)
        for member in tar.getmembers():
            target = os.path.realpath(os.path.join(work, member.name))
            if not (member.isfile() or member.isdir()) or os.path.commonpath([root, target]) != root:
                sys.exit(f"unexpected member in the py-slvs sdist: {member.name}")
        tar.extractall(work)
PY

cd "$work/py_slvs-1.0.6"
rm -rf _skbuild # the sdist ships its author's CMake build tree; never reuse it
patch -p1 --forward < "$here/py-slvs-1.0.6-didsa.patch"
"$python" -m pip wheel --no-deps -w "$out" .
ls "$out"/py_slvs-1.0.6+didsa.2-*.whl

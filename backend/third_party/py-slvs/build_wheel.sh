#!/usr/bin/env bash
# Builds the backend's py-slvs: py-slvs 1.0.6's PyPI sdist with this folder's patch, as a wheel versioned as the patch's setup.py says
# (1.0.6+didsa.N).
# Why, and what the patch changes: README.md next to this file.
#
# Usage: backend/third_party/py-slvs/build_wheel.sh PYTHON OUT_DIR
#   PYTHON   the interpreter the wheel is for (the backend environment's python, 3.11)
#   OUT_DIR  where the wheel is written; install it with:  PYTHON -m pip install --no-deps --force-reinstall OUT_DIR/py_slvs-*.whl
# Needs a C and a C++ compiler, `patch` (and `patchelf` with conda-forge's compilers: the RPATH step below), and HTTPS access to PyPI:
# the sdist (checked against its sha256 below) and the pinned build requirements (scikit-build, CMake, Ninja, SWIG: the patch pins them in
# the sdist's pyproject.toml) both come from there.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
python="${1:?usage: build_wheel.sh PYTHON OUT_DIR}"
out="${2:?usage: build_wheel.sh PYTHON OUT_DIR}"
sdist_url="https://files.pythonhosted.org/packages/source/p/py-slvs/py_slvs-1.0.6.tar.gz"
sdist_sha256="53a4ff697cb42530b5a6d2f9a0199c874cad48f98891103c5ce8b7d4da40ae72"
# The version the patch writes into setup.py (as the release workflow reads it), so a bump to +didsa.N needs no edit here.
version="$(sed -n "s/^+ *version='\([^']*\)'.*/\1/p" "$here/py-slvs-1.0.6-didsa.patch" | head -n 1)"
[ -n "$version" ] || { echo "build_wheel.sh: cannot read the version from py-slvs-1.0.6-didsa.patch" >&2; exit 1; }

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
mkdir "$work/wheel"
"$python" -m pip wheel --no-deps -w "$work/wheel" .
wheel="$(ls "$work"/wheel/py_slvs-"$version"-*.whl)"

# conda-forge's compilers (the Dockerfile's old build stage, the release workflow) link the extension with an absolute RPATH to the build
# environment's lib folder, which does not exist where the wheel is installed: there `import py_slvs` would find the system's libstdc++
# (older than the GLIBCXX the extension needs, on Debian) unless something had loaded the environment's first. Point it at the lib folder of
# the environment it is installed in instead: site-packages/py_slvs/_slvs.so -> ../../.. is <env>/lib. A build with the system's compilers
# has no RPATH and is left alone, and so is a build on macOS or Windows (no ELF, no readelf).
if [ "$(uname -s)" = Linux ]; then
"$python" - "$wheel" <<'PY'
import base64, hashlib, os, shutil, subprocess, sys, tempfile, zipfile
path = sys.argv[1]
with zipfile.ZipFile(path) as z:
    infos = z.infolist()
    data = {i.filename: z.read(i.filename) for i in infos}
(so_name,) = [n for n in data if n.endswith(".so")]
with tempfile.TemporaryDirectory() as tmp:
    so = os.path.join(tmp, "x.so")
    with open(so, "wb") as f:
        f.write(data[so_name])
    dynamic = subprocess.run(["readelf", "-d", so], check=True, capture_output=True, text=True).stdout
    if "RPATH" not in dynamic and "RUNPATH" not in dynamic:
        sys.exit(0)
    if not shutil.which("patchelf"):
        sys.exit("build_wheel.sh: the extension has an RPATH to the build environment; 'patchelf' is needed to replace it")
    subprocess.run(["patchelf", "--set-rpath", "$ORIGIN/../../..", so], check=True)
    with open(so, "rb") as f:
        data[so_name] = f.read()
digest = base64.urlsafe_b64encode(hashlib.sha256(data[so_name]).digest()).rstrip(b"=").decode()
(record,) = [n for n in data if n.endswith(".dist-info/RECORD")]
lines = [f"{so_name},sha256={digest},{len(data[so_name])}" if l.split(",")[0] == so_name else l for l in data[record].decode().splitlines()]
data[record] = ("\n".join(lines) + "\n").encode()
with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
    for i in infos:
        z.writestr(i, data[i.filename])
print(f"{so_name}: RPATH set to $ORIGIN/../../..")
PY
fi
cp "$wheel" "$out/"
ls "$out"/py_slvs-"$version"-*.whl

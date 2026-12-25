#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s [output.zip]\n' "${0##*/}" >&2
}

die() {
  echo "Error: $1" >&2
  exit 1
}

if [ "$#" -gt 1 ]; then
  usage
  exit 2
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

out_path="${1:-gos-windows.zip}"
case "$out_path" in
  /*) ;;
  *) out_path="${repo_root}/${out_path}" ;;
esac

# Drop an old zip first, so a failed build never leaves one that looks current.
rm -f "$out_path" || die "cannot replace ${out_path}."
command -v python3 >/dev/null 2>&1 || die "python3 is required to build gos-windows.zip."

# Build beside the target and rename, so the zip is complete or absent.
out_dir="$(dirname "$out_path")"
{ mkdir -p "$out_dir" && tmp_dir="$(mktemp -d "${out_dir}/.gos-zip.XXXXXX")"; } \
  || die "cannot write to ${out_dir}."
trap 'rm -rf "$tmp_dir"' EXIT

# Stored, not deflated: compressed bytes vary with the zlib build.
python3 -I - "${tmp_dir}/package.zip" <<'PY' || die "could not build ${out_path}."
import sys
import zipfile

entries = (
    ("gos/", None, 0o40755),
    ("gos/LICENSE", "LICENSE", 0o100644),
    ("gos/gos.cmd", "packaging/windows/gos.cmd", 0o100644),
    ("gos/gos.sh", "gos.sh", 0o100755),
    ("gos/uninstall.ps1", "packaging/windows/uninstall.ps1", 0o100644),
)

files = []
for name, source, mode in entries:
    data = b""
    if source:
        try:
            with open(source, "rb") as handle:
                data = handle.read()
        except OSError:
            pass
        if not data:
            sys.exit("Error: %s is missing, unreadable or empty." % source)
    files.append((name, data, mode))

with zipfile.ZipFile(sys.argv[1], "w") as archive:
    for name, data, mode in files:
        info = zipfile.ZipInfo(name, (2000, 1, 1, 0, 0, 0))
        info.create_system = 3
        info.create_version = info.extract_version = 20
        info.external_attr = mode << 16 | (0x10 if name.endswith("/") else 0)
        info.compress_type = zipfile.ZIP_STORED
        archive.writestr(info, data)
PY

mv -f "${tmp_dir}/package.zip" "$out_path" || die "cannot write ${out_path}."

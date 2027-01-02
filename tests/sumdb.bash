#!/usr/bin/env bash
set -euo pipefail
# gos-suite: skip-os=windows
# Optional independent toolchain verification against sum.golang.org and
# proxy.golang.org (GOS_VERIFY=sumdb), including dirhash h1: vectors,
# pre-activation gating, gos verify JSON schema, and fail-closed security checks.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
script="${repo_root}/gos.sh"
test_root="$(mktemp -d)"
original_path="$PATH"
# A developer may use side-by-side mode: point any leak at a path we can check.
export GOS_VERSIONS_DIR="${test_root}/ambient/versions" GOS_HOME="${test_root}/ambient"

cleanup() {
  rm -rf "$test_root"
}
trap cleanup EXIT

if ! command -v python3 >/dev/null 2>&1; then
  skip_assertion "sumdb suite requires python3 to construct zip fixtures"
  exit 0
fi

# Fixtures are signed with a test seed, so the scripts under test trust its key.
# Only the known-answer test uses the production key.
production_lib="${test_root}/gos-production-lib.sh"
sed '$d' "$script" >"$production_lib"
test_sumdb_key="sum.golang.org+1164c9b7+AYqI4910CfGV/VLbLTy6XXLKZwm/HZQSG/N0iAG0D29c"
script="${test_root}/gos.sh"
sed "s|^_GOS_SUMDB_KEY=.*|_GOS_SUMDB_KEY='${test_sumdb_key}'|" "${repo_root}/gos.sh" >"$script"
[ "$(grep -cF "$test_sumdb_key" "$script")" -eq 1 ] || fail "could not replace the sumdb verifier key"

# Strip main "$@" so pure helpers can be unit-tested directly under Bash.
sourceable_script="${test_root}/gos-lib.sh"
sed '$d' "$script" >"$sourceable_script"

# ---- 1. Canonical dirhash h1: test vectors and sumdb parser -----------------

vec_dir_plain="${test_root}/vec-plain"
mkdir -p "$vec_dir_plain"
printf 'data for xyz' >"${vec_dir_plain}/xyz"
printf 'data for abc' >"${vec_dir_plain}/abc"

plain_h1="$(
  bash -c '
    set -euo pipefail
    . "$1"
    _gos_dirhash_h1 "$2" "" "$3"
  ' bash "$sourceable_script" "$vec_dir_plain" "${test_root}/vec-plain-work"
)"
[ "$plain_h1" = "h1:EP6WfDoQTSk9klnxcjriWJOGztueJUywHNmWeq+efB8=" ] \
  || fail "dirhash plain vector mismatch: got ${plain_h1}"

vec_dir_prefixed="${test_root}/vec-prefixed"
mkdir -p "${vec_dir_prefixed}/bin" "${vec_dir_prefixed}/src"
printf 'hello world\n' >"${vec_dir_prefixed}/README"
printf '#!/bin/sh\necho hi\n' >"${vec_dir_prefixed}/bin/tool"
: >"${vec_dir_prefixed}/empty"
printf 'package a\n' >"${vec_dir_prefixed}/src/a.go"

prefixed_h1="$(
  bash -c '
    set -euo pipefail
    . "$1"
    _gos_dirhash_h1 "$2" "example.com/mod@v1.0.0" "$3"
  ' bash "$sourceable_script" "$vec_dir_prefixed" "${test_root}/vec-prefixed-work"
)"
[ "$prefixed_h1" = "h1:Q0yI2XwEBZ21PwOh41ucfkoYyEfpJeJEufRWi967gvU=" ] \
  || fail "dirhash prefixed vector mismatch: got ${prefixed_h1}"

# Extreme byte values (0x00 and 0xff) in _gos_hex_to_base64.
zero_b64="$(
  bash -c '
    set -euo pipefail
    . "$1"
    _gos_hex_to_base64 "0000000000000000000000000000000000000000000000000000000000000000"
  ' bash "$sourceable_script"
)"
[ "$zero_b64" = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" ] \
  || fail "hex_to_base64 0x00 vector mismatch: got ${zero_b64}"

ff_b64="$(
  bash -c '
    set -euo pipefail
    . "$1"
    _gos_hex_to_base64 "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
  ' bash "$sourceable_script"
)"
[ "$ff_b64" = "//////////////////////////////////////////8=" ] \
  || fail "hex_to_base64 0xff vector mismatch: got ${ff_b64}"
pass "dirhash h1: and hex-to-base64 match canonical Go vectors (including 0x00/0xff)"

# Sumdb lookup response parser: valid, duplicate, bad record number, bad hash.
lookup_valid="${test_root}/lookup-valid"
cat >"$lookup_valid" <<'LOOKUP'
34531161
golang.org/toolchain v0.0.1-go1.24.0.darwin-arm64 h1:83U4VVW+zeUrYg5nEhkxatY8JRWliLuMyNR8FJXZKhQ=
golang.org/toolchain v0.0.1-go1.24.0.darwin-arm64/go.mod h1:8wlg68NqwW7eMnI1aABk/C2pDYXj8mrMY4TyRfiLeS0=

go.sum database tree
73678074
n01UFRGRhncy6m+BhqtpeqagFsJfAjkt1JAjwExcvJM=
LOOKUP
parsed_h1="$(
  bash -c '
    set -euo pipefail
    . "$1"
    _gos_parse_sumdb_h1 "$2" "golang.org/toolchain" "v0.0.1-go1.24.0.darwin-arm64"
  ' bash "$sourceable_script" "$lookup_valid"
)"
[ "$parsed_h1" = "h1:83U4VVW+zeUrYg5nEhkxatY8JRWliLuMyNR8FJXZKhQ=" ] \
  || fail "sumdb parser extracted wrong h1: ${parsed_h1}"

for bad_case in bad-num bad-hash dup-line wrong-ver; do
  bad_file="${test_root}/lookup-${bad_case}"
  case "$bad_case" in
    bad-num)
      printf 'notanumber\ngolang.org/toolchain v0.0.1-go1.24.0.darwin-arm64 h1:83U4VVW+zeUrYg5nEhkxatY8JRWliLuMyNR8FJXZKhQ=\n\n' >"$bad_file"
      ;;
    bad-hash)
      printf '1\ngolang.org/toolchain v0.0.1-go1.24.0.darwin-arm64 h1:short\n\n' >"$bad_file"
      ;;
    dup-line)
      printf '1\ngolang.org/toolchain v0.0.1-go1.24.0.darwin-arm64 h1:83U4VVW+zeUrYg5nEhkxatY8JRWliLuMyNR8FJXZKhQ=\ngolang.org/toolchain v0.0.1-go1.24.0.darwin-arm64 h1:83U4VVW+zeUrYg5nEhkxatY8JRWliLuMyNR8FJXZKhQ=\n\n' >"$bad_file"
      ;;
    wrong-ver)
      printf '1\ngolang.org/toolchain v0.0.1-go1.24.1.darwin-arm64 h1:83U4VVW+zeUrYg5nEhkxatY8JRWliLuMyNR8FJXZKhQ=\n\n' >"$bad_file"
      ;;
  esac
  if bash -c 'set -euo pipefail; . "$1"; _gos_parse_sumdb_h1 "$2" "golang.org/toolchain" "v0.0.1-go1.24.0.darwin-arm64"' bash "$sourceable_script" "$bad_file" >/dev/null 2>&1; then
    fail "sumdb parser accepted malformed lookup (${bad_case})"
  fi
done
pass "sumdb lookup parser extracts exact h1: and rejects malformed responses"

# '@' and ':' are legal in a path, and IPv6 hosts and ports stay valid.
for good_url in "https://corp.example/@team/go@v1" "https://corp.example:8443/a:b" "https://[::1]:8443" "https://[fe80::1%25en0]:8443"; do
  bash -c '. "$1"; _gos_validate_sumdb_endpoint GOS_GOPROXY_URL "$2"' bash "$sourceable_script" "$good_url" \
    || fail "valid endpoint URL was rejected: ${good_url}"
done
pass "sumdb endpoint validation accepts '@' in paths, ports, and IPv6 hosts"

# Percent-encoded hosts, backslashes, and control bytes are rejected before any
# host comparison, and public-host/endpoint helpers normalize case, default
# ports (including leading zeros), and a single trailing DNS root dot.
bash -c '
  set -euo pipefail
  . "$1"

  for bad_url in \
    "https://sum%2egolang.org" \
    "https://sum.golang.org\\foo" \
    "https://sum.golang.org/a"$'\''\033'\''"b"; do
    out=$(_gos_validate_sumdb_endpoint GOS_SUMDB_URL "$bad_url" 2>&1) && {
      echo "accepted invalid URL: ${bad_url}" >&2
      exit 1
    }
    case "$out" in
      *"$bad_url"*) echo "echoed rejected URL" >&2; exit 1 ;;
    esac
  done

  # Non-C locale must still ASCII-fold I -> i (not dotless i).
  folded=$(env -u LC_ALL LANG=tr_TR.UTF-8 bash -c '\''. "$1"; _gos_url_normalized_host "HTTPS://SUM.GOLANG.ORG.:0443/"'\'' bash "$1")
  [ "$folded" = "sum.golang.org" ] || { echo "tr_TR host fold failed: ${folded}" >&2; exit 1; }
  folded_i=$(env -u LC_ALL LANG=tr_TR.UTF-8 bash -c '\''. "$1"; _gos_url_normalized_host "https://API.EXAMPLE.COM:443"'\'' bash "$1")
  [ "$folded_i" = "api.example.com" ] || { echo "tr_TR I fold failed: ${folded_i}" >&2; exit 1; }
  [ "$(_gos_url_normalized_host "https://[::1]:443")" = "[::1]" ] || { echo "IPv6 host mismatch" >&2; exit 1; }
  [ "$(_gos_url_normalized_host "https://[FE80::1%25EN0]:8443/p")" = "[fe80::1%25en0]" ] || { echo "IPv6 zone host mismatch" >&2; exit 1; }
  ! _gos_url_normalized_host "https://user@sum.golang.org" >/dev/null || { echo "accepted userinfo" >&2; exit 1; }
  ! _gos_url_normalized_host "https://[::1" >/dev/null || { echo "accepted unclosed IPv6" >&2; exit 1; }
  ! _gos_url_normalized_host "https://sum.golang.org:port" >/dev/null || { echo "accepted non-numeric port" >&2; exit 1; }

  for pub_url in \
    "https://sum.golang.org" \
    "https://SUM.GOLANG.ORG" \
    "https://Sum.GoLang.Org/" \
    "https://sum.golang.org:443" \
    "https://sum.golang.org:0443" \
    "https://sum.golang.org." \
    "https://SUM.GOLANG.ORG.:443///" \
    "https://sum.golang.org/prefix" \
    "https://sum.golang.org:8443" \
    "https://PROXY.GOLANG.ORG.:0443/" \
    "https://proxy.golang.org/prefix"; do
    _gos_is_public_host "$pub_url" sum.golang.org proxy.golang.org \
      || { echo "expected public host: ${pub_url}" >&2; exit 1; }
  done

  for custom_url in \
    "https://sumdb.corp.example" \
    "https://sum.golang.org.corp.example" \
    "https://evil-sum.golang.org" \
    "https://sub.sum.golang.org" \
    "https://sumdb.corp.example/@team/db" \
    "https://[::1]:443" \
    "https://[fe80::1%25en0]:8443" \
    "https://sum.golang.org.."; do
    ! _gos_is_public_host "$custom_url" sum.golang.org proxy.golang.org \
      || { echo "unexpected public host: ${custom_url}" >&2; exit 1; }
  done

  for pub_ep in \
    "https://sum.golang.org" \
    "https://SUM.GOLANG.ORG" \
    "https://Sum.GoLang.Org/" \
    "https://sum.golang.org:443" \
    "https://sum.golang.org:0443" \
    "https://sum.golang.org." \
    "https://SUM.GOLANG.ORG.:443///" \
    "https://SUM.GOLANG.ORG.:0443/"; do
    _gos_is_public_endpoint "$pub_ep" sum.golang.org \
      || { echo "expected public endpoint: ${pub_ep}" >&2; exit 1; }
  done

  for non_ep in \
    "https://sum.golang.org/prefix" \
    "https://sum.golang.org:8443" \
    "https://sum.golang.org:443/prefix" \
    "https://proxy.golang.org" \
    "https://sumdb.corp.example" \
    "https://sum.golang.org.corp.example" \
    "https://[::1]:443"; do
    ! _gos_is_public_endpoint "$non_ep" sum.golang.org \
      || { echo "unexpected public endpoint: ${non_ep}" >&2; exit 1; }
  done
' bash "$sourceable_script" \
  || fail "sumdb host/endpoint normalization unit checks failed"
pass "sumdb host/endpoint normalization handles case, default ports, trailing dots, IPv6, and rejects %/\\ and control bytes"

# ---- Fixture builder for real tar.gz + module zip + sumdb lookup ------------

fixtures_dir="${test_root}/fixtures"
mkdir -p "$fixtures_dir"

# Tiles that the recorded response below needs; the deep fixture tree has its size.
deep_tiles="${test_root}/deep-tiles"
cat >"$deep_tiles" <<'TILES'
tile/8/3/000.p/4
tile/8/2/002
tile/8/1/760
tile/8/0/x194/811
tile/8/2/004.p/116
tile/8/1/x001/140.p/249
tile/8/0/x292/089.p/214
TILES
python3 - "$fixtures_dir" "$test_sumdb_key" "$deep_tiles" <<'PY'
import base64
import hashlib
import io
import json
import os
import stat
import sys
import tarfile
import warnings
import zipfile

warnings.filterwarnings("ignore", message="Duplicate name:")
out = sys.argv[1]
records = {}


def build_toolchain(version, os_name, arch, tar_overrides=None, zip_overrides=None, zip_mode="normal"):
    tar_overrides = tar_overrides or {}
    zip_overrides = zip_overrides or {}
    sumdb_arch = "arm" if arch == "armv6l" else arch
    mod_ver = f"v0.0.1-go{version}.{os_name}-{sumdb_arch}"
    prefix = f"golang.org/toolchain@{mod_ver}"

    base_files = {
        "VERSION": f"go{version}\n".encode(),
        "bin/go": f"#!/usr/bin/env bash\necho 'go version go{version} {os_name}/{sumdb_arch}'\n".encode(),
        "src/go.mod": b"module std\n\ngo 1.24\n",
        "src/hello.go": b"package main\nfunc main() {}\n",
    }

    tar_files = dict(base_files)
    tar_files.update(tar_overrides)
    tar_name = f"go{version}.{os_name}-{arch}.tar.gz"
    tar_path = os.path.join(out, tar_name)
    with tarfile.open(tar_path, "w:gz") as tf:
        for rel, data in sorted(tar_files.items()):
            info = tarfile.TarInfo(f"go/{rel}")
            info.size = len(data)
            info.mode = 0o755 if rel.startswith("bin/") else 0o644
            tf.addfile(info, io.BytesIO(data))
    tar_sha = hashlib.sha256(open(tar_path, "rb").read()).hexdigest()

    zip_files = {}
    for rel, data in base_files.items():
        zip_rel = (rel[:-6] + "_go.mod") if (rel == "go.mod" or rel.endswith("/go.mod")) else rel
        zip_files[zip_rel] = data
    zip_files.update(zip_overrides)

    zip_name = f"{mod_ver}.zip"
    zip_path = os.path.join(out, zip_name)
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for rel, data in sorted(zip_files.items()):
            zi = zipfile.ZipInfo(f"{prefix}/{rel}")
            zi.external_attr = (0o755 if rel.startswith("bin/") else 0o644) << 16
            zf.writestr(zi, data)
        if zip_mode == "duplicate":
            zf.writestr(f"{prefix}/VERSION", b"duplicate-version\n")
        elif zip_mode == "traversal":
            zf.writestr("../escape.txt", b"escaped\n")
        elif zip_mode == "symlink":
            zi = zipfile.ZipInfo(f"{prefix}/evil-link")
            zi.create_system = 3
            zi.external_attr = (stat.S_IFLNK | 0o777) << 16
            zf.writestr(zi, b"bin/go")
        elif zip_mode == "double-slash":
            zf.writestr(f"{prefix}/src//hello.go", b"package main\n// shadow\n")
        elif zip_mode == "dot-segment":
            zf.writestr(f"{prefix}/src/./hello.go", b"package main\n// shadow\n")

    # Compute genuine dirhash h1: of the normal zip entries.
    lines = []
    for rel in sorted(zip_files.keys()):
        h = hashlib.sha256(zip_files[rel]).hexdigest()
        lines.append(f"{h}  {prefix}/{rel}\n")
    h1 = "h1:" + base64.b64encode(hashlib.sha256("".join(lines).encode()).digest()).decode("ascii")

    records[mod_ver] = (
        f"golang.org/toolchain {mod_ver} {h1}\n"
        f"golang.org/toolchain {mod_ver}/go.mod h1:8wlg68NqwW7eMnI1aABk/C2pDYXj8mrMY4TyRfiLeS0=\n"
    ).encode()

    return {"version": f"go{version}", "stable": "rc" not in version, "files": [{"filename": tar_name, "os": os_name, "arch": arch, "kind": "archive", "sha256": tar_sha}]}


feed = [
    build_toolchain("1.20.14", "darwin", "arm64"),
    build_toolchain("1.24.0", "darwin", "arm64", tar_overrides={"doc/README.md": b"official doc file\n"}),
    build_toolchain("1.27rc1", "darwin", "arm64"),
    build_toolchain("1.24.1", "darwin", "arm64", tar_overrides={"src/hello.go": b"package main\n// tampered!\n"}),
    build_toolchain("1.24.2", "darwin", "arm64", zip_mode="duplicate"),
    build_toolchain("1.24.3", "darwin", "arm64", zip_mode="traversal"),
    build_toolchain("1.24.4", "darwin", "arm64", zip_mode="symlink"),
    build_toolchain("1.24.5", "darwin", "arm64", zip_mode="double-slash"),
    build_toolchain("1.24.6", "darwin", "arm64", zip_mode="dot-segment"),
    build_toolchain("1.24.7", "darwin", "arm64", tar_overrides={"src/injected.go": b"package main\n// injected\n"}),
]
with open(os.path.join(out, "feed.json"), "w") as ff:
    json.dump(feed, ff)

# Also build a tampered zip for 1.24.0 (differs from 1.24.0's sumdb h1:).
with zipfile.ZipFile(os.path.join(out, "v0.0.1-go1.24.0.darwin-arm64.tampered.zip"), "w") as zf:
    zf.writestr("golang.org/toolchain@v0.0.1-go1.24.0.darwin-arm64/VERSION", b"go1.24.0-tampered\n")


# Minimal Ed25519 signer. It shares no code with the verifier in gos.sh.
P, L = 2**255 - 19, 2**252 + 27742317777372353535851937790883648493
D = -121665 * pow(121666, P - 2, P) % P
BASE = (15112221349535400772501151409588531511454012693041857206046113283949847762202, 4 * pow(5, P - 2, P) % P)


def add(p, q):
    (a, b), (c, d) = p, q
    t = D * a * b * c * d
    return ((a * d + b * c) * pow(1 + t, P - 2, P) % P, (b * d + a * c) * pow(1 - t, P - 2, P) % P)


def mul(s, p):
    q = (0, 1)
    for bit in bin(s)[2:]:
        q = add(q, q)
        if bit == "1":
            q = add(q, p)
    return q


def encode(p):
    return (p[1] | (p[0] & 1) << 255).to_bytes(32, "little")


def num(*parts):
    return int.from_bytes(hashlib.sha512(b"".join(parts)).digest(), "little")


class Key:
    def __init__(self, seed):
        h = hashlib.sha512(seed).digest()
        self.a = int.from_bytes(h[:32], "little") & ((1 << 254) - 8) | (1 << 254)
        self.prefix, self.pub = h[32:], encode(mul(self.a, BASE))
        self.id = hashlib.sha256(b"sum.golang.org\n\x01" + self.pub).digest()[:4]

    # A given commitment encodes the identity point, so its nonce is zero.
    def sign(self, msg, commitment=None):
        nonce = 0 if commitment else num(self.prefix, msg) % L
        commitment = commitment or encode(mul(nonce, BASE))
        s = (nonce + num(commitment, self.pub, msg) * self.a) % L
        return commitment + s.to_bytes(32, "little")


def sig_line(key_id, sig, name="sum.golang.org"):
    return f"\u2014 {name} {base64.b64encode(key_id + sig).decode()}\n".encode()


key, other_key = Key(b"\x01" * 32), Key(b"\x02" * 32)
verifier = f"sum.golang.org+{key.id.hex()}+{base64.b64encode(bytes([1]) + key.pub).decode()}"
assert verifier == sys.argv[2], verifier


# A tree of 300 records: a full and a partial tile at level 0, one at level 1.
def node(a, b):
    return hashlib.sha256(b"\x01" + a + b).digest()


def root_of(hashes):
    if len(hashes) == 1:
        return hashes[0]
    k = 1 << ((len(hashes) - 1).bit_length() - 1)
    return node(root_of(hashes[:k]), root_of(hashes[k:]))


SIZE = 300
target = "v0.0.1-go1.24.0.darwin-arm64"
leaves = [b"example.com/m v1.0.%d h1:x\n" % i for i in range(SIZE)]
index = {mod_ver: 250 + i for i, mod_ver in enumerate(records)}
index[target] = 290
for mod_ver, record in records.items():
    leaves[index[mod_ver]] = record
level0 = [hashlib.sha256(b"\x00" + leaf).digest() for leaf in leaves]
level1 = [root_of(level0[:256])]
root = root_of(level0)

# The full copies stand for a server whose tree has grown since the lookup.
filler = [hashlib.sha256(b"later %d" % i).digest() for i in range(256)]
for path, hashes in {
    "0/000": level0[:256],
    "0/001.p/44": level0[256:],
    "0/001": (level0[256:] + filler)[:256],
    "1/000.p/1": level1,
    "1/000": (level1 + filler)[:256],
}.items():
    with open(os.path.join(out, "tile-" + path.replace("/", "_")), "wb") as tf:
        tf.write(b"".join(hashes))


def tree_note(size=b"%d" % SIZE, root=root, extra=b""):
    return b"go.sum database tree\n%s\n%s\n%s" % (size, base64.b64encode(root), extra)


def write_lookup(name, record, record_id, note, sigs):
    with open(os.path.join(out, name + ".lookup"), "wb") as lf:
        lf.write(b"%s\n%s\n%s\n%s" % (record_id, record, note, sigs))


note = tree_note()
sig = key.sign(note)
good = sig_line(key.id, sig)
# The real database also signs with ML-DSA-44, under the same name.
unknown = sig_line(b"\xc9\x87\x40\x7f", b"\x05" * 2420)
for mod_ver, record in records.items():
    write_lookup(mod_ver, record, b"%d" % index[mod_ver], note, good + unknown)

record, record_id = records[target], b"%d" % index[target]


def case(name, record=record, record_id=record_id, note=note, sigs=None):
    write_lookup(f"{target}.{name}", record, record_id, note, sig_line(key.id, key.sign(note)) if sigs is None else sigs)


extra_note = tree_note(extra=b"extra line\n\nanother\n")
case("extra-line", note=extra_note)

# A tree as large as the recorded one, with tiles at levels 0 to 3. Every hash
# outside the path to the record is made up when a tile or the root needs it.
DEEP_ID, DEEP_SIZE = 49871717, 74774998


def deep(lo, hi):
    if hi - lo in (1, 256, 256**2, 256**3) and (hi - lo == 1 or not lo <= DEEP_ID < hi):
        return hashlib.sha256(b"\x00" + record if lo == DEEP_ID else b"deep %d %d" % (lo, hi)).digest()
    k = 1 << ((hi - lo - 1).bit_length() - 1)
    return node(deep(lo, lo + k), deep(lo + k, hi))


for path in open(sys.argv[3]).read().split():
    level, *groups = path.split(".p/")[0].split("/")[2:]
    start, unit = int("".join(groups).replace("x", "")) * 256, 256 ** int(level)
    width = int(path.split(".p/")[1]) if ".p/" in path else 256
    with open(os.path.join(out, "tile-" + path[len("tile/8/"):].replace("/", "_")), "wb") as tf:
        tf.write(b"".join(deep(i * unit, (i + 1) * unit) for i in range(start, start + width)))
case("deep-tree", record_id=b"%d" % DEEP_ID, note=tree_note(b"%d" % DEEP_SIZE, deep(0, DEEP_SIZE)))
# Only the first signature of a known key counts, as in Go's note package.
case("repeated-signature", sigs=unknown + good + sig_line(key.id, other_key.sign(note)))

forged = record.replace(record.split()[2], b"h1:" + base64.b64encode(b"\x07" * 32), 1)
case("forged-hash", record=forged)
case("other-id", record_id=b"289")
case("other-root", note=tree_note(root=b"\x07" * 32), sigs=good)
case("other-size", note=tree_note(size=b"301"), sigs=good)
case("altered-signature", sigs=sig_line(key.id, sig[:40] + bytes([sig[40] ^ 1]) + sig[41:]))
case("no-signature", sigs=b"")
case("unknown-signature", sigs=unknown)
case("other-key", sigs=sig_line(other_key.id, other_key.sign(note)))
case("other-key-forged-id", sigs=sig_line(key.id, other_key.sign(note)))
case("other-name", sigs=sig_line(key.id, sig, "sum.example.com"))
case("invalid-then-valid", sigs=sig_line(key.id, other_key.sign(note)) + good)
case("malformed-line", sigs=good + b"- not a signature\n")
case("cut-signatures", sigs=(good + unknown)[:-1])
case("control-byte", note=tree_note(extra=b"extra\x01line\n"))
case("bad-utf8", note=tree_note(extra=b"extra\xffline\n"))
case("padded-id", record_id=b"0" + record_id)
case("padded-size", note=tree_note(size=b"0300"))
case("id-outside-tree", record_id=b"300")
case("short-root", note=tree_note(root=root[:31]))
case("other-note", note=note.replace(b"go.sum", b"go.mod"))
case("short-note", note=b"go.sum database tree\n300\n")
with open(os.path.join(out, f"{target}.no-note.lookup"), "wb") as lf:
    lf.write(record_id + b"\n" + record + b"\n")

# These satisfy the verification equation, but are not its only valid encoding.
high_s = (int.from_bytes(sig[32:], "little") + L).to_bytes(32, "little")
case("high-s", sigs=sig_line(key.id, sig[:32] + high_s))
case("trailing-byte", sigs=sig_line(key.id, sig + b"\x00"))
case("point-above-p", sigs=sig_line(key.id, key.sign(note, (P + 1).to_bytes(32, "little"))))
case("point-negative-zero", sigs=sig_line(key.id, key.sign(note, (1 | 1 << 255).to_bytes(32, "little"))))
PY

# Fake bin: fake uname + fake curl; real tar, unzip, shasum/sha256sum, base64, awk, sort.
fake_bin="${test_root}/fake-bin"
mkdir -p "$fake_bin"

cat >"${fake_bin}/uname" <<'FAKE_UNAME'
#!/usr/bin/env bash
case "${1:-}" in
  -s) echo "Darwin" ;;
  -m) echo "arm64" ;;
  *) echo "Darwin" ;;
esac
FAKE_UNAME

cat >"${fake_bin}/curl" <<'FAKE_CURL'
#!/usr/bin/env bash
set -euo pipefail

output=""
url=""
netrc=""
retry=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o)
      output="$2"
      shift 2
      ;;
    --retry)
      retry=1
      shift 2
      ;;
    --proto | --proto-redir | --connect-timeout | --max-time | --speed-limit | --speed-time | -C)
      shift 2
      ;;
    --netrc-optional)
      netrc=" netrc"
      shift
      ;;
    --tlsv1.2 | --compressed | --progress-bar | -fsSL | -fSL)
      shift
      ;;
    *)
      url="$1"
      shift
      ;;
  esac
done

printf '%s\n' "$url" >>"$GOS_TEST_URL_LOG"
printf '%s%s\n' "$url" "$netrc" >>"${GOS_TEST_URL_LOG%.log}-netrc.log"

dispatch_url="$url"
case "$dispatch_url" in
  https://*)
    _rest="${dispatch_url#https://}"
    _auth="${_rest%%/*}"
    _path="${_rest#"$_auth"}"
    _host="${_auth%%:*}"
    _host="$(printf '%s' "$_host" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
    _host="${_host%.}"
    case "$_host" in
      sum.golang.org | proxy.golang.org)
        dispatch_url="https://${_host}${_path}"
        ;;
    esac
    ;;
esac

case "$dispatch_url" in
  'https://go.dev/dl/?mode=json' | 'https://go.dev/dl/?mode=json&include=all')
    cat "${GOS_TEST_FIXTURES}/feed.json"
    ;;
  https://go.dev/dl/go*.tar.gz | https://mirror.example/dl/go*.tar.gz)
    pkg="${url##*/}"
    cp "${GOS_TEST_FIXTURES}/${pkg}" "$output"
    ;;
  https://sum.golang.org/lookup/golang.org/toolchain@* | https://sum.golang.org/prefix/lookup/golang.org/toolchain@* | https://proxy.golang.org/lookup/golang.org/toolchain@* | https://sumdb.corp.example/lookup/golang.org/toolchain@* | https://sumdb.corp.example/@team/db/lookup/golang.org/toolchain@* | https://sum.golang.org.corp.example/lookup/golang.org/toolchain@*)
    if [ "${GOS_TEST_SUMDB_MODE:-ok}" = "fail" ]; then
      echo "curl: (22) The requested URL returned error: 503" >&2
      exit 22
    fi
    mod_ver="${url##*@}"
    case "${GOS_TEST_SUMDB_MODE:-ok}" in
      case:*) mod_ver="${mod_ver}.${GOS_TEST_SUMDB_MODE#case:}" ;;
    esac
    cat "${GOS_TEST_FIXTURES}/${mod_ver}.lookup"
    if [ "${GOS_TEST_SUMDB_MODE:-ok}" = "oversized" ]; then
      head -c 2000000 /dev/zero
    fi
    ;;
  https://sum.golang.org/tile/8/* | https://sum.golang.org/prefix/tile/8/* | https://proxy.golang.org/tile/8/* | https://sumdb.corp.example/tile/8/* | https://sumdb.corp.example/@team/db/tile/8/* | https://sum.golang.org.corp.example/tile/8/*)
    tile="${url##*/tile/8/}"
    tile_file="${GOS_TEST_FIXTURES}/tile-${tile//\//_}"
    case "${GOS_TEST_TILE_MODE:-ok}:${tile}" in
      missing:* | full-only:*.p/* | short-full:*.p/*)
        echo "curl: (22) The requested URL returned error: 404" >&2
        exit 22
        ;;
      short:0/* | short-full:0/*) head -c 64 "$tile_file" ;;
      cut:0/001.p/44)
        # curl --retry resends the body after the bytes already on stdout.
        if [ "$(grep -cFx "$url" "$GOS_TEST_URL_LOG")" -lt 3 ]; then
          head -c 64 "$tile_file"
          [ -n "$retry" ] || exit 18
        fi
        cat "$tile_file"
        ;;
      altered:0/*)
        head -c 32 /dev/zero
        tail -c +33 "$tile_file"
        ;;
      oversized:0/*)
        cat "$tile_file"
        head -c 100000 /dev/zero
        ;;
      *) cat "$tile_file" ;;
    esac
    ;;
  https://proxy.golang.org/golang.org/toolchain/@v/*.zip | https://proxy.golang.org/prefix/golang.org/toolchain/@v/*.zip | https://sum.golang.org/golang.org/toolchain/@v/*.zip | https://proxy.corp.example/golang.org/toolchain/@v/*.zip | https://proxy.corp.example/@team/go/golang.org/toolchain/@v/*.zip | https://proxy.golang.org.corp.example/golang.org/toolchain/@v/*.zip)
    if [ "${GOS_TEST_GOPROXY_MODE:-ok}" = "fail" ]; then
      echo "curl: (22) The requested URL returned error: 503" >&2
      exit 22
    fi
    zip_name="${url##*/}"
    [ "${GOS_TEST_GOPROXY_MODE:-ok}" != "tampered-zip" ] || zip_name="${zip_name%.zip}.tampered.zip"
    [ "${GOS_TEST_GOPROXY_MODE:-ok}" != "oversized" ] || zip_name="oversized.zip"
    if [ "$output" = "-" ]; then
      cat "${GOS_TEST_FIXTURES}/${zip_name}"
    else
      cp "${GOS_TEST_FIXTURES}/${zip_name}" "$output"
    fi
    ;;
  *)
    echo "unexpected curl URL: ${url}" >&2
    exit 1
    ;;
esac
FAKE_CURL

# The fake uname says Darwin, but Linux runners have no xcode-select.
printf '#!/usr/bin/env bash\nexit 0\n' >"${fake_bin}/xcode-select"
# Retries must wait, but not in this suite.
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\necho "$1" >>"${GOS_TEST_URL_LOG%%.log}-sleep.log"\n' >"${fake_bin}/sleep"
chmod +x "${fake_bin}/uname" "${fake_bin}/curl" "${fake_bin}/xcode-select" "${fake_bin}/sleep"

run_sumdb_gos() {
  local case_dir="$1"
  shift
  mkdir -p "$case_dir"
  : >"${case_dir}/urls.log"
  output=""
  status=0
  set +e
  output="$(
    if [ -n "${GOS_TEST_STDERR_FILE:-}" ]; then
      exec 3>"$GOS_TEST_STDERR_FILE"
    else
      exec 3>&1
    fi
    PATH="${GOS_TEST_PATH_OVERRIDE:-${fake_bin}:${original_path}}" \
      GOS_INSTALL_DIR="${case_dir}/go" \
      GOS_VERSIONS_DIR="" \
      GOS_HOME="" \
      GOS_ARCH="" \
      GOS_CACHE_DIR="${case_dir}/cache" \
      GOS_DOWNLOAD_MIRROR="${GOS_TEST_MIRROR:-}" \
      GOS_VERIFY="${GOS_TEST_VERIFY:-}" \
      GOS_SUMDB_URL="${GOS_TEST_SUMDB_URL:-}" \
      GOS_GOPROXY_URL="${GOS_TEST_GOPROXY_URL:-}" \
      GOS_REQUIRE_CHECKSUM="" \
      GOS_ALLOW_UNVERIFIED="" \
      GOS_TEST_FIXTURES="$fixtures_dir" \
      GOS_TEST_URL_LOG="${case_dir}/urls.log" \
      GOS_TEST_SUMDB_MODE="${GOS_TEST_SUMDB_MODE:-ok}" \
      GOS_TEST_GOPROXY_MODE="${GOS_TEST_GOPROXY_MODE:-ok}" \
      GOS_TEST_TILE_MODE="${GOS_TEST_TILE_MODE:-ok}" \
      GOS_REQUIRE_SUMDB_SIGNATURE="${GOS_TEST_REQUIRE_SIGNATURE:-}" \
      bash "$script" "$@" 2>&3
  )"
  status=$?
  set -e
}

# ---- 2. Invalid GOS_VERIFY / endpoint URLs fail with exit 2 -----------------

case_dir="${test_root}/invalid-verify"
GOS_TEST_VERIFY="bogus" run_sumdb_gos "$case_dir" install 1.24.0
assert_status 2 "$status" "invalid GOS_VERIFY on install" "$output"
assert_contains "$output" "GOS_VERIFY='bogus' must be unset or 'sumdb'" "invalid GOS_VERIFY message"
[ ! -s "${case_dir}/urls.log" ] || fail "invalid GOS_VERIFY must fail before network access"

GOS_TEST_VERIFY="bogus" run_sumdb_gos "$case_dir" verify
assert_status 2 "$status" "invalid GOS_VERIFY on verify" "$output"

GOS_TEST_VERIFY="sumdb" GOS_TEST_SUMDB_URL="http://sum.golang.org" run_sumdb_gos "$case_dir" install 1.24.0
assert_status 2 "$status" "non-https GOS_SUMDB_URL" "$output"
assert_contains "$output" "GOS_SUMDB_URL must be a single https:// base URL" "invalid sumdb url message"

for bad_proxy in "http://proxy.golang.org" "https://goproxy.io,direct"; do
  GOS_TEST_VERIFY="sumdb" GOS_TEST_GOPROXY_URL="$bad_proxy" run_sumdb_gos "$case_dir" install 1.24.0
  assert_status 2 "$status" "invalid GOS_GOPROXY_URL (${bad_proxy})" "$output"
  assert_contains "$output" "GOS_GOPROXY_URL must be a single https:// base URL" "invalid goproxy url message"
done

for bad_url in \
  "https://" \
  "https://sum.golang.org evil" \
  "https://sum.golang.org?foo=1" \
  "https://sum.golang.org#frag" \
  "https://sum.golang.org:port" \
  "https://sum%2egolang.org" \
  'https://sum.golang.org\foo' \
  "https://sum.golang.org/a"$'\033'"b"; do
  GOS_TEST_VERIFY="sumdb" GOS_TEST_SUMDB_URL="$bad_url" run_sumdb_gos "$case_dir" install 1.24.0
  assert_status 2 "$status" "malformed GOS_SUMDB_URL (${bad_url})" "$output"
  [ "$bad_url" = "https://" ] || assert_not_contains "$output" "$bad_url" "malformed GOS_SUMDB_URL must not echo input"
  [ ! -s "${case_dir}/urls.log" ] || fail "malformed GOS_SUMDB_URL must fail before network access"
done

GOS_TEST_VERIFY="bogus" run_sumdb_gos "$case_dir" doctor --json
assert_status 1 "$status" "doctor reports invalid GOS_VERIFY" "$output"
assert_contains "$output" "GOS_VERIFY='bogus' must be unset or 'sumdb'" "doctor invalid GOS_VERIFY message"
assert_contains "$output" '"name":"verify-policy"' "doctor reports GOS_VERIFY under its own check"
assert_not_contains "$output" "Unset GOS_REQUIRE_CHECKSUM" "doctor GOS_VERIFY hint must not blame GOS_REQUIRE_CHECKSUM"
pass "invalid GOS_VERIFY and malformed sumdb/goproxy URLs fail with exit 2"

# Credentials would show in `ps`, so both URLs refuse them without echoing them.
case_dir="${test_root}/url-credentials"
for url_var in GOS_SUMDB_URL GOS_GOPROXY_URL; do
  for bad_url in \
    "https://ci-user:s3cr3t@corp.example" \
    "https://s3cr3t@corp.example/go" \
    "https://ci-user:s3cr3t@corp.example?foo=1" \
    "http://ci-user:s3cr3t@corp.example" \
    "ci-user:s3cr3t@corp.example" \
    "https://corp.example/db?token=s3cr3t" \
    "https://corp.example/db#s3cr3t" \
    "https://ci-user:s3cr3t/x@corp.example"; do
    for command in "install 1.24.0" "verify --json" "doctor" "doctor --json"; do
      GOS_TEST_SUMDB_URL="" GOS_TEST_GOPROXY_URL=""
      case "$url_var" in
        GOS_SUMDB_URL) GOS_TEST_SUMDB_URL="$bad_url" ;;
        *) GOS_TEST_GOPROXY_URL="$bad_url" ;;
      esac
      # shellcheck disable=SC2086 # command carries its own arguments
      GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" $command
      case "$command" in
        doctor*) assert_status 1 "$status" "${command} with credentials in ${url_var}" "$output" ;;
        *) assert_status 2 "$status" "${command} with credentials in ${url_var}" "$output" ;;
      esac
      assert_contains "$output" "${url_var} must " "${command} names ${url_var}"
      assert_contains "$output" "credentials" "${command} explains the rejection of ${url_var}"
      assert_not_contains "$output" "s3cr3t" "${command} must not print the password in ${url_var}"
      assert_not_contains "$output" "ci-user" "${command} must not print the user in ${url_var}"
      [ ! -s "${case_dir}/urls.log" ] || fail "${command} must reject credentials in ${url_var} before network access"
    done
    assert_contains "$output" '"name":"verify-policy"' "doctor reports ${url_var} credentials under verify-policy"
    assert_contains "$output" ".netrc" "doctor points ${url_var} credentials to netrc"
  done
done
unset GOS_TEST_SUMDB_URL GOS_TEST_GOPROXY_URL
GOS_TEST_VERIFY="sumdb" GOS_TEST_GOPROXY_URL="https://ci-user:s3cr3t@corp.example" run_sumdb_gos "$case_dir" install 1.24.0
assert_contains "$output" "add the host to ~/.netrc" "install points credentials to netrc"
pass "credentials in GOS_SUMDB_URL and GOS_GOPROXY_URL are rejected unprinted before any download"

# ---- 3. Default (GOS_VERIFY unset) skips sumdb completely -------------------

case_dir="${test_root}/default-skip"
# Endpoint URLs only matter when sumdb verification is on.
GOS_TEST_SUMDB_URL="http://sum.golang.org" run_sumdb_gos "$case_dir" install 1.24.0
assert_status 0 "$status" "default install ignores GOS_SUMDB_URL" "$output"
! grep -q 'sum\.golang\.org\|proxy\.golang\.org' "${case_dir}/urls.log" \
  || fail "default install must not contact sumdb or goproxy"

GOS_TEST_STDERR_FILE="${case_dir}/verify.err" run_sumdb_gos "$case_dir" verify --json
assert_status 0 "$status" "default verify --json" "$output"
assert_contains "$output" '"sumdb":"skipped","ok":true}' "default verify reports sumdb skipped"
! grep -q 'sum\.golang\.org\|proxy\.golang\.org' "${case_dir}/urls.log" \
  || fail "default verify must not contact sumdb or goproxy"
pass "default mode skips sumdb requests and reports sumdb:skipped in verify --json"

# ---- 4. GOS_VERIFY=sumdb happy path (mirror-independent, _go.mod -> go.mod) -

case_dir="${test_root}/sumdb-ok"
GOS_TEST_VERIFY="sumdb" GOS_TEST_MIRROR="https://mirror.example/dl" run_sumdb_gos "$case_dir" install 1.24.0
assert_status 0 "$status" "sumdb install" "$output"
assert_contains "$output" "Sumdb verified (h1:" "sumdb install progress"
grep -Eq '^Sumdb verified \(h1:[^,]+, signature verified\)\.$' <<<"$output" \
  || fail "sumdb install progress must report signature verified: ${output}"
grep -qx "https://mirror.example/dl/go1.24.0.darwin-arm64.tar.gz" "${case_dir}/urls.log" \
  || fail "archive should come from mirror"
grep -qx "https://sum.golang.org/lookup/golang.org/toolchain@v0.0.1-go1.24.0.darwin-arm64" "${case_dir}/urls.log" \
  || fail "sumdb lookup must hit sum.golang.org independently of mirror"
grep -qx "https://proxy.golang.org/golang.org/toolchain/@v/v0.0.1-go1.24.0.darwin-arm64.zip" "${case_dir}/urls.log" \
  || fail "module zip must hit proxy.golang.org independently of mirror"
! grep -q ' netrc$' "${case_dir}/urls-netrc.log" \
  || fail "public endpoints must not read netrc: $(cat "${case_dir}/urls-netrc.log")"
[ -x "${case_dir}/go/bin/go" ] || fail "sumdb-verified install must activate Go"
[ -f "${case_dir}/cache/go1.24.0.darwin-arm64.tar.gz" ] \
  || fail "sumdb-verified network install must populate archive cache after verification"

GOS_TEST_VERIFY="sumdb" GOS_TEST_STDERR_FILE="${case_dir}/verify-sumdb.err" run_sumdb_gos "$case_dir" verify --json
assert_status 0 "$status" "sumdb verify --json" "$output"
assert_contains "$output" '"sumdb":"verified","sumdb_signature":"verified","ok":true}' "verify --json reports sumdb verified"
python3 - "${repo_root}/docs/schema/verify.schema.json" "$output" <<'PY'
import json, sys
schema = json.load(open(sys.argv[1]))
doc = json.loads(sys.argv[2])
assert doc["sumdb"] in schema["properties"]["sumdb"]["enum"]
assert set(schema["required"]) <= set(doc) <= set(schema["properties"])
assert doc["sumdb_signature"] in schema["properties"]["sumdb_signature"]["enum"]
PY

GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" verify
assert_status 0 "$status" "sumdb verify text" "$output"
assert_contains "$output" "sumdb: verified."$'\n'"sumdb signature: verified."$'\n' "verify text reports sumdb verified"
pass "GOS_VERIFY=sumdb verifies _go.mod-mapped toolchain on install and verify independently of mirror"

# Prerelease naming and custom HTTPS sumdb/goproxy endpoints.
case_dir="${test_root}/sumdb-pre-custom"
GOS_TEST_VERIFY="sumdb" \
  GOS_TEST_SUMDB_URL="https://sumdb.corp.example/" \
  GOS_TEST_GOPROXY_URL="https://proxy.corp.example/" \
  run_sumdb_gos "$case_dir" install 1.27rc1
assert_status 0 "$status" "sumdb prerelease with custom endpoints" "$output"
grep -qx "https://sumdb.corp.example/lookup/golang.org/toolchain@v0.0.1-go1.27rc1.darwin-arm64" "${case_dir}/urls.log" \
  || fail "custom sumdb URL or prerelease module version mismatch: $(cat "${case_dir}/urls.log")"
grep -qx "https://proxy.corp.example/golang.org/toolchain/@v/v0.0.1-go1.27rc1.darwin-arm64.zip" "${case_dir}/urls.log" \
  || fail "custom goproxy URL or prerelease zip mismatch: $(cat "${case_dir}/urls.log")"
pass "GOS_VERIFY=sumdb supports prerelease module names and custom HTTPS endpoints"

# An '@' in the path is not userinfo. Only overridden endpoints may read netrc,
# so a mirror or go.dev never receives its credentials.
case_dir="${test_root}/sumdb-at-path"
GOS_TEST_VERIFY="sumdb" GOS_TEST_MIRROR="https://mirror.example/dl" \
  GOS_TEST_SUMDB_URL="https://sumdb.corp.example/@team/db" \
  GOS_TEST_GOPROXY_URL="https://proxy.corp.example/@team/go" \
  run_sumdb_gos "$case_dir" install 1.24.0
assert_status 0 "$status" "custom endpoints with '@' in the path" "$output"
for endpoint_url in \
  "https://sumdb.corp.example/@team/db/lookup/golang.org/toolchain@v0.0.1-go1.24.0.darwin-arm64" \
  "https://sumdb.corp.example/@team/db/tile/8/0/001.p/44" \
  "https://proxy.corp.example/@team/go/golang.org/toolchain/@v/v0.0.1-go1.24.0.darwin-arm64.zip"; do
  grep -Fqx "${endpoint_url} netrc" "${case_dir}/urls-netrc.log" \
    || fail "endpoint request must use its path and read netrc: $(cat "${case_dir}/urls-netrc.log")"
done
grep -qx "https://mirror.example/dl/go1.24.0.darwin-arm64.tar.gz" "${case_dir}/urls-netrc.log" \
  || fail "mirror download must not read netrc: $(cat "${case_dir}/urls-netrc.log")"
pass "custom endpoints accept '@' in the path and only they read netrc"

# Normalized variants of the public hosts (case, default port, leading-zero
# port, trailing dot, custom port/path, or swapped public hosts) must never
# pass --netrc-optional, while custom hosts with a public prefix still do.
while IFS='|' read -r variant_name sumdb_variant proxy_variant; do
  case_dir="${test_root}/sumdb-public-${variant_name}"
  GOS_TEST_VERIFY="sumdb" \
    GOS_TEST_SUMDB_URL="$sumdb_variant" \
    GOS_TEST_GOPROXY_URL="$proxy_variant" \
    run_sumdb_gos "$case_dir" install 1.24.0
  assert_status 0 "$status" "public variant (${variant_name})" "$output"
  ! grep -q ' netrc$' "${case_dir}/urls-netrc.log" \
    || fail "public variant (${variant_name}) must not read netrc: $(cat "${case_dir}/urls-netrc.log")"
done <<'CASES'
upper-dot-zero-port|https://SUM.GOLANG.ORG.:0443///|https://PROXY.GOLANG.ORG.:443/
prefix-and-alt-port|https://sum.golang.org/prefix|https://proxy.golang.org:8443
swapped-public|https://proxy.golang.org|https://sum.golang.org
CASES

case_dir="${test_root}/sumdb-custom-prefix"
GOS_TEST_VERIFY="sumdb" \
  GOS_TEST_SUMDB_URL="https://sum.golang.org.corp.example" \
  GOS_TEST_GOPROXY_URL="https://proxy.golang.org.corp.example" \
  run_sumdb_gos "$case_dir" install 1.24.0
assert_status 0 "$status" "custom host with public prefix" "$output"
for endpoint_url in \
  "https://sum.golang.org.corp.example/lookup/golang.org/toolchain@v0.0.1-go1.24.0.darwin-arm64" \
  "https://sum.golang.org.corp.example/tile/8/0/001.p/44" \
  "https://proxy.golang.org.corp.example/golang.org/toolchain/@v/v0.0.1-go1.24.0.darwin-arm64.zip"; do
  grep -Fqx "${endpoint_url} netrc" "${case_dir}/urls-netrc.log" \
    || fail "custom host with public prefix must read netrc: $(cat "${case_dir}/urls-netrc.log")"
done
pass "normalized public host variants never read netrc while custom hosts still do"

# wget reads netrc by default, so it must be told not to for the public hosts.
wget_bin="${test_root}/wget-bin"
mkdir -p "$wget_bin"
ln -s "$(command -v bash)" "${wget_bin}/bash"
cat >"${wget_bin}/wget" <<'FAKE_WGET'
#!/usr/bin/env bash
[ "$1" != "--help" ] || { echo "--https-only --secure-protocol ${GOS_TEST_WGET_HELP:-}"; exit 0; }
printf '%s ' "$@"
FAKE_WGET
chmod +x "${wget_bin}/wget"
for wget_case in "--no-netrc|no-netrc|yes" "|no-netrc|no" "--no-netrc|netrc|no" "--no-netrc||no"; do
  IFS='|' read -r wget_help wget_mode wget_expected <<<"$wget_case"
  # shellcheck disable=SC2016
  wget_argv="$(PATH="$wget_bin" GOS_TEST_WGET_HELP="$wget_help" "${wget_bin}/bash" -c \
    '. "$1"; _gos_http_get https://corp.example/x - "$2"' bash "$sourceable_script" "$wget_mode" 2>&1)"
  assert_contains "$wget_argv" "https://corp.example/x" "wget request (${wget_case})"
  case "${wget_argv}:${wget_expected}" in
    *--no-netrc*:yes) ;;
    *--no-netrc*:no | *:yes) fail "wget --no-netrc expected=${wget_expected} (${wget_case}): ${wget_argv}" ;;
  esac
done
pass "wget skips netrc for the public endpoints when it supports --no-netrc"

# ---- 5. Tampered zip (h1: mismatch) fails with exit 4 and never activates ---

case_dir="${test_root}/tampered-zip"
GOS_TEST_VERIFY="sumdb" GOS_TEST_GOPROXY_MODE="tampered-zip" run_sumdb_gos "$case_dir" install 1.24.0
assert_status 4 "$status" "tampered zip install" "$output"
assert_contains "$output" "sumdb h1: mismatch" "tampered zip error message"
[ ! -e "${case_dir}/go" ] || fail "tampered zip must never activate GOS_INSTALL_DIR"
[ ! -e "${case_dir}/cache/go1.24.0.darwin-arm64.tar.gz" ] \
  || fail "failed sumdb install must not populate archive cache"

# On verify --json, tampered zip reports sumdb:failed and ok:false with exit 4
# and emits zero Error: lines on stderr.
case_dir="${test_root}/verify-tampered-zip"
run_sumdb_gos "$case_dir" install 1.24.0
assert_status 0 "$status" "install before verify tampered zip" "$output"
GOS_TEST_VERIFY="sumdb" GOS_TEST_GOPROXY_MODE="tampered-zip" \
  GOS_TEST_STDERR_FILE="${case_dir}/verify.err" \
  run_sumdb_gos "$case_dir" verify --json
assert_status 4 "$status" "verify --json tampered zip" "$output"
assert_contains "$output" '"sumdb":"failed","sumdb_error":"sumdb h1: mismatch' "verify --json reports sumdb failed with its reason"
assert_not_contains "$output" "sumdb_signature" "verify --json has no signature state when sumdb fails"
assert_contains "$output" '"ok":false}' "verify --json reports ok false"
assert_not_contains "$output" '"error"' "verify --json must emit report, not error document"
[ "$(printf '%s\n' "$output" | grep -c .)" -eq 1 ] \
  || fail "verify --json must emit exactly one line: ${output}"
! grep -q 'Error:' "${case_dir}/verify.err" \
  || fail "verify --json must not emit premature Error: lines on stderr: $(cat "${case_dir}/verify.err")"

# Text verify emits the summary and exactly one Error: line on sumdb failure.
GOS_TEST_VERIFY="sumdb" GOS_TEST_GOPROXY_MODE="tampered-zip" \
  run_sumdb_gos "$case_dir" verify
assert_status 4 "$status" "verify text tampered zip" "$output"
assert_contains "$output" "sumdb: FAILED." "verify text reports sumdb failed"
assert_contains "$output" "sumdb h1: mismatch" "verify text includes sumdb failure detail"
[ "$(printf '%s\n' "$output" | grep -c '^Error: ')" -eq 1 ] \
  || fail "verify text must emit exactly one Error: line: ${output}"
pass "tampered module zip fails with exit 4, never activates/caches, and keeps verify output clean"

# ---- 6. Valid h1: zip but 1 byte altered in tarball fails naming the file ---

case_dir="${test_root}/tarball-mismatch"
GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" install 1.24.1
assert_status 4 "$status" "tarball differs from sumdb zip" "$output"
assert_contains "$output" "src/hello.go" "tarball mismatch must name the differing file"
[ ! -e "${case_dir}/go" ] || fail "tarball mismatch must never activate GOS_INSTALL_DIR"
[ ! -e "${case_dir}/cache/go1.24.1.darwin-arm64.tar.gz" ] \
  || fail "tarball mismatch must not poison archive cache"

# Extra injected file under src/ in tarball fails fresh sumdb install without caching.
case_dir="${test_root}/tarball-extra-src"
GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" install 1.24.7
assert_status 4 "$status" "extra file under src/ during sumdb install" "$output"
assert_contains "$output" "src/injected.go" "extra file error must name the injected file"
[ ! -e "${case_dir}/go" ] || fail "injected extra file must never activate GOS_INSTALL_DIR"
[ ! -e "${case_dir}/cache/go1.24.7.darwin-arm64.tar.gz" ] \
  || fail "injected extra file must not poison archive cache"

# Missing mapped go.mod in installed tree fails verify under sumdb with one Error: line.
case_dir="${test_root}/missing-gomod"
run_sumdb_gos "$case_dir" install 1.24.0
assert_status 0 "$status" "install before missing go.mod test" "$output"
rm -f "${case_dir}/go/src/go.mod"
GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" verify
assert_status 4 "$status" "verify missing src/go.mod under sumdb" "$output"
assert_contains "$output" "src/go.mod" "missing mapped _go.mod must name src/go.mod"
[ "$(printf '%s\n' "$output" | grep -c '^Error: ')" -eq 1 ] \
  || fail "verify text with both missing file and sumdb failure must emit one Error: line: ${output}"

# Symlinked parent directory inside installed_go_dir fails closed under sumdb.
case_dir="${test_root}/symlink-parent-dir"
run_sumdb_gos "$case_dir" install 1.24.0
assert_status 0 "$status" "install before symlink parent dir test" "$output"
mv "${case_dir}/go/src" "${case_dir}/outside-src"
ln -s "${case_dir}/outside-src" "${case_dir}/go/src"
GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" verify
assert_status 4 "$status" "verify symlinked parent dir under sumdb" "$output"
assert_contains "$output" "unexpected symlink (src)" "symlinked parent dir must be reported"

# Files planted after install under bin/, src/, lib/ or pkg/tool/ fail verify,
# and --json names the reason; other pkg/ content (build caches) is ignored.
case_dir="${test_root}/verify-planted"
run_sumdb_gos "$case_dir" install 1.24.0
assert_status 0 "$status" "install before planted files test" "$output"
mkdir -p "${case_dir}/go/pkg/cache"
: >"${case_dir}/go/pkg/cache/entry"
GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" verify
assert_status 0 "$status" "verify ignores pkg/ caches under sumdb" "$output"
for planted in bin/evil src/os/zz_evil_linux.go lib/evil pkg/tool/darwin_arm64/evil; do
  mkdir -p "$(dirname "${case_dir}/go/${planted}")"
  : >"${case_dir}/go/${planted}"
  GOS_TEST_VERIFY="sumdb" GOS_TEST_STDERR_FILE="${case_dir}/verify.err" run_sumdb_gos "$case_dir" verify --json
  assert_status 4 "$status" "verify planted ${planted} under sumdb" "$output"
  assert_contains "$output" '"sumdb":"failed"' "planted ${planted} reports sumdb failed"
  assert_contains "$output" "unexpected file(s) not in golang.org/toolchain@v0.0.1-go1.24.0.darwin-arm64 (${planted})" "planted ${planted} reason in JSON"
  rm -f "${case_dir}/go/${planted}"
done
planted="${case_dir}/go/bin/evil"$'\033'"]0;pwn"$'\007'
: >"$planted"
GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" verify
assert_contains "$output" "(bin/evil?]0;pwn?)" "planted file name is printed without control bytes"
rm -f "$planted"
ln -s VERSION "$planted"
GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" verify
assert_contains "$output" "unexpected symlink (bin/evil?]0;pwn?)" "planted symlink name is printed without control bytes"
rm -f "$planted"
pass "valid h1: zip catches tarball tampering, injected src/ files, missing files, and symlinked parent dirs"

# ---- 7. Unreachable sumdb or goproxy fails closed with exit 4 ---------------

case_dir="${test_root}/sumdb-down"
GOS_TEST_VERIFY="sumdb" GOS_TEST_SUMDB_MODE="fail" \
  GOS_TEST_SUMDB_URL="https://sumdb.corp.example" \
  run_sumdb_gos "$case_dir" install 1.24.0
assert_status 4 "$status" "unreachable sumdb" "$output"
assert_contains "$output" "sumdb lookup failed" "unreachable sumdb message"
assert_contains "$output" "https://sumdb.corp.example" "unreachable sumdb shows the endpoint"
[ ! -e "${case_dir}/go" ] || fail "unreachable sumdb must not activate"

case_dir="${test_root}/goproxy-down"
GOS_TEST_VERIFY="sumdb" GOS_TEST_GOPROXY_MODE="fail" run_sumdb_gos "$case_dir" install 1.24.0
assert_status 4 "$status" "unreachable goproxy" "$output"
assert_contains "$output" "failed to download toolchain module zip" "unreachable goproxy message"
[ ! -e "${case_dir}/go" ] || fail "unreachable goproxy must not activate"
[ "$(cat "${case_dir}/urls-sleep.log" 2>&1)" = $'1\n2' ] || fail "three failed downloads must wait 1 s, then 2 s, and not after the last one"

case_dir="${test_root}/sumdb-oversized"
GOS_TEST_VERIFY="sumdb" GOS_TEST_SUMDB_MODE="oversized" run_sumdb_gos "$case_dir" install 1.24.0
assert_status 4 "$status" "oversized sumdb lookup" "$output"
assert_contains "$output" "sumdb lookup failed" "oversized sumdb lookup message"
[ ! -e "${case_dir}/go" ] || fail "oversized sumdb lookup must not activate"

# The server may send any amount with no length, so count what reaches the disk.
# The work dir is a drive path, which only cd can resolve, as on Git Bash.
drive_root="${test_root}/drive"
mkdir -p "$drive_root"
head -c 3000000 /dev/zero >"${fixtures_dir}/oversized.zip"
set +e
# shellcheck disable=SC2016
output="$(
  cd "$drive_root" && PATH="${fake_bin}:${original_path}" GOS_TEST_FIXTURES="$fixtures_dir" \
    GOS_TEST_URL_LOG="${drive_root}/urls.log" GOS_TEST_GOPROXY_MODE="oversized" \
    bash -c '
      . "$1"
      drive="$2"
      cd() { case "${!#}" in D:*) builtin cd "${drive}/resolved" ;; *) builtin cd "$@" ;; esac }
      mkdir() { case "${!#}" in D:*) command mkdir -p "${drive}/resolved" ;; *) command mkdir "$@" ;; esac }
      _GOS_TOOLCHAIN_ZIP_MAX_BYTES=1000
      _gos_verify_sumdb 1.24.0 darwin arm64 "$drive" "D:\a\_temp"
      exit "$GOS_EXIT_CODE"
    ' bash "$sourceable_script" "$drive_root" 2>&1
)"
status=$?
set -e
assert_status 4 "$status" "oversized module zip download" "$output"
assert_contains "$output" "exceeds 1000 bytes" "oversized module zip download message"
[ -f "${drive_root}/resolved/toolchain.zip" ] || fail "a drive-letter work dir must be resolved with cd: ${output}"
[ "$(wc -c <"${drive_root}/resolved/toolchain.zip")" -le 1001 ] \
  || fail "an oversized module zip must stop downloading at the cap"
pass "oversized lookups and module zips stop at the cap in a drive-letter work dir"

# The sumdb gate must run before --from-file executes the staged bin/go.
case_dir="${test_root}/from-file-sumdb-first"
mkdir -p "${case_dir}/evil/go/bin"
printf '#!/usr/bin/env bash\n: >"%s"\necho "go version go1.24.0 darwin/arm64"\n' "${case_dir}/ran-go" >"${case_dir}/evil/go/bin/go"
chmod +x "${case_dir}/evil/go/bin/go"
printf 'go1.24.0\n' >"${case_dir}/evil/go/VERSION"
tar -czf "${case_dir}/evil.tar.gz" -C "${case_dir}/evil" go
evil_sha="$(shasum -a 256 "${case_dir}/evil.tar.gz" | cut -d' ' -f1)"
GOS_TEST_VERIFY="sumdb" GOS_TEST_SUMDB_MODE="fail" \
  run_sumdb_gos "$case_dir" install 1.24.0 --from-file "${case_dir}/evil.tar.gz" --sha256 "$evil_sha"
assert_status 4 "$status" "--from-file with unreachable sumdb" "$output"
[ ! -e "${case_dir}/ran-go" ] || fail "--from-file must not run the staged go binary before sumdb verification"
[ ! -e "${case_dir}/go" ] || fail "--from-file with unreachable sumdb must not activate"

# Apple Silicon also accepts an amd64 archive, whose module is the amd64 one.
cp "${case_dir}/evil.tar.gz" "${case_dir}/go1.24.0.darwin-amd64.tar.gz"
GOS_TEST_VERIFY="sumdb" GOS_TEST_SUMDB_MODE="fail" \
  run_sumdb_gos "$case_dir" install 1.24.0 --from-file "${case_dir}/go1.24.0.darwin-amd64.tar.gz" --sha256 "$evil_sha"
assert_status 4 "$status" "--from-file amd64 with unreachable sumdb" "$output"
assert_contains "$(<"${case_dir}/urls.log")" "go1.24.0.darwin-amd64" "sumdb lookup must use the local archive's arch"

# Pre-1.21 Go versions fail closed with a clear message before hitting sumdb/goproxy.
case_dir="${test_root}/pre-121"
GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" install 1.20.14
assert_status 4 "$status" "pre-1.21 under GOS_VERIFY=sumdb" "$output"
assert_contains "$output" "requires Go 1.21 or newer" "pre-1.21 message"
! grep -q 'sum\.golang\.org\|proxy\.golang\.org' "${case_dir}/urls.log" \
  || fail "pre-1.21 must fail before querying sumdb or goproxy"
[ ! -e "${case_dir}/go" ] || fail "pre-1.21 must not activate"
[ ! -e "${case_dir}/cache/go1.20.14.darwin-arm64.tar.gz" ] \
  || fail "pre-1.21 sumdb failure must not populate archive cache"
pass "unreachable sumdb/goproxy and pre-1.21 toolchains abort fail-closed with exit 4"

# ---- 7b. The lookup must be signed and its record must be in the tree -------

lookup_mod="golang.org/toolchain@v0.0.1-go1.24.0.darwin-arm64"
not_signed="sumdb response for ${lookup_mod} is not a valid record signed by sum.golang.org"
not_included="sumdb record for ${lookup_mod} is not included in the signed tree"
no_proof="could not download the inclusion proof for ${lookup_mod} from"

assert_sumdb_rejected() {
  local name="$1" message="$2"
  assert_status 4 "$status" "$name" "$output"
  assert_contains "$output" "$message" "$name"
  assert_not_contains "$output" "erified (h1:" "$name must not be reported as verified"
  ! grep -q '\.zip$' "${case_dir}/urls.log" || fail "${name} must fail before the module zip download"
  [ ! -e "${case_dir}/go" ] || fail "${name} must not activate"
  [ ! -e "${case_dir}/cache/go1.24.0.darwin-arm64.tar.gz" ] || fail "${name} must not populate the archive cache"
}

while IFS='|' read -r lookup_case message; do
  case_dir="${test_root}/lookup-${lookup_case}"
  GOS_TEST_VERIFY="sumdb" GOS_TEST_SUMDB_MODE="case:${lookup_case}" run_sumdb_gos "$case_dir" install 1.24.0
  assert_sumdb_rejected "sumdb lookup ${lookup_case}" "$message"
done <<CASES
forged-hash|${not_included} (inclusion).
other-id|${not_included} (inclusion).
other-root|${not_signed} (signature).
other-size|${not_signed} (signature).
altered-signature|${not_signed} (signature).
other-key-forged-id|${not_signed} (signature).
invalid-then-valid|${not_signed} (signature).
high-s|${not_signed} (signature).
trailing-byte|${not_signed} (signature).
point-above-p|${not_signed} (point).
point-negative-zero|${not_signed} (point).
unknown-signature|${not_signed} (no known signature).
other-key|${not_signed} (no known signature).
other-name|${not_signed} (no known signature).
no-signature|${not_signed} (signatures).
cut-signatures|${not_signed} (signatures).
malformed-line|${not_signed} (signature line).
no-note|${not_signed} (note).
other-note|${not_signed} (note).
short-note|${not_signed} (note).
control-byte|${not_signed} (control character).
bad-utf8|${not_signed} (UnicodeDecodeError).
padded-id|${not_signed} (number).
padded-size|${not_signed} (number).
id-outside-tree|${not_signed} (record outside tree).
short-root|${not_signed} (root).
CASES
pass "lookups with an altered, foreign, missing, malformed or non-canonical signature fail with exit 4"

for lookup_case in extra-line repeated-signature deep-tree; do
  case_dir="${test_root}/lookup-${lookup_case}"
  GOS_TEST_VERIFY="sumdb" GOS_TEST_SUMDB_MODE="case:${lookup_case}" run_sumdb_gos "$case_dir" install 1.24.0
  assert_status 0 "$status" "sumdb lookup ${lookup_case}" "$output"
done
[ "$(sed -n 's|^https://sum.golang.org/tile/|tile/|p' "${case_dir}/urls.log")" = "$(cat "$deep_tiles")" ] \
  || fail "tiles of a deep tree: $(cat "${case_dir}/urls.log")"
pass "extra signed note lines, repeated signatures and deep trees are accepted, as Go does"

for sumdb_url in "" "https://sumdb.corp.example"; do
  while IFS='|' read -r tile_mode message; do
    case_dir="${test_root}/tile-${tile_mode}-${sumdb_url:+custom}"
    GOS_TEST_VERIFY="sumdb" GOS_TEST_SUMDB_URL="$sumdb_url" GOS_TEST_TILE_MODE="$tile_mode" \
      run_sumdb_gos "$case_dir" install 1.24.0
    assert_sumdb_rejected "${tile_mode} proof tile (${sumdb_url:-default URL})" "$message"
  done <<CASES
missing|${no_proof} ${sumdb_url:-https://sum.golang.org}.
short-full|${no_proof} ${sumdb_url:-https://sum.golang.org}.
oversized|${no_proof} ${sumdb_url:-https://sum.golang.org}.
short|${not_included} (tile size).
altered|${not_included} (inclusion).
CASES
done
case_dir="${test_root}/tile-full-only"
GOS_TEST_VERIFY="sumdb" GOS_TEST_TILE_MODE="full-only" run_sumdb_gos "$case_dir" install 1.24.0
assert_status 0 "$status" "partial tile replaced by its full tile" "$output"
grep -qx "https://sum.golang.org/tile/8/0/001" "${case_dir}/urls.log" \
  || fail "a missing partial tile must be read from the full one: $(cat "${case_dir}/urls.log")"
pass "missing, short, oversized or altered proof tiles fail with exit 4 on any URL"
case_dir="${test_root}/tile-cut"
GOS_TEST_VERIFY="sumdb" GOS_TEST_TILE_MODE="cut" run_sumdb_gos "$case_dir" install 1.24.0
assert_status 0 "$status" "proof tile connection cut twice" "$output"
[ "$(grep -c '/tile/8/0/001.p/44$' "${case_dir}/urls.log")" -eq 3 ] || fail "a cut proof tile must be fetched again"
[ "$(cat "${case_dir}/urls-sleep.log" 2>&1)" = $'1\n2' ] || fail "a proof tile must be fetched again after 1 s, then 2 s"
pass "a proof tile whose connection is cut is fetched again from the start"

# A response recorded from sum.golang.org (without its ML-DSA-44 signature),
# checked with the production key.
known_dir="${test_root}/known-answer"
mkdir -p "$known_dir"
cat >"${known_dir}/recorded" <<'LOOKUP'
49871717
golang.org/toolchain v0.0.1-go1.26.0.linux-amd64 h1:1p2G5COR51f8Q3EQ4HLJQDDL2ytLEqfL/yTawB0Jr8w=
golang.org/toolchain v0.0.1-go1.26.0.linux-amd64/go.mod h1:8wlg68NqwW7eMnI1aABk/C2pDYXj8mrMY4TyRfiLeS0=

go.sum database tree
74774998
/0QxR7I4JhZOnUJttoJPC3NFFZ0w1zy+rTfjp3xR7j0=

— sum.golang.org Az3grkYv27ZNgRhzZOf7NfWUIT0VAVX7bkOyoRMjousPMzcRMIv/i5J/lw20FTQCAWvVNle5dS6u8H8R5MoL8xrIigw=
LOOKUP
known_answer() {
  # shellcheck disable=SC2016
  bash -c '. "$1"; cd "$2" && _gos_sumdb_note_helper python3 tiles' bash "$production_lib" "$known_dir"
}
cp "${known_dir}/recorded" "${known_dir}/sumdb-lookup"
known_out="$(known_answer)" || fail "a real sum.golang.org response must verify: ${known_out}"
[ "$known_out" = "$(cat "$deep_tiles")"$'\n'"ok" ] || fail "tiles of a real response: ${known_out}"
sed 's/^74774998$/74774999/' "${known_dir}/recorded" >"${known_dir}/sumdb-lookup"
! known_out="$(known_answer)" || fail "an altered sum.golang.org response must not verify"
[ "$known_out" = "signature" ] || fail "altered sum.golang.org response reason: ${known_out}"
pass "the production key verifies a recorded sum.golang.org response"

# ---- 7c. Without a usable python3, gos says that the signature is unchecked -

if command -v jq >/dev/null 2>&1; then
  nopy_bin="${test_root}/nopy-bin"
  failpy_bin="${test_root}/failpy-bin"
  mkdir -p "$nopy_bin" "$failpy_bin"
  for cmd in bash sh cat cp mv rm mkdir mktemp find xargs awk sort uniq head tail grep sed tr cut tar gzip unzip jq shasum sha256sum base64 \
    wc date ln ls stat chmod chown touch sleep id hostname readlink dirname basename rmdir ps env perl sync df; do
    if p=$(command -v "$cmd" 2>/dev/null); then
      ln -sf "$p" "${nopy_bin}/${cmd}"
    fi
  done
  printf '#!/usr/bin/env bash\nexit 9\n' >"${failpy_bin}/python3"
  chmod +x "${failpy_bin}/python3"

  for python_case in "missing|${nopy_bin}" "failing|${failpy_bin}:${nopy_bin}"; do
    python_state="${python_case%%|*}"
    GOS_TEST_PATH_OVERRIDE="${fake_bin}:${python_case#*|}"
    case_dir="${test_root}/python-${python_state}"
    GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" install 1.24.0
    assert_status 0 "$status" "install with ${python_state} python3" "$output"
    assert_contains "$output" "The sumdb signature will not be checked (no usable python3)." "notice with ${python_state} python3"
    grep -Eq '^Sumdb verified \(h1:[^,]+, signature unchecked\)\.$' <<<"$output" \
      || fail "install with ${python_state} python3 must report signature unchecked: ${output}"
    ! grep -q '/tile/' "${case_dir}/urls.log" || fail "${python_state} python3 must not download proof tiles"
    GOS_TEST_VERIFY="sumdb" GOS_TEST_STDERR_FILE="${case_dir}/verify.err" run_sumdb_gos "$case_dir" verify --json
    assert_contains "$output" '"sumdb":"verified","sumdb_signature":"unchecked","ok":true}' "verify --json with ${python_state} python3"
    GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" verify
    assert_contains "$output" "sumdb signature: not checked (no usable python3)." "verify with ${python_state} python3"
    assert_not_contains "$output" "sumdb signature: verified" "verify with ${python_state} python3"
    GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" doctor --json
    assert_contains "$output" '"name":"verify-policy","status":"ok","message":"GOS_VERIFY is valid; the sumdb signature will not be checked' "doctor with ${python_state} python3"
    GOS_TEST_VERIFY="sumdb" GOS_TEST_SUMDB_URL="https://sumdb.corp.example" run_sumdb_gos "$case_dir" doctor --json
    assert_contains "$output" '"name":"verify-policy","status":"warn"' "doctor with ${python_state} python3 and a custom URL"
    GOS_TEST_VERIFY="sumdb" GOS_TEST_REQUIRE_SIGNATURE=1 run_sumdb_gos "$case_dir" doctor --json
    assert_contains "$output" '"name":"verify-policy","status":"problem"' "strict doctor with ${python_state} python3"
    assert_contains "$output" "xcode-select --install" "strict doctor hint with ${python_state} python3"
    GOS_TEST_VERIFY="sumdb" GOS_TEST_REQUIRE_SIGNATURE=1 GOS_TEST_STDERR_FILE="${case_dir}/strict.err" \
      run_sumdb_gos "$case_dir" verify --json
    assert_status 4 "$status" "strict verify with ${python_state} python3" "$output"
    assert_contains "$output" '"sumdb":"failed","sumdb_error":"GOS_REQUIRE_SUMDB_SIGNATURE=1 requires' "strict verify with ${python_state} python3"

    case_dir="${test_root}/python-${python_state}-custom"
    GOS_TEST_VERIFY="sumdb" GOS_TEST_SUMDB_URL="https://sumdb.corp.example" run_sumdb_gos "$case_dir" install 1.24.0
    assert_status 0 "$status" "custom URL with ${python_state} python3" "$output"
    assert_contains "$output" "Warning: the hash from https://sumdb.corp.example is not authenticated" "custom URL warning with ${python_state} python3"

    if [ "$python_state" = "missing" ]; then
      # Equivalent spellings of https://sum.golang.org stay ok without python3.
      case_dir="${test_root}/python-missing-public-norm"
      GOS_TEST_VERIFY="sumdb" GOS_TEST_SUMDB_URL="https://SUM.GOLANG.ORG.:0443/" run_sumdb_gos "$case_dir" doctor --json
      assert_contains "$output" '"name":"verify-policy","status":"ok","message":"GOS_VERIFY is valid; the sumdb signature will not be checked' "doctor treats normalized public endpoint as default"
      GOS_TEST_VERIFY="sumdb" GOS_TEST_SUMDB_URL="https://SUM.GOLANG.ORG.:0443/" run_sumdb_gos "$case_dir" install 1.24.0
      assert_status 0 "$status" "normalized public endpoint with missing python3" "$output"
      assert_contains "$output" "The sumdb signature will not be checked (no usable python3)." "normalized public endpoint uses default notice"
      assert_not_contains "$output" "is not authenticated" "normalized public endpoint does not warn as custom"
      ! grep -q ' netrc$' "${case_dir}/urls-netrc.log" \
        || fail "normalized public endpoint must not read netrc: $(cat "${case_dir}/urls-netrc.log")"

      # Non-default path or port on sum.golang.org still warns without python3,
      # while never reading ~/.netrc.
      for nondefault_url in "https://sum.golang.org/prefix" "https://sum.golang.org:8443"; do
        case_dir="${test_root}/python-missing-${nondefault_url##*/}"
        GOS_TEST_VERIFY="sumdb" GOS_TEST_SUMDB_URL="$nondefault_url" run_sumdb_gos "$case_dir" doctor --json
        assert_contains "$output" '"name":"verify-policy","status":"warn"' "doctor warns on non-default public endpoint (${nondefault_url})"
        GOS_TEST_VERIFY="sumdb" GOS_TEST_SUMDB_URL="$nondefault_url" run_sumdb_gos "$case_dir" install 1.24.0
        assert_status 0 "$status" "non-default public endpoint (${nondefault_url}) with missing python3" "$output"
        assert_contains "$output" "Warning: the hash from ${nondefault_url} is not authenticated" "non-default public endpoint warns (${nondefault_url})"
        ! grep -q ' netrc$' "${case_dir}/urls-netrc.log" \
          || fail "non-default public endpoint (${nondefault_url}) must not read netrc: $(cat "${case_dir}/urls-netrc.log")"
      done
    fi

    case_dir="${test_root}/python-${python_state}-strict"
    GOS_TEST_VERIFY="sumdb" GOS_TEST_REQUIRE_SIGNATURE=1 run_sumdb_gos "$case_dir" install 1.24.0
    assert_sumdb_rejected "strict mode with ${python_state} python3" "GOS_REQUIRE_SUMDB_SIGNATURE=1 requires a working python3"
    [ ! -s "${case_dir}/urls.log" ] || fail "strict mode must fail before any download"
  done
  unset GOS_TEST_PATH_OVERRIDE
  pass "without a usable python3 the signature is reported as unchecked, or fails in strict mode"

  # A version manager can answer differently in each directory. The one gos runs
  # in must neither provide the python3 nor hide the one that works elsewhere.
  dirpy_bin="${test_root}/dirpy-bin"
  project_dir="${test_root}/python-project"
  mkdir -p "$dirpy_bin" "$project_dir"
  : >"${project_dir}/python-pin"
  cat >"${dirpy_bin}/python3" <<FAKE_PYTHON
#!/usr/bin/env bash
if [ -e python-pin ]; then here=pinned; else here=broken; fi
[ "\$here" = "\$GOS_TEST_PYTHON" ] || exit 126
# The check itself must run the resolved interpreter, not this shim.
[ "\${2:-}" != "-" ] || exit 126
exec "$(command -v python3)" "\$@"
FAKE_PYTHON
  chmod +x "${dirpy_bin}/python3"
  GOS_TEST_PATH_OVERRIDE="${fake_bin}:${dirpy_bin}:${nopy_bin}"
  cd "$project_dir"
  # "pinned" works only in the project; "broken" works everywhere else.
  while IFS='|' read -r python_mode signature notice; do
    export GOS_TEST_PYTHON="$python_mode"
    case_dir="${test_root}/python-dir-${python_mode}"
    GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" install 1.24.0
    assert_status 0 "$status" "python3 ${python_mode} in the project" "$output"
    assert_contains "$output" "$notice" "python3 ${python_mode} in the project"
    GOS_TEST_VERIFY="sumdb" GOS_TEST_STDERR_FILE="${case_dir}/verify.err" run_sumdb_gos "$case_dir" verify --json
    assert_contains "$output" "\"sumdb_signature\":\"${signature}\"" "verify with python3 ${python_mode} in the project"
    GOS_TEST_VERIFY="sumdb" GOS_TEST_REQUIRE_SIGNATURE=1 run_sumdb_gos "$case_dir" doctor --json
    if [ "$signature" = "verified" ]; then
      assert_contains "$output" '"name":"verify-policy","status":"ok","message":"GOS_VERIFY is valid"' "doctor with python3 ${python_mode} in the project"
    else
      assert_contains "$output" '"name":"verify-policy","status":"problem"' "doctor with python3 ${python_mode} in the project"
    fi
  done <<'CASES'
pinned|unchecked|The sumdb signature will not be checked (no usable python3).
broken|verified|, signature verified).
CASES
  cd "$repo_root"
  unset GOS_TEST_PATH_OVERRIDE GOS_TEST_PYTHON
  pass "the current directory does not choose the python3 that checks the signature"

  # /usr/bin/python3 on macOS is a shim until the developer tools are installed.
  if [ -x /usr/bin/python3 ]; then
    shim_bin="${test_root}/shim-bin"
    mkdir -p "$shim_bin"
    printf '#!/usr/bin/env bash\nexit 2\n' >"${shim_bin}/xcode-select"
    chmod +x "${shim_bin}/xcode-select"
    ln -s "$(command -v jq)" "${shim_bin}/jq"
    case_dir="${test_root}/python-shim"
    GOS_TEST_VERIFY="sumdb" GOS_TEST_PATH_OVERRIDE="${shim_bin}:${fake_bin}:/usr/bin:/bin" run_sumdb_gos "$case_dir" install 1.24.0
    assert_status 0 "$status" "macOS python3 shim" "$output"
    assert_contains "$output" "The sumdb signature will not be checked" "macOS python3 shim notice"
    pass "the macOS python3 shim is not run without the developer tools"
  else
    skip_assertion "the macOS shim check needs /usr/bin/python3"
  fi
else
  skip_assertion "the checks without python3 need jq to parse the feed"
fi

# Once the probe passes, a python3 that stops working is a failure. Exit status
# 0 is not enough either: the helper must print its exact result.
real_python="$(command -v python3)"
brokenpy_bin="${test_root}/brokenpy-bin"
mkdir -p "$brokenpy_bin"
cat >"${brokenpy_bin}/python3" <<FAKE_PYTHON
#!/usr/bin/env bash
case "\${3:-}" in *sys.executable*) exec echo "\$0" ;; esac
if [ "\${2:-}" = "-" ]; then
  case "\${GOS_TEST_PYTHON}:\$3" in
    crash:tiles | crash-check:check) exit 137 ;;
    silent:tiles | silent-check:check) exit 0 ;;
    crlf:*)
      set -o pipefail
      "${real_python}" "\$@" | sed "s/\\\$/\$(printf '\\r')/"
      exit
      ;;
  esac
fi
exec "${real_python}" "\$@"
FAKE_PYTHON
chmod +x "${brokenpy_bin}/python3"
python_failed="python3 (${brokenpy_bin}/python3) failed while checking the sumdb signature for ${lookup_mod}."
while IFS='|' read -r python_mode message; do
  case_dir="${test_root}/python-${python_mode}"
  GOS_TEST_PYTHON="$python_mode" GOS_TEST_VERIFY="sumdb" \
    GOS_TEST_PATH_OVERRIDE="${fake_bin}:${brokenpy_bin}:${original_path}" run_sumdb_gos "$case_dir" install 1.24.0
  if [ -z "$message" ]; then
    assert_status 0 "$status" "python3 that prints CRLF" "$output"
    GOS_TEST_PYTHON="$python_mode" GOS_TEST_VERIFY="sumdb" \
      GOS_TEST_PATH_OVERRIDE="${fake_bin}:${brokenpy_bin}:${original_path}" run_sumdb_gos "$case_dir" verify
    assert_contains "$output" "sumdb signature: verified." "python3 that prints CRLF"
  else
    assert_sumdb_rejected "python3 mode ${python_mode}" "$message"
    assert_not_contains "$output" "not a valid record" "python3 mode ${python_mode} must not blame the server"
  fi
done <<CASES
crash|${python_failed}
silent|${python_failed}
crash-check|${python_failed}
silent-check|${python_failed}
crlf|
CASES
pass "a python3 that fails or prints nothing during the check fails with exit 4"

# Python on Windows writes text to a pipe in the ANSI code page, and its path
# has to be converted for Git Bash.
winpy_bin="${test_root}/winpy-bin"
mkdir -p "${winpy_bin}/José"
cat >"${winpy_bin}/python3" <<'FAKE_PYTHON'
#!/usr/bin/env bash
case "${3:-}" in *sys.executable*) ;; *) exit 9 ;; esac
exec "$GOS_TEST_REAL_PYTHON" -I -c '
import sys
sys.executable = sys.argv[2]
sys.stdout.reconfigure(encoding="cp1252")
exec(sys.argv[1])' "$3" 'C:\Users\José\python.exe'
FAKE_PYTHON
cat >"${winpy_bin}/cygpath" <<'FAKE_CYGPATH'
#!/usr/bin/env bash
[ "$1 $2" = '-u C:\Users\José\python.exe' ] || exit 1
printf '%s\n' "${0%/*}/José/python.exe"
FAKE_CYGPATH
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\nexec "$GOS_TEST_REAL_PYTHON" "$@"\n' >"${winpy_bin}/José/python.exe"
chmod +x "${winpy_bin}/python3" "${winpy_bin}/cygpath" "${winpy_bin}/José/python.exe"
status=0
# shellcheck disable=SC2016
output="$(PATH="${winpy_bin}:${fake_bin}:${original_path}" GOS_TEST_REAL_PYTHON="$real_python" \
  bash -c '. "$1"; _gos_sumdb_python' bash "$sourceable_script" 2>&1)" || status=$?
assert_status 0 "$status" "python3 in a non-ASCII Windows path" "$output"
[ "$output" = "${winpy_bin}/José/python.exe" ] || fail "python3 in a non-ASCII Windows path: ${output}"
pass "a python3 in a non-ASCII Windows path is found and converted for Git Bash"

case_dir="${test_root}/invalid-strict"
GOS_TEST_VERIFY="sumdb" GOS_TEST_REQUIRE_SIGNATURE="yes" run_sumdb_gos "$case_dir" install 1.24.0
assert_status 2 "$status" "invalid GOS_REQUIRE_SUMDB_SIGNATURE" "$output"
assert_contains "$output" "GOS_REQUIRE_SUMDB_SIGNATURE='yes' must be unset, '0', or '1'" "invalid GOS_REQUIRE_SUMDB_SIGNATURE message"
[ ! -s "${case_dir}/urls.log" ] || fail "invalid GOS_REQUIRE_SUMDB_SIGNATURE must fail before network access"
GOS_TEST_REQUIRE_SIGNATURE=1 run_sumdb_gos "$case_dir" install 1.24.0
assert_status 2 "$status" "GOS_REQUIRE_SUMDB_SIGNATURE without GOS_VERIFY" "$output"
assert_contains "$output" "has no effect without GOS_VERIFY=sumdb" "GOS_REQUIRE_SUMDB_SIGNATURE without GOS_VERIFY message"
[ ! -s "${case_dir}/urls.log" ] || fail "GOS_REQUIRE_SUMDB_SIGNATURE without GOS_VERIFY must fail before network access"
GOS_TEST_REQUIRE_SIGNATURE=0 run_sumdb_gos "$case_dir" install 1.24.0
assert_status 0 "$status" "GOS_REQUIRE_SUMDB_SIGNATURE=0 without GOS_VERIFY" "$output"
pass "GOS_REQUIRE_SUMDB_SIGNATURE is validated before any download"

# ---- 8. Malicious module zips (duplicate, zip-slip, symlink) fail closed ----

case_dir="${test_root}/malicious-dup"
GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" install 1.24.2
assert_status 4 "$status" "duplicate zip entry" "$output"
assert_contains "$output" "duplicate entry" "duplicate zip entry message"
[ ! -e "${case_dir}/go" ] || fail "duplicate zip entry must not activate"

case_dir="${test_root}/malicious-traversal"
GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" install 1.24.3
assert_status 4 "$status" "zip traversal entry" "$output"
assert_contains "$output" "unsafe or unexpected path" "zip traversal message"
[ ! -e "${case_dir}/go" ] || fail "zip traversal must not activate"

case_dir="${test_root}/malicious-symlink"
GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" install 1.24.4
assert_status 4 "$status" "zip symlink entry" "$output"
assert_contains "$output" "symlink" "zip symlink message"
[ ! -e "${case_dir}/go" ] || fail "zip symlink must not activate"

case_dir="${test_root}/malicious-double-slash"
GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" install 1.24.5
assert_status 4 "$status" "zip double-slash entry" "$output"
assert_contains "$output" "unsafe or unexpected path" "zip double-slash message"
[ ! -e "${case_dir}/go" ] || fail "zip double-slash must not activate"

case_dir="${test_root}/malicious-dot-segment"
GOS_TEST_VERIFY="sumdb" run_sumdb_gos "$case_dir" install 1.24.6
assert_status 4 "$status" "zip dot-segment entry" "$output"
assert_contains "$output" "unsafe or unexpected path" "zip dot-segment message"
[ ! -e "${case_dir}/go" ] || fail "zip dot-segment must not activate"
pass "malicious module zips (duplicate, traversal, symlink, //, /./) fail closed with exit 4"

# Case-only duplicates collide on case-insensitive filesystems (and make unzip
# prompt), and entry names must not reach the terminal with control bytes.
entries_dir="${test_root}/entries"
mkdir -p "$entries_dir"
printf 'root/VERSION\nroot/version\n' >"${entries_dir}/case-dup"
printf 'root/ok\n../x\033]0;pwn\007\n' >"${entries_dir}/ctrl-unsafe"
printf 'root/a\033[31m\nroot/a\033[31m\n' >"${entries_dir}/ctrl-dup"
for entries_case in case-dup ctrl-unsafe ctrl-dup; do
  set +e
  entries_err="$(
    bash -c '
      . "$1"
      _gos_inspect_archive_entries_file label "$2" root
    ' bash "$sourceable_script" "${entries_dir}/${entries_case}" 2>&1
  )"
  entries_rc=$?
  set -e
  [ "$entries_rc" -ne 0 ] || fail "zip entries ${entries_case} must be rejected"
  case "$entries_err" in
    *$'\033'* | *$'\007'*) fail "zip entries ${entries_case} error must not echo control bytes" ;;
  esac
done
assert_contains "$(printf '%s' "$entries_err")" "duplicate entry" "control-byte duplicate entry message"
pass "case-only duplicate zip entries are rejected and entry names are sanitized"

# Module zips are capped like Go's MaxZipFile, before any byte is extracted.
# lying.zip declares 10 bytes; tarball.zip is a tar.gz, which every tar reads.
python3 - "$test_root" <<'PY'
import io, struct, sys, tarfile, zipfile
root = sys.argv[1]
data = b"\0" * 4096
with zipfile.ZipFile(root + "/big.zip", "w", compression=zipfile.ZIP_DEFLATED) as zf:
    zf.writestr("root/big", data)
with open(root + "/big.zip", "rb") as f:
    raw = bytearray(f.read())
central = raw.index(b"PK\x01\x02")
raw[22:26] = raw[central + 24:central + 28] = struct.pack("<I", 10)
with open(root + "/lying.zip", "wb") as f:
    f.write(raw)
with tarfile.open(root + "/tarball.zip", "w:gz") as tf:
    info = tarfile.TarInfo("root/big")
    info.size, info.mode, info.uname, info.gname = len(data), 0o644, "root", "root"
    tf.addfile(info, io.BytesIO(data))
PY
run_zip_cap() {
  zip_stage="${test_root}/cap-$1-$2-$3"
  mkdir -p "$zip_stage"
  set +e
  zip_err="$(
    bash -c '
      . "$1"
      _GOS_TOOLCHAIN_ZIP_MAX_BYTES="$4"
      if [ "$3" = "tar" ]; then unzip() { return 9; }; fi
      _gos_extract_zip "$2" "$5" "$5.entries" "$5.verbose" archive.zip root
    ' bash "$sourceable_script" "${test_root}/$2.zip" "$1" "$3" "$zip_stage" 2>&1
  )"
  zip_rc=$?
  set -e
}
for zip_case in "unzip big 1024" "unzip big 16" "unzip lying 1024" "tar big 1024" "tar tarball 1024"; do
  # shellcheck disable=SC2086
  run_zip_cap $zip_case
  zip_expected="exceeds"
  # GNU tar cannot read zip, so it must refuse the archive with a message instead.
  if [ "$zip_case" = "tar big 1024" ] && ! tar -tf "${test_root}/big.zip" >/dev/null 2>&1; then
    zip_expected="failed to list zip archive entries"
  fi
  [ "$zip_rc" -ne 0 ] || fail "oversized module zip (${zip_case}) must be rejected"
  assert_contains "$zip_err" "$zip_expected" "oversized module zip (${zip_case}) message"
  [ -z "$(ls -A "$zip_stage")" ] || fail "oversized module zip (${zip_case}) must not be extracted"
done
for zip_case in "unzip big 4096" "tar tarball 4096"; do
  # shellcheck disable=SC2086
  run_zip_cap $zip_case
  assert_status 0 "$zip_rc" "module zip at the cap (${zip_case})" "$zip_err"
  [ -f "${zip_stage}/root/big" ] || fail "module zip at the cap (${zip_case}) must be extracted"
done
pass "oversized module zips are rejected before extraction"

# BSD unzip lists names with -Z1 but rejects a plain -Z; bsdtar must take over.
bsdunzip_bin="${test_root}/bsdunzip-bin"
mkdir -p "$bsdunzip_bin"
cat >"${bsdunzip_bin}/unzip" <<FAKE_UNZIP
#!/usr/bin/env bash
[ "\${1:-}" != "-Z" ] || { echo "Zipinfo mode needs additional options" >&2; exit 1; }
exec "$(command -v unzip)" "\$@"
FAKE_UNZIP
chmod +x "${bsdunzip_bin}/unzip"
case_dir="${test_root}/bsd-unzip"
GOS_TEST_VERIFY="sumdb" GOS_TEST_PATH_OVERRIDE="${fake_bin}:${bsdunzip_bin}:${original_path}" \
  run_sumdb_gos "$case_dir" install 1.24.0
if tar -tf "${test_root}/big.zip" >/dev/null 2>&1; then
  assert_status 0 "$status" "BSD unzip falls back to bsdtar" "$output"
else
  assert_status 4 "$status" "BSD unzip without bsdtar" "$output"
  assert_contains "$output" "tried unzip, tar" "BSD unzip without bsdtar message"
  [ ! -e "${case_dir}/go" ] || fail "BSD unzip without bsdtar must not activate"
fi
pass "BSD unzip without a long listing hands over to tar"

# unzip and bsdtar ask for a password on /dev/tty, so run them under a terminal.
python3 - "$sourceable_script" "$test_root" <<'PY'
import base64, os, pty, select, signal, sys, time
lib, root = sys.argv[1:]
archive = root + "/encrypted.zip"
with open(archive, "wb") as f:
    f.write(base64.b64decode(
        "UEsDBAoACQAAAAuEjl2sKpPYDgAAAAIAAAAGAAAAcm9vdC9h1pnSoM9rmgOn+Ij/UGlQSwcIrCqT2A4AAAACAAAA"
        "UEsBAh4DCgAJAAAAC4SOXawqk9gOAAAAAgAAAAYAAAAAAAAAAQAAAKSBAAAAAHJvb3QvYVBLBQYAAAAAAQABADQA"
        "AABCAAAAAAA="))
code = """. "$1"; mkdir "$3"
if [ "$4" = tar ]; then unzip() { return 9; }; fi
if [ "$5" = go ]; then _gos_inspect_archive_entries_file() { :; }; fi
_gos_extract_zip "$2" "$3" "$3.entries" "$3.verbose" archive.zip "$5"
"""
for tool in ("unzip", "tar"):
    for kind in ("root", "go"):
        stage = "%s/encrypted-%s-%s" % (root, tool, kind)
        pid, fd = pty.fork()
        if pid == 0:
            os.execvp("bash", ["bash", "-c", code, "bash", lib, archive, stage, tool, kind])
        deadline, status = time.time() + 20, None
        while status is None and time.time() < deadline:
            if select.select([fd], [], [], 0.1)[0]:
                try:
                    os.read(fd, 4096)
                except OSError:
                    pass
            done, rc = os.waitpid(pid, os.WNOHANG)
            if done:
                status = rc
        if status is None:
            os.kill(pid, signal.SIGKILL)
            sys.exit("not ok - %s (%s) waits for a password on an encrypted zip" % (tool, kind))
        os.close(fd)
        if status == 0:
            sys.exit("not ok - %s (%s) accepted an encrypted zip" % (tool, kind))
PY
pass "encrypted zip entries fail instead of prompting for a password"

# ---- 9. Missing base64 tool fails closed with exit 4 before downloading -----

nob64_bin="${test_root}/nob64-bin"
mkdir -p "$nob64_bin"
for cmd in bash sh cat cp mv rm mkdir mktemp find xargs awk sort uniq head grep sed tr cut tar gzip unzip jq shasum sha256sum; do
  if p=$(command -v "$cmd" 2>/dev/null); then
    ln -sf "$p" "${nob64_bin}/${cmd}"
  fi
done
case_dir="${test_root}/missing-base64"
GOS_TEST_VERIFY="sumdb" GOS_TEST_PATH_OVERRIDE="${fake_bin}:${nob64_bin}" run_sumdb_gos "$case_dir" install 1.24.0
assert_status 4 "$status" "missing base64 tool" "$output"
assert_contains "$output" "requires base64, openssl, or python3" "missing base64 message"
! grep -q 'sum\.golang\.org\|proxy\.golang\.org' "${case_dir}/urls.log" \
  || fail "missing base64 tool must fail before downloading sumdb/goproxy assets"
[ ! -e "${case_dir}/go" ] || fail "missing base64 tool must not activate"
pass "missing base64 encoder fails closed with exit 4 before sumdb downloads"

# GNU tar cannot read zip: without unzip, fail before the module zip download.
gnutar_bin="${test_root}/gnutar-bin"
mkdir -p "$gnutar_bin"
for cmd in "${nob64_bin}"/*; do
  case "${cmd##*/}" in unzip | tar) ;; *) ln -sf "$cmd" "${gnutar_bin}/${cmd##*/}" ;; esac
done
ln -sf "$(command -v base64)" "${gnutar_bin}/base64"
real_tar="$(command -v tar)"
cat >"${gnutar_bin}/tar" <<FAKE_TAR
#!/usr/bin/env bash
[ "\${1:-}" != "--version" ] || { echo "tar (GNU tar) 1.35"; exit 0; }
case " \$* " in *.zip\ *) echo "tar: This does not look like a tar archive" >&2; exit 2 ;; esac
exec "${real_tar}" "\$@"
FAKE_TAR
chmod +x "${gnutar_bin}/tar"
case_dir="${test_root}/gnu-tar-only"
GOS_TEST_VERIFY="sumdb" GOS_TEST_PATH_OVERRIDE="${fake_bin}:${gnutar_bin}" run_sumdb_gos "$case_dir" install 1.24.0
assert_status 4 "$status" "GNU tar without unzip" "$output"
assert_contains "$output" "requires unzip" "GNU tar without unzip message"
! grep -q 'proxy\.golang\.org' "${case_dir}/urls.log" \
  || fail "GNU tar without unzip must fail before downloading the module zip"
pass "zip tool precheck rejects GNU tar before sumdb downloads"

# A relative TMPDIR must not break hashing after cd into the tree. GNU mktemp
# returns a relative path for it; BSD mktemp ignores it, so emulate GNU.
reltmp_bin="${test_root}/reltmp-bin"
mkdir -p "$reltmp_bin" "${test_root}/reltmp"
real_mktemp="$(command -v mktemp)"
cat >"${reltmp_bin}/mktemp" <<FAKE_MKTEMP
#!/usr/bin/env bash
if [ "\$*" = "-d" ]; then
  d="reltmp/tmp.\$\$.\${RANDOM}"
  mkdir "\$d" && printf '%s\n' "\$d"
else
  exec "${real_mktemp}" "\$@"
fi
FAKE_MKTEMP
chmod +x "${reltmp_bin}/mktemp"
case_dir="${test_root}/relative-tmpdir"
cd "$test_root"
GOS_TEST_VERIFY="sumdb" GOS_TEST_PATH_OVERRIDE="${fake_bin}:${reltmp_bin}:${original_path}" \
  run_sumdb_gos "$case_dir" install 1.24.0
cd "$repo_root"
assert_status 0 "$status" "sumdb install with relative TMPDIR" "$output"
pass "sumdb verification works with a relative TMPDIR"

[ ! -e "${test_root}/ambient" ] || fail "the suite must not write to the caller's GOS_VERSIONS_DIR or GOS_HOME"
pass "the suite ignores the caller's side-by-side directories"

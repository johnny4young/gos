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

# Fixtures are signed with test seeds, so the scripts under test trust their
# keys. Only the known-answer test uses the production keys.
production_lib="${test_root}/gos-production-lib.sh"
sed '$d' "$script" >"$production_lib"
test_sumdb_key="sum.golang.org+1164c9b7+AYqI4910CfGV/VLbLTy6XXLKZwm/HZQSG/N0iAG0D29c"
signer_dir="${test_root}/signer"
mkdir -p "$signer_dir"
cat >"${signer_dir}/mldsa_signer.py" <<'MLDSA_SIGNER_PY'
import base64
import hashlib

Q = 8380417
K, L, D, ETA, TAU, BETA = 4, 4, 13, 2, 39, 78
GAMMA1, GAMMA2, OMEGA = 1 << 17, (Q - 1) // 88, 80
INV256 = pow(256, Q - 2, Q)

# Direct inverse NTT basis and Kronecker-substitution polynomial multiplication
# in Z_q[X]/(X^256 + 1), sharing no NTT/INTT code with the verifier in gos.sh.
_ZETA_POW = [1] * 512
for _i in range(1, 512):
    _ZETA_POW[_i] = (_ZETA_POW[_i - 1] * 1753) % Q
_EXPS = [(2 * int(f"{i:08b}"[::-1], 2) + 1) for i in range(256)]
_BITS = 64
_MASK = (1 << _BITS) - 1


def _direct_intt(f_hat):
    out = [0] * 256
    for j in range(256):
        acc = 0
        for i in range(256):
            acc += f_hat[i] * _ZETA_POW[(-j * _EXPS[i]) & 511]
        out[j] = (acc % Q) * INV256 % Q
    return out


def _poly_mul(a, b):
    pa = 0
    pb = 0
    for i in range(255, -1, -1):
        pa = (pa << _BITS) | (a[i] % Q)
        pb = (pb << _BITS) | (b[i] % Q)
    prod = pa * pb
    res = [0] * 256
    for i in range(256):
        lo = (prod >> (_BITS * i)) & _MASK
        hi = (prod >> (_BITS * (i + 256))) & _MASK
        res[i] = (lo - hi) % Q
    return res


def _poly_add(a, b):
    return [(x + y) % Q for x, y in zip(a, b)]


def _poly_sub(a, b):
    return [(x - y) % Q for x, y in zip(a, b)]


def _center(x):
    x %= Q
    return x - Q if x > Q // 2 else x


def _inf_norm(vec):
    return max(abs(_center(c)) for poly in vec for c in poly)


def _expand_a_coeff(rho):
    mat = []
    for r in range(K):
        row = []
        for s in range(L):
            xof = hashlib.shake_128(rho + bytes([s, r]))
            buf_len = 1024
            buf = xof.digest(buf_len)
            poly = []
            pos = 0
            while len(poly) < 256:
                if pos + 3 > buf_len:
                    buf_len *= 2
                    buf = xof.digest(buf_len)
                v = buf[pos] | (buf[pos + 1] << 8) | ((buf[pos + 2] & 0x7F) << 16)
                pos += 3
                if v < Q:
                    poly.append(v)
            row.append(_direct_intt(poly))
        mat.append(row)
    return mat


def _expand_s(rho_prime):
    polys = []
    for nonce in range(L + K):
        xof = hashlib.shake_256(rho_prime + nonce.to_bytes(2, "little"))
        buf_len = 256
        buf = xof.digest(buf_len)
        poly = []
        pos = 0
        while len(poly) < 256:
            if pos >= buf_len:
                buf_len *= 2
                buf = xof.digest(buf_len)
            b = buf[pos]
            pos += 1
            for nib in (b & 0x0F, b >> 4):
                if nib < 15 and len(poly) < 256:
                    poly.append((ETA - (nib % 5)) % Q)
        polys.append(poly)
    return polys[:L], polys[L:]


def _power2round(poly):
    r1, r0 = [], []
    half = 1 << (D - 1)
    mod = 1 << D
    for x in poly:
        x %= Q
        lo = x & (mod - 1)
        if lo > half:
            lo -= mod
        r1.append((x - lo) >> D)
        r0.append(lo % Q)
    return r1, r0


def _decompose_coeff(r):
    rp = r % Q
    r0 = rp % (2 * GAMMA2)
    if r0 > GAMMA2:
        r0 -= 2 * GAMMA2
    if rp - r0 == Q - 1:
        return 0, r0 - 1
    return (rp - r0) // (2 * GAMMA2), r0


def _make_hint_coeff(z, r):
    r1, _ = _decompose_coeff(r)
    v1, _ = _decompose_coeff(r + z)
    return 1 if r1 != v1 else 0


def _pack_t1(t1):
    out = bytearray()
    for poly in t1:
        for i in range(0, 256, 4):
            a, b, c, d = poly[i], poly[i + 1], poly[i + 2], poly[i + 3]
            out.append(a & 0xFF)
            out.append(((a >> 8) | (b << 2)) & 0xFF)
            out.append(((b >> 6) | (c << 4)) & 0xFF)
            out.append(((c >> 4) | (d << 6)) & 0xFF)
            out.append((d >> 2) & 0xFF)
    return bytes(out)


def _pack_w1(w1):
    out = bytearray()
    for poly in w1:
        for i in range(0, 256, 4):
            a, b, c, d = poly[i], poly[i + 1], poly[i + 2], poly[i + 3]
            out.append(a | ((b & 0x03) << 6))
            out.append((b >> 2) | ((c & 0x0F) << 4))
            out.append((c >> 4) | (d << 2))
    return bytes(out)


def _pack_z(z):
    out = bytearray()
    for poly in z:
        vals = [GAMMA1 - _center(x) for x in poly]
        for i in range(0, 256, 4):
            a, b, c, d = vals[i], vals[i + 1], vals[i + 2], vals[i + 3]
            out.append(a & 0xFF)
            out.append((a >> 8) & 0xFF)
            out.append(((a >> 16) | ((b & 0x3F) << 2)) & 0xFF)
            out.append((b >> 6) & 0xFF)
            out.append(((b >> 14) | ((c & 0x0F) << 4)) & 0xFF)
            out.append((c >> 4) & 0xFF)
            out.append(((c >> 12) | ((d & 0x03) << 6)) & 0xFF)
            out.append((d >> 2) & 0xFF)
            out.append((d >> 10) & 0xFF)
    return bytes(out)


def _pack_hints(h):
    out = bytearray(OMEGA + K)
    idx = 0
    for i in range(K):
        for j in range(256):
            if h[i][j]:
                out[idx] = j
                idx += 1
        out[OMEGA + i] = idx
    return bytes(out)


def _expand_mask(rho_pp, kappa):
    vec = []
    for r in range(L):
        buf = hashlib.shake_256(rho_pp + (kappa + r).to_bytes(2, "little")).digest(576)
        poly = []
        off = 0
        for _ in range(64):
            b0, b1, b2, b3, b4, b5, b6, b7, b8 = buf[off : off + 9]
            off += 9
            vals = (
                b0 | (b1 << 8) | ((b2 & 0x03) << 16),
                (b2 >> 2) | (b3 << 6) | ((b4 & 0x0F) << 14),
                (b4 >> 4) | (b5 << 4) | ((b6 & 0x3F) << 12),
                (b6 >> 6) | (b7 << 2) | (b8 << 10),
            )
            for v in vals:
                poly.append((GAMMA1 - v) % Q)
        vec.append(poly)
    return vec


def _sample_in_ball(c_tilde):
    xof = hashlib.shake_256(c_tilde)
    buf_len = 256
    buf = xof.digest(buf_len)
    signs = int.from_bytes(buf[:8], "little")
    c = [0] * 256
    pos = 8
    for i in range(256 - TAU, 256):
        while True:
            if pos >= buf_len:
                buf_len *= 2
                buf = xof.digest(buf_len)
            j = buf[pos]
            pos += 1
            if j <= i:
                break
        c[i] = c[j]
        c[j] = Q - 1 if (signs & 1) else 1
        signs >>= 1
    return c


class MLDSA44Key:
    def __init__(self, seed, name="sum.golang.org"):
        self.name = name
        h = hashlib.shake_256(seed + bytes([K, L])).digest(128)
        self.rho, rho_prime, self.k_key = h[:32], h[32:96], h[96:128]
        self.a_mat = _expand_a_coeff(self.rho)
        self.s1, self.s2 = _expand_s(rho_prime)
        t = []
        for r in range(K):
            acc = list(self.s2[r])
            for s in range(L):
                acc = _poly_add(acc, _poly_mul(self.a_mat[r][s], self.s1[s]))
            t.append(acc)
        self.t1, self.t0 = [], []
        for poly in t:
            r1, r0 = _power2round(poly)
            self.t1.append(r1)
            self.t0.append(r0)
        self.pub = self.rho + _pack_t1(self.t1)
        self.tr = hashlib.shake_256(self.pub).digest(64)
        self.id = hashlib.sha256(name.encode("utf-8") + b"\n\x06" + self.pub).digest()[:4]
        self.verifier = f"{name}+{self.id.hex()}+{base64.b64encode(bytes([6]) + self.pub).decode()}"

    def sign(self, msg, skip_z_bound=False):
        mu = hashlib.shake_256(self.tr + b"\x00\x00" + msg).digest(64)
        rho_pp = hashlib.shake_256(self.k_key + b"\x00" * 32 + mu).digest(64)
        kappa = 0
        while True:
            y = _expand_mask(rho_pp, kappa)
            kappa += L
            w = []
            for r in range(K):
                acc = [0] * 256
                for s in range(L):
                    acc = _poly_add(acc, _poly_mul(self.a_mat[r][s], y[s]))
                w.append(acc)
            w1 = [[_decompose_coeff(x)[0] for x in poly] for poly in w]
            c_tilde = hashlib.shake_256(mu + _pack_w1(w1)).digest(32)
            c = _sample_in_ball(c_tilde)
            z = [_poly_add(y[s], _poly_mul(c, self.s1[s])) for s in range(L)]
            z_centered = [[_center(x) for x in poly] for poly in z]
            z_max = max(abs(x) for poly in z_centered for x in poly)
            z_min = min(x for poly in z_centered for x in poly)
            if skip_z_bound:
                if not (GAMMA1 - BETA <= z_max <= GAMMA1 and z_min >= -GAMMA1 + 1):
                    continue
            else:
                if z_max >= GAMMA1 - BETA:
                    continue
            w_cs2 = [_poly_sub(w[r], _poly_mul(c, self.s2[r])) for r in range(K)]
            r0_max = max(abs(_decompose_coeff(x)[1]) for poly in w_cs2 for x in poly)
            if r0_max >= GAMMA2 - BETA:
                continue
            ct0 = [_poly_mul(c, self.t0[r]) for r in range(K)]
            if _inf_norm(ct0) >= GAMMA2:
                continue
            h = []
            h_count = 0
            for r in range(K):
                hr = [
                    _make_hint_coeff((-ct0[r][j]) % Q, (w_cs2[r][j] + ct0[r][j]) % Q)
                    for j in range(256)
                ]
                h_count += sum(hr)
                h.append(hr)
            if h_count > OMEGA:
                continue
            return c_tilde + _pack_z(z) + _pack_hints(h)

    def sign_subtree(self, origin, size, root, ts=1770000000, skip_z_bound=False):
        name_b = self.name.encode("utf-8")
        msg = (
            b"subtree/v1\n\x00"
            + bytes([len(name_b)])
            + name_b
            + ts.to_bytes(8, "big")
            + bytes([len(origin)])
            + origin
            + (0).to_bytes(8, "big")
            + size.to_bytes(8, "big")
            + root
        )
        return ts.to_bytes(8, "big") + self.sign(msg, skip_z_bound=skip_z_bound)
MLDSA_SIGNER_PY
script="${test_root}/gos.sh"
test_sumdb_mldsa_key="$(
  python3 - "$signer_dir" "${repo_root}/gos.sh" "$script" "$test_sumdb_key" <<'PY'
import re
import sys

sys.path.insert(0, sys.argv[1])
from mldsa_signer import MLDSA44Key

mldsa_key = MLDSA44Key(b"\x01" * 32)
assert mldsa_key.id.hex() == "6707c34d", mldsa_key.id.hex()
with open(sys.argv[2], "r", encoding="utf-8") as fh:
    src = fh.read()
src, n1 = re.subn(r"^_GOS_SUMDB_KEY=.*$", f"_GOS_SUMDB_KEY='{sys.argv[4]}'", src, flags=re.M)
src, n2 = re.subn(r"^_GOS_SUMDB_MLDSA_KEY=.*$", f"_GOS_SUMDB_MLDSA_KEY='{mldsa_key.verifier}'", src, flags=re.M)
assert n1 == 1 and n2 == 1, (n1, n2)
with open(sys.argv[3], "w", encoding="utf-8") as fh:
    fh.write(src)
print(mldsa_key.verifier)
PY
)" || fail "could not replace the sumdb verifier keys"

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
for good_url in "https://corp.example/@team/go@v1" "https://corp.example:8443/a:b" "https://[::1]:8443"; do
  bash -c '. "$1"; _gos_validate_sumdb_endpoint GOS_GOPROXY_URL "$2"' bash "$sourceable_script" "$good_url" \
    || fail "valid endpoint URL was rejected: ${good_url}"
done
pass "sumdb endpoint validation accepts '@' in paths, ports, and IPv6 hosts"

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
tile/8/2/004.p/128
tile/8/1/x001/152.p/251
tile/8/0/x295/163.p/9
TILES
python3 - "$fixtures_dir" "$test_sumdb_key" "$deep_tiles" "$signer_dir" "$test_sumdb_mldsa_key" <<'PY'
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

sys.path.insert(0, sys.argv[4])
from mldsa_signer import MLDSA44Key

mldsa_key, other_mldsa_key = MLDSA44Key(b"\x01" * 32), MLDSA44Key(b"\x02" * 32)
assert mldsa_key.verifier == sys.argv[5], mldsa_key.verifier
_mldsa_cache = {}


def mldsa_sig(signer, origin, size, root, ts=1770000000, skip_z_bound=False):
    cache_key = (signer.id, ts, skip_z_bound, origin, size, root)
    if cache_key not in _mldsa_cache:
        _mldsa_cache[cache_key] = signer.sign_subtree(origin, size, root, ts=ts, skip_z_bound=skip_z_bound)
    return _mldsa_cache[cache_key]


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
mldsa_raw = mldsa_sig(mldsa_key, b"go.sum database tree", SIZE, root)
mldsa_good = sig_line(mldsa_key.id, mldsa_raw)
other_mldsa_raw = mldsa_sig(other_mldsa_key, b"go.sum database tree", SIZE, root)
# Future or third-party cosigners under the same name are ignored.
unknown = sig_line(b"\xaa\xbb\xcc\xdd", b"\x05" * 64)
for mod_ver, record in records.items():
    write_lookup(mod_ver, record, b"%d" % index[mod_ver], note, good + mldsa_good + unknown)

record, record_id = records[target], b"%d" % index[target]


def default_sigs(note_bytes):
    ed = sig_line(key.id, key.sign(note_bytes))
    parts = note_bytes.split(b"\n")
    if len(parts) == 4 and parts[3] == b"" and parts[0] == b"go.sum database tree":
        if parts[1].isdigit() and len(parts[1]) <= 18 and str(int(parts[1])).encode() == parts[1]:
            try:
                decoded = base64.b64decode(parts[2], validate=True)
            except Exception:
                decoded = b""
            if len(decoded) == 32 and base64.b64encode(decoded) == parts[2]:
                ml = sig_line(mldsa_key.id, mldsa_sig(mldsa_key, parts[0], int(parts[1]), decoded))
                return ed + ml
    return ed


def case(name, record=record, record_id=record_id, note=note, sigs=None):
    write_lookup(f"{target}.{name}", record, record_id, note, default_sigs(note) if sigs is None else sigs)


extra_note = tree_note(extra=b"extra line\n\nanother\n")
case("extra-line", note=extra_note, sigs=sig_line(key.id, key.sign(extra_note)) + mldsa_good)

# A tree as large as the recorded one, with tiles at levels 0 to 3. Every hash
# outside the path to the record is made up when a tile or the root needs it.
DEEP_ID, DEEP_SIZE = 49871717, 75561737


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
# Only the first signature of each known key counts, as in Go's note package.
case(
    "repeated-signature",
    sigs=unknown + good + sig_line(key.id, other_key.sign(note)) + mldsa_good + sig_line(mldsa_key.id, other_mldsa_raw),
)
case("mldsa-first", sigs=mldsa_good + unknown + good)

forged = record.replace(record.split()[2], b"h1:" + base64.b64encode(b"\x07" * 32), 1)
case("forged-hash", record=forged)
case("other-id", record_id=b"289")
case("other-root", note=tree_note(root=b"\x07" * 32), sigs=good + mldsa_good)
case("other-size", note=tree_note(size=b"301"), sigs=good + mldsa_good)
case("altered-signature", sigs=sig_line(key.id, sig[:40] + bytes([sig[40] ^ 1]) + sig[41:]) + mldsa_good)
case("no-signature", sigs=b"")
case("unknown-signature", sigs=unknown)
case("other-key", sigs=sig_line(other_key.id, other_key.sign(note)))
case("other-key-forged-id", sigs=sig_line(key.id, other_key.sign(note)) + mldsa_good)
case("other-name", sigs=sig_line(key.id, sig, "sum.example.com"))
case("invalid-then-valid", sigs=sig_line(key.id, other_key.sign(note)) + good + mldsa_good)
case("malformed-line", sigs=good + mldsa_good + b"- not a signature\n")
case("cut-signatures", sigs=(good + mldsa_good + unknown)[:-1])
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
case("high-s", sigs=sig_line(key.id, sig[:32] + high_s) + mldsa_good)
case("trailing-byte", sigs=sig_line(key.id, sig + b"\x00") + mldsa_good)
case("point-above-p", sigs=sig_line(key.id, key.sign(note, (P + 1).to_bytes(32, "little"))) + mldsa_good)
case("point-negative-zero", sigs=sig_line(key.id, key.sign(note, (1 | 1 << 255).to_bytes(32, "little"))) + mldsa_good)

# ML-DSA-44 threat-model, protocol, and FIPS 204 non-malleability cases.
alt_root_note = tree_note(root=b"\x07" * 32)
case("mldsa-other-root", note=alt_root_note, sigs=sig_line(key.id, key.sign(alt_root_note)) + mldsa_good)
alt_size_note = tree_note(size=b"301")
case("mldsa-other-size", note=alt_size_note, sigs=sig_line(key.id, key.sign(alt_size_note)) + mldsa_good)
case("missing-mldsa", sigs=good)
case("missing-ed25519", sigs=mldsa_good)
case("altered-mldsa", sigs=good + sig_line(mldsa_key.id, mldsa_raw[:50] + bytes([mldsa_raw[50] ^ 1]) + mldsa_raw[51:]))
case("altered-mldsa-ts", sigs=good + sig_line(mldsa_key.id, mldsa_raw[:7] + bytes([mldsa_raw[7] ^ 1]) + mldsa_raw[8:]))
high_ts_raw = mldsa_sig(mldsa_key, b"go.sum database tree", SIZE, root, ts=1 << 63)
case("mldsa-high-ts", sigs=good + sig_line(mldsa_key.id, high_ts_raw))
case("mldsa-short-sig", sigs=good + sig_line(mldsa_key.id, mldsa_raw[8:]))
case("mldsa-trailing-byte", sigs=good + sig_line(mldsa_key.id, mldsa_raw + b"\x00"))
case("mldsa-other-key", sigs=good + sig_line(other_mldsa_key.id, other_mldsa_raw))
case("mldsa-forged-id", sigs=good + sig_line(mldsa_key.id, other_mldsa_raw))
case("mldsa-invalid-then-valid", sigs=good + sig_line(mldsa_key.id, other_mldsa_raw) + mldsa_good)
z_bound_raw = mldsa_sig(mldsa_key, b"go.sum database tree", SIZE, root, skip_z_bound=True)
case("mldsa-z-bound", sigs=good + sig_line(mldsa_key.id, z_bound_raw))

# Hint-encoding non-malleability mutations built from the valid signature.
hint_off = 8 + 2336
hint_bytes = bytearray(mldsa_raw[hint_off:])
total_hints = hint_bytes[83]
assert 0 < total_hints < 80, total_hints
lim_bad = bytearray(mldsa_raw)
lim_bad[hint_off + 83] = 81
case("mldsa-hint-limit", sigs=good + sig_line(mldsa_key.id, bytes(lim_bad)))

dec_lim = bytearray(mldsa_raw)
assert hint_bytes[80] > 0, hint_bytes[80:84]
dec_lim[hint_off + 81] = hint_bytes[80] - 1
case("mldsa-hint-decreasing-limit", sigs=good + sig_line(mldsa_key.id, bytes(dec_lim)))

order_poly = None
prev_lim = 0
for p_idx in range(4):
    cur_lim = hint_bytes[80 + p_idx]
    if cur_lim - prev_lim >= 2:
        order_poly = (prev_lim, cur_lim)
        break
    prev_lim = cur_lim
assert order_poly is not None, list(hint_bytes[80:84])
order_bad = bytearray(mldsa_raw)
order_bad[hint_off + order_poly[0]], order_bad[hint_off + order_poly[0] + 1] = (
    order_bad[hint_off + order_poly[0] + 1],
    order_bad[hint_off + order_poly[0]],
)
case("mldsa-hint-order", sigs=good + sig_line(mldsa_key.id, bytes(order_bad)))

dup_poly = None
prev_lim = 0
for p_idx in range(4):
    cur_lim = hint_bytes[80 + p_idx]
    if cur_lim - prev_lim >= 1:
        dup_poly = (p_idx, prev_lim)
        break
    prev_lim = cur_lim
assert dup_poly is not None, list(hint_bytes[80:84])
dup_hints = bytearray(hint_bytes)
ins_pos = dup_poly[1] + 1
dup_hints[ins_pos + 1 : 80] = dup_hints[ins_pos:79]
dup_hints[ins_pos] = dup_hints[dup_poly[1]]
for p_idx in range(dup_poly[0], 4):
    dup_hints[80 + p_idx] += 1
case("mldsa-hint-duplicate", sigs=good + sig_line(mldsa_key.id, mldsa_raw[:hint_off] + bytes(dup_hints)))

pad_bad = bytearray(mldsa_raw)
pad_bad[hint_off + total_hints] = 1
case("mldsa-hint-padding", sigs=good + sig_line(mldsa_key.id, bytes(pad_bad)))

b64_chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
root_b64 = base64.b64encode(root).decode("ascii")
assert root_b64.endswith("="), root_b64
noncanon_char = b64_chars[b64_chars.index(root_b64[-2]) ^ 1]
noncanon_b64 = (root_b64[:-2] + noncanon_char + "=").encode("ascii")
assert base64.b64decode(noncanon_b64, validate=True) == root and noncanon_b64 != root_b64.encode("ascii")
noncanon_note = b"go.sum database tree\n%d\n%s\n" % (SIZE, noncanon_b64)
case("mldsa-noncanonical-root-b64", note=noncanon_note, sigs=sig_line(key.id, key.sign(noncanon_note)) + mldsa_good)

case("too-many-sigs", sigs=good + mldsa_good + unknown * 99)
case("short-sig-line", sigs=good + mldsa_good + sig_line(b"\xaa\xbb\xcc\xdd", b""))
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

case "$url" in
  'https://go.dev/dl/?mode=json' | 'https://go.dev/dl/?mode=json&include=all')
    cat "${GOS_TEST_FIXTURES}/feed.json"
    ;;
  https://go.dev/dl/go*.tar.gz | https://mirror.example/dl/go*.tar.gz)
    pkg="${url##*/}"
    cp "${GOS_TEST_FIXTURES}/${pkg}" "$output"
    ;;
  https://sum.golang.org/lookup/golang.org/toolchain@* | https://sumdb.corp.example/lookup/golang.org/toolchain@* | https://sumdb.corp.example/@team/db/lookup/golang.org/toolchain@*)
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
  https://sum.golang.org/tile/8/* | https://sumdb.corp.example/tile/8/* | https://sumdb.corp.example/@team/db/tile/8/*)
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
  https://proxy.golang.org/golang.org/toolchain/@v/*.zip | https://proxy.corp.example/golang.org/toolchain/@v/*.zip | https://proxy.corp.example/@team/go/golang.org/toolchain/@v/*.zip)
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
  "https://sum.golang.org:port"; do
  GOS_TEST_VERIFY="sumdb" GOS_TEST_SUMDB_URL="$bad_url" run_sumdb_gos "$case_dir" install 1.24.0
  assert_status 2 "$status" "malformed GOS_SUMDB_URL (${bad_url})" "$output"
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
extra-line|${not_signed} (signature).
mldsa-other-root|${not_signed} (signature).
mldsa-other-size|${not_signed} (signature).
missing-mldsa|${not_signed} (missing ML-DSA-44 signature).
missing-ed25519|${not_signed} (missing Ed25519 signature).
altered-mldsa|${not_signed} (signature).
altered-mldsa-ts|${not_signed} (signature).
mldsa-high-ts|${not_signed} (signature).
mldsa-short-sig|${not_signed} (signature).
mldsa-trailing-byte|${not_signed} (signature).
mldsa-other-key|${not_signed} (missing ML-DSA-44 signature).
mldsa-forged-id|${not_signed} (signature).
mldsa-invalid-then-valid|${not_signed} (signature).
mldsa-z-bound|${not_signed} (signature).
mldsa-hint-limit|${not_signed} (signature).
mldsa-hint-decreasing-limit|${not_signed} (signature).
mldsa-hint-order|${not_signed} (signature).
mldsa-hint-duplicate|${not_signed} (signature).
mldsa-hint-padding|${not_signed} (signature).
mldsa-noncanonical-root-b64|${not_signed} (signature).
unknown-signature|${not_signed} (no known signature).
other-key|${not_signed} (no known signature).
other-name|${not_signed} (no known signature).
no-signature|${not_signed} (signatures).
cut-signatures|${not_signed} (signatures).
too-many-sigs|${not_signed} (signatures).
malformed-line|${not_signed} (signature line).
short-sig-line|${not_signed} (signature line).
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

for lookup_case in repeated-signature mldsa-first deep-tree; do
  case_dir="${test_root}/lookup-${lookup_case}"
  GOS_TEST_VERIFY="sumdb" GOS_TEST_SUMDB_MODE="case:${lookup_case}" run_sumdb_gos "$case_dir" install 1.24.0
  assert_status 0 "$status" "sumdb lookup ${lookup_case}" "$output"
done
[ "$(sed -n 's|^https://sum.golang.org/tile/|tile/|p' "${case_dir}/urls.log")" = "$(cat "$deep_tiles")" ] \
  || fail "tiles of a deep tree: $(cat "${case_dir}/urls.log")"
pass "repeated signatures, reversed signature order, and deep trees are accepted, as Go does"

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

# A dual-signed response recorded from sum.golang.org, checked with the
# production Ed25519 and ML-DSA-44 keys.
known_dir="${test_root}/known-answer"
mkdir -p "$known_dir"
cat >"${known_dir}/recorded" <<'LOOKUP'
49871717
golang.org/toolchain v0.0.1-go1.26.0.linux-amd64 h1:1p2G5COR51f8Q3EQ4HLJQDDL2ytLEqfL/yTawB0Jr8w=
golang.org/toolchain v0.0.1-go1.26.0.linux-amd64/go.mod h1:8wlg68NqwW7eMnI1aABk/C2pDYXj8mrMY4TyRfiLeS0=

go.sum database tree
75561737
A8mmsuQY6+6Y9tj++fZka2vH5qQWrOkkntFox+Lm2vQ=

— sum.golang.org Az3grnOeAuaP4o0gUIhHUHmgg3REiIonW3YIkizwphhuVzsRGwNHvpSBfhk3gKUN/4M5CRIiW+sVMHPLIWY4cMmQCAo=
— sum.golang.org yYdAfwAAAABrOFzkHlRlIElY1+gId/5LYDHCHMfugZX62X4cILQfgBkrX82b/ASXB84bjS/zwgNVc3ySS15zuODtUAkPTG16R6uLDU57PHRjwkaMlOwSE+LV/EHTJ3t9ppPpps5A5fQy3XGgC/UsXMU1AU+GwuMhOlzqTyhHZPFTwKNBnLKrAVKFWC0PLgtOi3duulPtdFkNaau92VnqT2PQ/UMgKN4NCmxKoEPTjlcMce+nZAwIqRY7np3rYgdyyz5MZTp+OzUg27xqx0UxPBIPegxDujzwLbcYFCCI9MBTILKSYy4Ml983JcxcnGwSudBpmReYPT94uUs8R7eeWo0SUVTnjlzyQiHxXdAVZ7cACAkIezG41PbHQvoJFXb6JYLUJfSdsyKJdqQroCR9KoqgS7ZSyMTpn+5VANQPrv1KdMdvuzsinqW8Kr69r6dili75/A/6m6Ke7wsCu2hXVsdoB8d9cub3o+dw3pw7kynj0Cb9pF74/4SdcRDWx+FCjzRN/brUT4W1LaN2g6ER99P99HjsxVJFk13BPyNnAp1MaHtdCVeLHQa4uVqpTJcCu+x/vRExETdKO6Qo09aiAqGh4Tt0avQ+BRCVI0NPpjT9dKEOw6Sv82vTgKoIWInPg35ehcpckyJCWDunO/O+rhlaEUs8vDuLT7BlynCIlRz88zqmio7JTAnB4J6TqyIn0uyHOpREThLovSc0Szlny2398/6q/umMdD4D96RC9YzWM9UzUFO4Uan/5SiOAgEh3HPvoGbIJ3kwGaNDwB21hvvBfhZQSg2ALmDE1miEeT3M+ahdjmwao1GmlLdp3JNxyvY6nrGgi9vnFh4Xd0Ov8LKivSpmV9IzRyej5Bfe6qypsD2tO85Jt1ric+BXTTjIYO5kIBljvkKsoJEt/lgmokIvoo2I+pyPaK9Jyrxe8ifCPUE8WBbCdxDufkYP2zAgrlV9kkt1gG5QwHWJulmXT6Ee3B19w7sZQDZzUxGhYjsAC5Zf8oIHN0/ObTNJKvyyAC9mTeBwJD8IMcSEo6GJadUkcoLebITFE3N06KMzHJl1cwTopPpUD0fQiBsC8zCXgRehlF4olN46Q+fq259BQ4K5IXEYnQ/B3OVyIzHYlnYhopBr6CRb8l0ICgnxNLg3QCi4T+rxBOoPwYxNF0hTgk7bWCt3vrmoL+N+1c0XcOs4Q+FO6NezfNm4nC21IHRVS3mzX4/qzMFq2rAt3dG60KxtB8XQXoh/b5/doLI8k3J0AceXXsTespUY9zuRAa/uWU9kZpCtZepPV7WWDifk9Nowi4ePppYaHxJ7uLj4X8GgWQXVzwSLyd91EcRYeWp5jn83VwlHj3aiW1wN8mHkgRnunE6CZTLziPzX6R9KWf34JtW8weg4CQ9RWo4vf12NZIQiXs5NfkBXRFg9iSRJ8LZ8ms2X1bOYd9d9IMCO/HYIb0/uOOterYiv/UymSjGSEGqnGIPMTJXOQYC3QKdPLc9r/eHSImYzfh0eU/VTRdechChvYywx2GYfnU6hVBhxSI31hCLZHandsOOzjNFqz3kEje06nXTNURkaWJ0Hfewe9Vhuvx0T4dQ5rDpZUhOWe4ug/tqnvNDS9TPVS7Z/yZJ6YRTKJQCx+T/y2g3+OJyRzOtFHq2ye7oV/hLBbIiLpd1Av54rRForWn+mVx8pdayJroNsKmMJSOh4RTcTw+xQfokYL/FCURBaW20TkQUcZoSUdm34XnYm2khgwwE76hn+m9+I3Bds6j9pGNUWk3MhWRO3q+48NsprsZK/oHfrrhH66vtd5badKHjIQvZaZyc+YIo0HcdsU/rqDw6ixN8loIY+zCmj3zXN/znwLt9h761hJUXb/Oa0yYX+U34NzkEdf0UVk2oFL1SIMJa3mqDZOGj5e829N0BEDMzA4m6hHkY7IoxL6tiHCMu7hxz3+Pu4A0fwBulbhvRceMvye4vb+m13BUbutSMiPVjArhCEA4SpUcfWU2Wp5eOzL9pqj9m25hkk2lDuXvnxLeQwi9LO//X9A8PNdagFCYiqNBKNsmQDTQykK2/Pnf70S3TI+IcMbPoeA15jJ6AV/L4N19+R5xBm1fyPj4SikvQY1vEt6tuBlEpaPT6j0kaUpKebOrubPeuPY+qT2QZIQSWDrcYV/poVp78uvvPL0UNLDnPxXRcZMWws59+MPJ6yKAKzpImdbOqtUlP+g346vHscSfMttew4V2wSZ/cMSqaDiSUSbLHRFkV7ERh3EXbwCT2d9Wk8yPLI1pj0DhwBcn+YD2Hg159IFHc9CiqHGcUgLLvWTPsCmvbp6Iq6M28l4UmPfhF4G3sYTgeCFSbUuYsGTZ6x9mS0kCsBSdAuAdMlj6VbkDlJ2Pp3h2mVEnkkc8jgNQNRyL4DloCYwl9XchsUKbYF/rCsNNaoRgKX3J7Xy4wVkWZkYh+FenhUQIUhDyL7jwTrOqZk3QSwqi5fMPRrfoOgYiHonu3fTSeT9Emvafzb5AjvoUXW/fYmYcXGSMsH1bwl94AUne9E7BXLAFdEqWYxBQ7oGL6+ECkfJ2Rfzp/Fjyel/xVXubLfKo70ORXDZty/mkNwKHrMd5wbaIC9mR4DJp59rh9ifcbcLnwLYFb7vIjdUREsWpcLpEtLMotlq+TztBDsSkq64H7PNj0C2WEV+UrU67RNkmNp4XOS2nj25nEXn93vLE+beRlzan0D5sJGBefi0ZSWLjnoxol41tqCXZcMh4vrEOiLViyv/zIFqq93I//abwmPBPE5S3qTpE8qHfm1GMxJWd1H66u/8mjtJ0pT28JPK4Xk2I7m1Ey7WKQwzbiVwOVEN2JkXMcrJ9lmjRdEfsUt6z67bRqvBPT02QldoBW8q8Xuq3aMVnyiGjHMsTourbpGc5+xbE1kUfjm3OcBRUTGLGCo0ZBAu1ZwpKIXIlNa5DQyBDkaVIl19gipEJPy/51Zw78yR6WbA1ZyeZvQ7WxsLJt4JIZL1uCyIBsGshoZ6SJ+v6HthkP6qIIFvjbuItugqLz8l02AuknBYEGVciA+9UnP3nXv4fVqyKpoA6v1trPWD8kmeuVBHATN8MkN8pP0fMy4r/Rkql+sj6wsermBWRZKFrPrbNCRJGdAuLEk1MEYsN8OEBtIW3d8i5CfoKaqwcfX4e/4DQ4bHiIvNj1JSnKYpsDUDx1MVlldZGhyioyVnKDc3fP7/CgvQJTW4un4+gAAAAAAAAAAAAAAAAAAAAAAABMiNT4=
LOOKUP
known_answer() {
  # shellcheck disable=SC2016
  bash -c '. "$1"; cd "$2" && _gos_sumdb_note_helper python3 tiles' bash "$production_lib" "$known_dir"
}
cp "${known_dir}/recorded" "${known_dir}/sumdb-lookup"
known_out="$(known_answer)" || fail "a real sum.golang.org response must verify: ${known_out}"
[ "$known_out" = "$(cat "$deep_tiles")"$'\n'"ok" ] || fail "tiles of a real response: ${known_out}"
sed 's/^75561737$/75561738/' "${known_dir}/recorded" >"${known_dir}/sumdb-lookup"
! known_out="$(known_answer)" || fail "an altered sum.golang.org response must not verify"
[ "$known_out" = "signature" ] || fail "altered sum.golang.org response reason: ${known_out}"
sed '/yYdAfw/d' "${known_dir}/recorded" >"${known_dir}/sumdb-lookup"
! known_out="$(known_answer)" || fail "a sum.golang.org response without ML-DSA-44 must not verify"
[ "$known_out" = "missing ML-DSA-44 signature" ] || fail "stripped ML-DSA-44 reason: ${known_out}"
sed '/Az3grn/d' "${known_dir}/recorded" >"${known_dir}/sumdb-lookup"
! known_out="$(known_answer)" || fail "a sum.golang.org response without Ed25519 must not verify"
[ "$known_out" = "missing Ed25519 signature" ] || fail "stripped Ed25519 reason: ${known_out}"
sed 's/yYdAfwAAAABrOFzkHlRl/yYdAfwAAAABrOFzkHlRm/' "${known_dir}/recorded" >"${known_dir}/sumdb-lookup"
! known_out="$(known_answer)" || fail "a sum.golang.org response with tampered ML-DSA-44 must not verify"
[ "$known_out" = "signature" ] || fail "tampered ML-DSA-44 reason: ${known_out}"
sed 's/yYdAfwAAAABrOFzk/yYdAfwAAAABrOFzl/' "${known_dir}/recorded" >"${known_dir}/sumdb-lookup"
! known_out="$(known_answer)" || fail "a sum.golang.org response with tampered ML-DSA-44 timestamp must not verify"
[ "$known_out" = "signature" ] || fail "tampered ML-DSA-44 timestamp reason: ${known_out}"
pass "the production keys verify a recorded dual-signed sum.golang.org response"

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
broken|verified|Sumdb verified (h1:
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

# A python3 whose hashlib lacks SHAKE-128/256 fails the probe cleanly, falling
# back to unchecked by default and failing with exit 4 in strict mode.
noshake_bin="${test_root}/noshake-bin"
mkdir -p "$noshake_bin"
cat >"${noshake_bin}/python3" <<FAKE_PYTHON
#!/usr/bin/env bash
case "\${3:-}" in
  *sys.executable*) exec echo "\$0" ;;
  *shake_*) exit 1 ;;
esac
exec "${real_python}" "\$@"
FAKE_PYTHON
chmod +x "${noshake_bin}/python3"
case_dir="${test_root}/python-noshake"
GOS_TEST_VERIFY="sumdb" GOS_TEST_PATH_OVERRIDE="${fake_bin}:${noshake_bin}:${original_path}" \
  run_sumdb_gos "$case_dir" install 1.24.0
assert_status 0 "$status" "install with python3 lacking SHAKE" "$output"
assert_contains "$output" "The sumdb signature will not be checked (no usable python3)." "noshake python3 notice"
GOS_TEST_VERIFY="sumdb" GOS_TEST_PATH_OVERRIDE="${fake_bin}:${noshake_bin}:${original_path}" \
  GOS_TEST_STDERR_FILE="${case_dir}/verify.err" run_sumdb_gos "$case_dir" verify --json
assert_contains "$output" '"sumdb":"verified","sumdb_signature":"unchecked","ok":true}' "noshake verify --json"
case_dir="${test_root}/python-noshake-strict"
GOS_TEST_VERIFY="sumdb" GOS_TEST_REQUIRE_SIGNATURE=1 \
  GOS_TEST_PATH_OVERRIDE="${fake_bin}:${noshake_bin}:${original_path}" run_sumdb_gos "$case_dir" install 1.24.0
assert_sumdb_rejected "strict mode with python3 lacking SHAKE" "GOS_REQUIRE_SUMDB_SIGNATURE=1 requires a working python3"
[ ! -s "${case_dir}/urls.log" ] || fail "strict mode without SHAKE must fail before any download"
pass "a python3 without SHAKE fails the probe cleanly and degrades or aborts in strict mode"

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

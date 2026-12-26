#!/bin/bash
set -euo pipefail
# shellcheck source=/dev/null
source dev-container-features-test-lib

check "running as vscode" bash -c '[ "$(whoami)" = "vscode" ]'
check "go 1.25 in non-login shell" bash -c 'go version | grep -q "go1\.25\."'
check "go 1.25 in login shell" bash -lc 'go version | grep -q "go1\.25\."'
check "gos status" gos status
check "gos doctor passes without ownership warning" bash -c '
  out="$(gos doctor 2>&1)"
  printf "%s\n" "$out"
  ! printf "%s\n" "$out" | grep -qi "owned by uid"
'
check "gos home is not world-writable" bash -c '[ -z "$(find /usr/local/gos ! -type l -perm -0002)" ]'

# Prove group permissions work without silent sudo escalation.
shim_dir="$(mktemp -d)"
trap 'rm -rf "$shim_dir"' EXIT
cat >"${shim_dir}/sudo" <<'EOF'
#!/bin/sh
echo "Error: sudo must not be called for non-root gos operations" >&2
exit 99
EOF
chmod 0755 "${shim_dir}/sudo"

check "non-root install/use/uninstall/prune without sudo" bash -c '
  export PATH="'"${shim_dir}"':${PATH}"
  gos install 1.24 \
    && gos use 1.25 \
    && gos uninstall 1.24 \
    && gos prune \
    && gos doctor
'

reportResults

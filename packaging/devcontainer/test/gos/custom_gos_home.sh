#!/bin/bash
set -euo pipefail
# shellcheck source=/dev/null
source dev-container-features-test-lib

check "custom gosHome contains installed Go 1.25" bash -c 'compgen -G "/opt/gos/versions/go1.25.*" >/dev/null'
check "non-login shell runs go, status, and doctor" bash -c 'go version | grep -q "go1\.25\." && gos status && gos doctor'
check "login shell runs go, status, and doctor" bash -lc 'go version | grep -q "go1\.25\." && gos status && gos doctor'
check "login shell exports custom GOS_HOME" bash -lc '[ "$GOS_HOME" = "/opt/gos" ]'

reportResults

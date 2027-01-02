#!/bin/bash
set -euo pipefail
# shellcheck source=/dev/null
source dev-container-features-test-lib

check "gos version" gos version
check "gos help" gos help
check "gos binary is mode 0755" bash -c '[ "$(stat -c %a /usr/local/bin/gos)" = "755" ]'
check "GOS_HOME is set" bash -c '[ -n "${GOS_HOME:-}" ]'
check "profile.d script is readable" test -r /etc/profile.d/gos.sh

reportResults

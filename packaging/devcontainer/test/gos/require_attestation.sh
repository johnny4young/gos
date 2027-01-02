#!/bin/bash
set -euo pipefail
# shellcheck source=/dev/null
source dev-container-features-test-lib

check "gh CLI is available" gh --version
check "gos version" gos version
check "gos help" gos help

reportResults

#!/bin/bash
set -euo pipefail
# shellcheck source=/dev/null
source dev-container-features-test-lib

check "pinned gos v1.14.0 installed" bash -c 'gos version | grep -Fq "gos v1.14.0"'
check "go is not pre-installed" bash -c '! command -v go >/dev/null 2>&1'

reportResults

#!/bin/bash
set -euo pipefail
# shellcheck source=/dev/null
source dev-container-features-test-lib

check "gos version" gos version
check "go version" go version
check "gos doctor" gos doctor
check "login sh resolves go and passes doctor" sh -lc 'go version && gos doctor'
check "login bash resolves go and passes doctor" bash -lc 'go version && gos doctor'

reportResults

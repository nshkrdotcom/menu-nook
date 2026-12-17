#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../jarvis-recorder.bash"
export JARVIS_SESSION=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
export JARVIS_WORKSPACE=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
seen=()
jarvis_sink() { seen+=("$*"); }
jarvis_run git --version >/dev/null
[[ ${#seen[@]} == 2 && ${seen[0]} == *' start '* && ${seen[1]} == *' result '* ]]
[[ ${seen[*]} != *--version* ]]

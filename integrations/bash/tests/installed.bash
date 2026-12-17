#!/usr/bin/env bash
# Use a synthetic ordinary command in the explicitly selected real scope.
# The caller verifies the two retained originals and accepted receipts.
set -euo pipefail
[[ $# == 4 ]]
source "$(dirname -- "${BASH_SOURCE[0]}")/../jarvis-tools.bash"
cd -- "$4"
jarvis_tools_enable "$1" "$2" "$3" >/dev/null
[[ ${_jarvis_tools_owned[git]+owned} == owned ]]
git --version >/dev/null
printf '%s\n' "$_jarvis_tools_session"
jarvis_tools_disable >/dev/null

# Source explicitly in an approved WSL shell. Does not change DEBUG traps,
# PROMPT_COMMAND, history settings or shell startup files. Metadata only.
jarvis_emit() {
    [[ ${JARVIS_SESSION:-} =~ ^[0-9a-f]{32}$ && ${JARVIS_WORKSPACE:-} =~ ^[0-9a-f]{32}$ ]] || return 0
    declare -F jarvis_sink >/dev/null || return 0
    local now
    now=$(date -u +%s%6N) || return 0
    jarvis_sink "$JARVIS_SESSION" "$JARVIS_WORKSPACE" "$now" "$@" || printf '%s\n' 'Jarvis coverage unavailable' >&2
}
jarvis_run() {
    local tool=${1:-} run rc
    case $tool in git|gh|mix|cargo|cmake|ninja|msbuild|dotnet|npm|python|node|wsl) ;; *) return 64;; esac
    shift
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        read -r run </proc/sys/kernel/random/uuid || return 70
    else
        run=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n') || return 70
    fi
    run=${run//-/}
    local JARVIS_TOOL=$tool
    jarvis_emit start "$run" "$tool"
    if command "$tool" "$@"; then rc=0; else rc=$?; fi
    jarvis_emit result "$run" "$rc"
    return "$rc"
}

# Explicit WSL interop sink. No automatic activation or history import.
jarvis_publish() {
    [[ ( $PWD == "$JARVIS_ROOT" || $PWD == "$JARVIS_ROOT/"* ) && $(pwd -P) == "$PWD" && $WSL_DISTRO_NAME == "$JARVIS_DISTRO" ]] || return 1
    /usr/bin/python3 -I -c '
import json,sys
session,distro,root,op,run,tool,value=sys.argv[1:]
data=dict(operation=op,run=run,tool=tool)
if op=="result":data["exit_code"]=int(value)
print(json.dumps(dict(session=session,scope=[distro,root],data=data)))' "$1" "$WSL_DISTRO_NAME" "$PWD" "$4" "$5" "$JARVIS_TOOL" "$6" |
      "$JARVIS_PUBLISHER" publish "$JARVIS_WINDOWS_PROFILE" "$2"
}

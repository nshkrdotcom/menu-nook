# Explicit, reversible opt-in for ordinary invocations of selected tools in one
# Bash session. No history, DEBUG trap, startup edits, raw args or output capture.
# Source this file, then call jarvis_tools_enable PROFILE WIN_PROFILE PUBLISHER.
# Each report is authorized by the existing local publisher and profile gate.
_jarvis_tools_reporter=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/shell_report.py

_jarvis_tools_report() {
    /usr/bin/python3 -I -B "$_jarvis_tools_reporter" \
        --profile "$_jarvis_tools_profile" --windows-profile "$_jarvis_tools_windows_profile" \
        --publisher "$_jarvis_tools_publisher" --distro "$_jarvis_tools_distro" \
        --session "$_jarvis_tools_session" "$@" </dev/null
}

_jarvis_tools_warn() {
    if [[ ${_jarvis_tools_warned:-0} == 0 ]]; then
        printf '%s\n' 'Jarvis: tool metadata delivery unavailable (command still runs).' >&2
        _jarvis_tools_warned=1
    fi
}

_jarvis_tools_run() {
    local tool=$1 run source_id= rc
    shift
    if [[ ${_jarvis_tools_active:-0} == 1 && ${WSL_DISTRO_NAME:-} == "$_jarvis_tools_distro" ]]; then
        if IFS= read -r run </proc/sys/kernel/random/uuid; then
            run=${run//-/}
            if ! source_id=$(_jarvis_tools_report --run "$run" --tool "$tool" start); then
                source_id=
                _jarvis_tools_warn
            fi
        fi
    fi
    # Preserve native stdout/stderr/stdin, positional arguments and final status.
    # The reporting helper never receives the tool arguments.
    if command "$tool" "$@"; then rc=0; else rc=$?; fi
    if [[ $source_id =~ ^[0-9a-f]{32}$ ]]; then
        if ! _jarvis_tools_report --run "$run" --tool "$tool" result \
            --source "$source_id" --exit-code "$rc" >/dev/null; then
            _jarvis_tools_warn
        fi
    fi
    return "$rc"
}

jarvis_tools_enable() {
    if [[ $# != 3 || -z ${WSL_DISTRO_NAME:-} || $1 != /* || $3 != /* ||
          ! -r $1/profile.json || ! -f $3 || ! -r $_jarvis_tools_reporter ]]; then
        printf '%s\n' 'Usage in WSL: jarvis_tools_enable LINUX_PROFILE WINDOWS_PROFILE PUBLISHER' >&2
        return 2
    fi
    if [[ ${_jarvis_tools_active:-0} == 1 ]]; then
        printf '%s\n' 'Jarvis tool observation already enabled in this shell.' >&2
        return 2
    fi
    local tool uuid count=0
    IFS= read -r uuid </proc/sys/kernel/random/uuid || return 1
    _jarvis_tools_session=${uuid//-/}
    _jarvis_tools_profile=$1
    _jarvis_tools_windows_profile=$2
    _jarvis_tools_publisher=$3
    _jarvis_tools_distro=$WSL_DISTRO_NAME
    _jarvis_tools_warned=0
    _jarvis_tools_active=1
    # Fixed names only; never evaluate command text or user-provided strings.
    declare -gA _jarvis_tools_owned=()
    for tool in git gh mix cargo cmake ninja msbuild dotnet npm python node wsl; do
        if alias "$tool" >/dev/null 2>&1 || declare -F "$tool" >/dev/null || ! type -P "$tool" >/dev/null; then
            continue
        fi
        eval "$tool() { _jarvis_tools_run $tool \"\$@\"; }"
        _jarvis_tools_owned[$tool]=$(declare -f "$tool")
        count=$((count + 1))
    done
    printf 'Jarvis tool observation enabled in this shell (%s tools; enrolled roots only).\n' "$count"
}

jarvis_tools_disable() {
    local tool
    if [[ ${_jarvis_tools_active:-0} != 1 ]]; then return 0; fi
    _jarvis_tools_active=0
    for tool in "${!_jarvis_tools_owned[@]}"; do
        # Do not remove a function subsequently replaced by the owner.
        if [[ $(declare -f "$tool") == "${_jarvis_tools_owned[$tool]}" ]]; then
            unset -f "$tool"
        fi
    done
    unset _jarvis_tools_owned
    printf '%s\n' 'Jarvis tool observation disabled in this shell.'
}

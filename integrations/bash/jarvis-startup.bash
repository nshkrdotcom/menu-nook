# Sourced only by the owner's opted-in interactive Bash startup hook.
# Resolve the installed signed publisher at every new shell, not a build ID.
_jarvis_startup() {
    [[ $- == *i* && -n ${WSL_DISTRO_NAME:-} ]] || return 0
    [[ ${_jarvis_tools_active:-0} != 1 ]] || return 0
    local base script windows_script output
    local -a paths
    base=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || return 1
    script=$base/../../scripts/enable-jarvis-shell-tools.ps1
    windows_script=$(command wslpath -w "$script") || return 1
    output=$(command powershell.exe -NoLogo -NoProfile -NonInteractive \
        -File "$windows_script" -Distribution "$WSL_DISTRO_NAME" -StartupPaths) || return 1
    output=${output//$'\r'/}
    mapfile -t paths <<< "$output"
    [[ ${#paths[@]} == 3 && ${paths[0]} == /* && ${paths[2]} == /* ]] || return 1
    source "$base/jarvis-tools.bash" || return 1
    jarvis_tools_enable "${paths[@]}" >/dev/null
}
if ! _jarvis_startup; then
    printf '%s\n' 'Jarvis: Bash startup observation unavailable; your shell is unaffected.' >&2
fi
unset -f _jarvis_startup

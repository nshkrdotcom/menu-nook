#!/bin/bash
# One-shot installation/control. systemd supervises Tetragon, not this script.
set -euo pipefail
umask 077
home=/usr/local/lib/jarvis-native-process
unit=/etc/systemd/system/jarvis-native-process.service
[[ $(id -u) == 0 ]] || { echo 'root required' >&2; exit 1; }
fail() { echo "Native guest: $1" >&2; exit 1; }
preflight() {
    [[ $(uname -r | tr '[:upper:]' '[:lower:]') == *microsoft* ]] || fail 'stock WSL required'
    [[ -f /sys/kernel/btf/vmlinux ]] || fail 'kernel BTF missing'
    [[ ! -e $home && ! -L $home && ! -e $unit && ! -L $unit ]] || fail 'existing owned service; remove explicitly'
    for path in /etc/tetragon /usr/local/lib/tetragon /usr/lib/tetragon /sys/fs/bpf/tetragon /var/lib/tetragon; do
        [[ ! -e $path && ! -L $path ]] || fail 'unmanaged Tetragon state'
    done
    if pgrep -x tetragon >/dev/null; then fail 'unmanaged Tetragon process'; fi
    systemctl show --property=Version >/dev/null
}
collection_target=/etc/systemd/system/jarvis-collection.target
process_dropin=/etc/systemd/system/jarvis-native-process.service.d/50-jarvis-collection.conf
journal_config=/etc/systemd/journald@jarvis-files.conf.d/50-menu-nook.conf
check_profile() {
    [[ -d $home && ! -L $home && -f $home/owner.conf && $(stat -c %u "$home") == 0 ]] || return 1
    mapfile -t config < "$home/owner.conf"
    local profile=${config[0]} expected=${config[1]}
    [[ ! -e $(dirname "$profile")/guest-collection.paused && ! -L $(dirname "$profile")/guest-collection.paused ]] || return 1
    [[ -f $profile && ! -L $profile ]] || return 1
    echo "$expected  $profile" | sha256sum -c --status
}
remove_files() {
    [[ -f $home/files.conf && ! -L $home/files.conf ]] || return 0
    [[ -f $collection_target && ! -L $collection_target ]] || fail 'owned file collection target missing'
    grep -Fxq '# Menu Nook owned collection target' "$collection_target" || fail 'unmanaged collection target'
    systemctl disable --now jarvis-collection.target
    while IFS= read -r id; do
        [[ $id =~ ^[a-f0-9]{32}$ ]] || fail 'invalid owned file unit'
        path=/etc/systemd/system/jarvis-files-$id.service
        if [[ -f $path && ! -L $path ]]; then
            grep -Fxq '# Menu Nook owned Watchexec unit' "$path" || fail 'unmanaged Watchexec unit'
            rm -- "$path"
        fi
    done < "$home/files.conf"
    rm -- "$collection_target" "$process_dropin" "$journal_config" "$home/files.conf" "$home/journal-reader" "$home/watchexec.args"
    systemctl daemon-reload
    systemctl stop systemd-journald@jarvis-files.socket systemd-journald@jarvis-files.service 2>/dev/null || true
    # This isolated namespace was created only for these enrolled file sources.
    machine=$(cat /etc/machine-id)
    [[ $machine =~ ^[a-f0-9]{32}$ ]] || fail 'machine identity unavailable'
    for path in /var/log/journal/"$machine.jarvis-files" /run/log/journal/"$machine.jarvis-files"; do
        if [[ -e $path ]]; then
            [[ -d $path && ! -L $path && $(stat -c %u "$path") == 0 ]] || fail 'unmanaged journal namespace'
            rm -rf -- "$path"
        fi
    done
}
install_files() {
    local source=$1 argfile=$2; shift 2
    [[ -d $home && ! -L $home && -f $home/owner.conf && $(stat -c %u "$home") == 0 && -x $home/watchexec ]] || fail 'owned native installation required'
    mapfile -t config < "$home/owner.conf"
    local profile=${config[0]} expected=${config[1]} uid=${config[3]}
    [[ -f $profile && ! -L $profile && $uid =~ ^[1-9][0-9]*$ ]] || fail 'invalid installed enrollment'
    echo "$expected  $profile" | sha256sum -c --status || fail 'profile changed; reprovision explicitly'
    [[ $# -eq $((2 * (${#config[@]} - 6))) && $# -gt 0 ]] || fail 'file roots must match enrolled process roots'
    [[ -f $source && ! -L $source && -f $argfile && ! -L $argfile ]] || fail 'missing native reader or watcher arguments'
    for path in "$collection_target" "$process_dropin" "$journal_config" "$home/files.conf" "$home/journal-reader" "$home/watchexec.args"; do
        [[ ! -e $path && ! -L $path ]] || fail 'existing file collection state; no overwrite'
    done
    local machine; machine=$(cat /etc/machine-id)
    [[ $machine =~ ^[a-f0-9]{32}$ ]] || fail 'machine identity unavailable'
    for path in /var/log/journal/"$machine.jarvis-files" /run/log/journal/"$machine.jarvis-files"; do
        [[ ! -e $path && ! -L $path ]] || fail 'existing journal namespace; no overwrite'
    done
    local ids=() roots=() id root prior index
    while [[ $# -gt 0 ]]; do
        id=$1; root=$2; shift 2
        [[ $id =~ ^[a-f0-9]{32}$ && $root =~ ^/home/([A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+$ && -d $root && $(realpath -- "$root") == "$root" ]] || fail 'invalid file scope'
        [[ " ${config[*]:6} " == *" $root "* ]] || fail 'root outside enrolled scopes'
        for prior in "${ids[@]}"; do [[ $prior != "$id" ]] || fail 'duplicate file identity'; done
        for prior in "${roots[@]}"; do [[ $prior != "$root" ]] || fail 'duplicate file root'; done
        path=/etc/systemd/system/jarvis-files-$id.service
        [[ ! -e $path && ! -L $path ]] || fail 'unmanaged watcher unit'
        ids+=("$id"); roots+=("$root")
    done
    command -v cc >/dev/null || fail 'C compiler required to build the libsystemd adapter'
    if [[ ! -f /usr/include/systemd/sd-journal.h ]]; then
        echo 'Installing the libsystemd development headers (runtime already supplied by Ubuntu).'
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends libsystemd-dev
    fi
    tmp=$(mktemp -d); trap 'rm -rf -- "$tmp"' EXIT
    # Only a library adapter is compiled, once. No dependency build or tests.
    cc -std=c17 -O2 -Wall -Wextra -Werror "$source" -lsystemd -o "$tmp/journal-reader"
    install -m 755 -o root -g root "$tmp/journal-reader" "$home/journal-reader"
    install -m 644 -o root -g root "$argfile" "$home/watchexec.args"
    install -m 700 -o root -g root "$0" "$home/native-guest.sh"
    printf '%s\n' "${ids[@]}" > "$home/files.conf"
    install -d -m 755 "$(dirname "$journal_config")" "$(dirname "$process_dropin")"
    cat > "$journal_config" <<CONF
[Journal]
Storage=persistent
SplitMode=uid
RateLimitIntervalSec=0
SystemMaxUse=64M
SystemMaxFileSize=8M
RuntimeMaxUse=32M
MaxRetentionSec=7day
ForwardToSyslog=no
ForwardToKMsg=no
ForwardToConsole=no
ForwardToWall=no
CONF
    cat > "$process_dropin" <<CONF
[Unit]
PartOf=jarvis-collection.target
CONF
    local wants=jarvis-native-process.service
    for index in "${!ids[@]}"; do
        id=${ids[$index]}; root=${roots[$index]}
        wants+=" jarvis-files-$id.service"
        cat > "/etc/systemd/system/jarvis-files-$id.service" <<UNIT
# Menu Nook owned Watchexec unit
[Unit]
Description=Jarvis enrolled filesystem source $id
PartOf=jarvis-collection.target
After=local-fs.target
[Service]
Type=simple
User=$uid
WorkingDirectory=$root
ExecCondition=+$home/native-guest.sh check
ExecStart=$home/watchexec @$home/watchexec.args --watch $root --workdir $root
StandardInput=null
StandardOutput=journal
StandardError=null
LogNamespace=jarvis-files
SyslogLevelPrefix=false
NoNewPrivileges=true
UMask=0077
Restart=on-failure
RestartSec=5
UNIT
    done
    cat > "$collection_target" <<UNIT
# Menu Nook owned collection target
[Unit]
Description=Jarvis independent WSL collection
Wants=$wants
[Install]
WantedBy=multi-user.target
UNIT
    chmod 644 "$collection_target" "$process_dropin" "$journal_config"
    for id in "${ids[@]}"; do chmod 644 "/etc/systemd/system/jarvis-files-$id.service"; done
    systemctl daemon-reload
    systemctl disable jarvis-native-process.service
    systemctl enable jarvis-collection.target
    if check_profile; then
        systemctl start jarvis-collection.target
        for id in "${ids[@]}"; do systemctl is-active "jarvis-files-$id.service"; done
    fi
    echo "Independent Watchexec units installed: ${#ids[@]}. Native journal retention: 64 MiB, up to seven days."
}
case "${1:-}" in
preflight) preflight ;;
check) check_profile ;;
install-files) shift; install_files "$@" ;;
install-watchexec)
    archive=$2
    # Do not replace an existing executable or symlink.
    dest=$home/watchexec
    [[ -d $home && ! -L $home && -f $home/owner.conf && $(stat -c %u "$home") == 0 ]] || fail 'owned native installation required'
    digest=21839e9840ef592b4d571885ccbd692f54ae5bd4231f3caf29fcf31fa7723afe
    if [[ -e $dest || -L $dest ]]; then fail 'existing Watchexec; explicit removal required'; fi
    tmp=$(mktemp -d); trap 'rm -rf -- "$tmp"' EXIT
    cp -- "$archive" "$tmp/package.tar.xz"
    echo "$digest  $tmp/package.tar.xz" | sha256sum -c --status || fail 'Watchexec digest mismatch'
    tar -xf "$tmp/package.tar.xz" -C "$tmp"
    mapfile -t bins < <(find "$tmp" -type f -name watchexec)
    [[ ${#bins[@]} == 1 ]] || fail 'unexpected Watchexec layout'
    install -m 755 -o root -g root "${bins[0]}" "$dest"
    chmod 711 "$home"
    "$dest" --version ;;
install)
    preflight
    shift
    archive=$1; profile=$2; expected=$3; spool=$4; uid=$5; shift 5
    [[ $# -ge 1 && $# -le 8 && $uid =~ ^[1-9][0-9]{0,9}$ && $uid -le 4294967295 ]] || fail 'invalid enrollment'
    [[ $profile == /mnt/*/profile.json && $spool == /mnt/* && $expected =~ ^[a-f0-9]{64}$ ]] || fail 'invalid profile or spool'
    [[ -f $profile && ! -L $profile && -d $spool && ! -L $spool && -f $(dirname "$profile")/guest-collection.paused ]] || fail 'fresh paused profile required'
    echo "$expected  $profile" | sha256sum -c --status || fail 'profile changed'
    for root in "$@"; do
        [[ $root =~ ^/home/([A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+$ && -d $root && $(realpath -- "$root") == "$root" ]] || fail 'invalid root'
    done
    install -d -m 700 "$home"
    cp -- "$archive" "$home/package.tar.gz"
    echo 'e88691c5f05a2a61aba58974a080603050b924c7f13ecc06f3d05172feb05f59  '"$home/package.tar.gz" | sha256sum -c --status || fail 'Tetragon digest mismatch'
    mkdir "$home/package"; tar -xf "$home/package.tar.gz" -C "$home/package"; rm "$home/package.tar.gz"
    mapfile -t bins < <(find "$home/package" -type f -name tetragon)
    mapfile -t libraries < <(find "$home/package" -type f -name 'bpf_execve*.o' -printf '%h\n' | sort -u)
    [[ ${#bins[@]} == 1 && ${#libraries[@]} == 1 ]] || fail 'unexpected Tetragon layout'
    printf '%s\n' "$profile" "$expected" "$spool" "$uid" "${bins[0]}" "${libraries[0]}" "$@" > "$home/owner.conf"
    install -m 700 -o root -g root "$0" "$home/native-guest.sh"
    cat > "$unit" <<UNIT
[Unit]
Description=Jarvis owned Tetragon process export
After=local-fs.target
[Service]
Type=simple
ExecStart=$home/native-guest.sh run
Restart=on-failure
RestartSec=10
TimeoutStopSec=30
UMask=0077
[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
    # Do not start before explicit owner maintenance completion.
    systemctl enable jarvis-native-process.service ;;
run)
    mapfile -t config < "$home/owner.conf"
    profile=${config[0]}; expected=${config[1]}; spool=${config[2]}; uid=${config[3]}; exe=${config[4]}; library=${config[5]}
    [[ ! -e $(dirname "$profile")/guest-collection.paused && ! -L $(dirname "$profile")/guest-collection.paused ]] || exit 0
    [[ -f $profile && ! -L $profile && -d $spool && ! -L $spool ]] || fail 'profile or export unavailable'
    echo "$expected  $profile" | sha256sum -c --status || fail 'profile changed; reprovision explicitly'
    boot=$(cat /proc/sys/kernel/random/boot_id); pid=$(stat -Lc %i /proc/self/ns/pid); mnt=$(stat -Lc %i /proc/self/ns/mnt)
    [[ $boot =~ ^[a-f0-9-]{36}$ && $pid =~ ^[0-9]+$ && $mnt =~ ^[0-9]+$ ]] || fail 'namespace identity unavailable'
    dest="$spool/${boot}_${pid}_${mnt}"
    if [[ ! -d $dest ]]; then
        count=$(find "$spool" -mindepth 1 -maxdepth 1 -type d | wc -l)
        [[ $count -lt 8 ]] || fail 'export epoch capacity reached'
        mkdir -- "$dest"
    fi
    [[ ! -L $dest ]] || fail 'linked export directory'
    for f in "$dest"/events*.jsonl; do [[ ! -L $f ]] || fail 'linked export file'; done
    # JSON/CEL literals are composed only from root-validated ASCII paths and numeric IDs.
    allow=; masks=
    fields='process.exec_id,process.parent_exec_id,process.pid,process.uid,process.binary,process.cwd,process.ns.pid.inum,process.ns.mnt.inum,parent.exec_id'
    for name in process_exec process_exit; do
        p="$name.process"; scope=
        for root in "${config[@]:6}"; do
            [[ $root =~ ^/home/([A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+$ ]] || fail 'invalid configured root'
            [[ -z $scope ]] || scope+=' || '
            printf -v expression '(%s.cwd == \\"%s\\" || %s.cwd.startsWith(\\"%s/\\"))' "$p" "$root" "$p" "$root"
            scope+="$expression"
        done
        event=${name^^}; extra=; [[ $name != process_exit ]] || extra=',status,signal,time'
        printf -v line '{"event_set":["%s"],"cel_expression":["%s.uid == %su && %s.ns.pid.inum == %su && %s.ns.mnt.inum == %su && (%s)"]}' "$event" "$p" "$uid" "$p" "$pid" "$p" "$mnt" "$scope"
        allow+="$line"$'\n'
        printf -v line '{"event_set":["%s"],"fields":"%s%s","action":"INCLUDE"}' "$event" "$fields" "$extra"
        masks+="$line"$'\n'
    done
    # exec replaces the one-shot adapter. There is no shell supervisor loop.
    exec "$exe" --bpf-lib "$library" --bpf-dir jarvis-native-process \
      --server-address= --health-server-address= --metrics-server= --gops-address= --pprof-address= \
      --enable-process-environment-variables=false --enable-process-ns=true --enable-k8s-api=false --enable-cri=false \
      --export-filename "$dest/events.jsonl" --export-file-max-size-mb=8 --export-file-max-backups=3 \
      --export-allowlist "$allow" --export-denylist= --field-filters "$masks" ;;
remove)
    remove_files
    if [[ -e $unit || -L $unit ]]; then
        [[ -f $unit && ! -L $unit ]] && grep -Fxq "ExecStart=$home/native-guest.sh run" "$unit" || fail 'unmanaged unit'
        systemctl disable --now jarvis-native-process.service; rm -- "$unit"; systemctl daemon-reload
    fi
    if [[ -e $home || -L $home ]]; then
        [[ -d $home && ! -L $home && $(stat -c %u "$home") == 0 ]] || fail 'unmanaged native directory'
        rm -rf -- "$home"
    fi ;;
*) fail 'unknown action' ;;
esac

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
case "${1:-}" in
preflight) preflight ;;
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

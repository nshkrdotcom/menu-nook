#!/usr/bin/env bash
# Explicit, separate owner operation. Does not enable desktop capture or change
# the Windows profile. Guest authorization is checked against its exact opt-in.
set -euo pipefail
if [[ $# != 2 || $1 != /* || ! $2 =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$ ]]; then
    echo 'Usage: install-guest.bash /mnt/c/.../Jarvis distribution' >&2
    exit 2
fi
if [[ $(id -u) == 0 ]]; then
    echo 'Run as the ordinary WSL user, not root.' >&2
    exit 2
fi
systemctl --user show-environment >/dev/null
cd "$(dirname "$0")"
sudo install -d -o root -g root -m 755 /usr/local/lib/jarvis
sudo install -o root -g root -m 644 guest_collector.py /usr/local/lib/jarvis/guest_collector.py
/usr/bin/python3 /usr/local/lib/jarvis/guest_collector.py --profile "$1" --distro "$2" configure
umask 077
mkdir -p "$HOME/.config/systemd/user"
cat > "$HOME/.config/systemd/user/jarvis-guest-collector.service" <<'UNIT'
[Unit]
Description=Jarvis independently authorized WSL metadata collector

[Service]
Type=simple
ExecStart=/usr/bin/python3 /usr/local/lib/jarvis/guest_collector.py --service
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=true

[Install]
WantedBy=default.target
UNIT
systemctl --user daemon-reload
systemctl --user enable jarvis-guest-collector.service
systemctl --user restart jarvis-guest-collector.service
systemctl --user is-active jarvis-guest-collector.service

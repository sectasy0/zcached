#!/usr/bin/env bash
# Builds zcached from this checkout and installs it as a systemd service.
# Set ZIG_PATH to use a Zig compiler that is not on PATH.
set -euo pipefail

NAME="zcached"
LIB_DIR="/var/lib/$NAME"
LOG_DIR="/var/log/$NAME"
CONFIG_DIR="/etc/$NAME"
CONFIG_FILE="$CONFIG_DIR/$NAME.conf.zon"
BIN_DIR="/usr/bin"
SERVICE_FILE="/etc/systemd/system/$NAME.service"

fail() {
    echo "[error] $*" >&2
    exit 1
}

cd "$(dirname "${BASH_SOURCE[0]}")"

[ "$(id -u)" -eq 0 ] || fail "this script must be run as root; run it again with sudo"
command -v systemctl >/dev/null 2>&1 || fail "this script requires systemd"

zig_command="$(command -v "${ZIG_PATH:-zig}")" ||
    fail "Zig was not found; install it or set ZIG_PATH to the compiler"
required_version="$(sed -n 's/.*\.minimum_zig_version = "\([^"]*\)".*/\1/p' build.zig.zon)"
zig_version="$("$zig_command" version)"
[ "$(printf '%s\n' "$required_version" "$zig_version" | sort -V | head -n 1)" = "$required_version" ] ||
    fail "Zig $required_version or newer is required, found $zig_version"

# Build before touching the system, and without leaving root-owned build files.
echo "[$NAME] Compiling with Zig $zig_version"
build=("$zig_command" build -Doptimize=safe)
if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
    runuser -u "$SUDO_USER" -- "${build[@]}"
else
    "${build[@]}"
fi

if ! getent group "$NAME" >/dev/null; then
    echo "[$NAME] Creating system group: $NAME"
    groupadd --system "$NAME"
fi
if ! id -u "$NAME" >/dev/null 2>&1; then
    echo "[$NAME] Creating system user: $NAME"
    useradd --system --gid "$NAME" --home-dir "$LIB_DIR" --shell /sbin/nologin \
        --comment "$NAME service" "$NAME"
fi

echo "[$NAME] Installing files"
install -d -m 750 -o "$NAME" -g "$NAME" "$LIB_DIR" "$LOG_DIR"
install -d -m 750 -o root -g "$NAME" "$CONFIG_DIR"
install -m 755 "zig-out/bin/$NAME" "zig-out/bin/$NAME-cli" "$BIN_DIR/"
if [ -e "$CONFIG_FILE" ]; then
    echo "[$NAME] Keeping the existing configuration: $CONFIG_FILE"
else
    install -m 640 -o root -g "$NAME" "$NAME.conf.zon" "$CONFIG_FILE"
fi

# Relative paths in the configuration are resolved against WorkingDirectory.
cat >"$SERVICE_FILE" <<EOF
[Unit]
Description=zcached in-memory cache server
Documentation=https://github.com/sectasy0/zcached/tree/master/docs
After=network.target

[Service]
Type=simple
ExecStart=$BIN_DIR/$NAME --config-path $CONFIG_FILE --log-path $LOG_DIR/$NAME.log
WorkingDirectory=$LIB_DIR
User=$NAME
Group=$NAME
UMask=0077
Restart=on-failure
# Leaves time to save a snapshot and flush the append-only file.
TimeoutStopSec=60
LimitNOFILE=65535

ProtectSystem=strict
ReadWritePaths=$LIB_DIR $LOG_DIR
PrivateTmp=yes
PrivateDevices=yes
ProtectHome=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
NoNewPrivileges=yes
CapabilityBoundingSet=
MemoryDenyWriteExecute=yes
RestrictRealtime=yes
RestrictNamespaces=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload

echo "[$NAME] Installed. Review $CONFIG_FILE, then start the service with:"
echo "    systemctl enable --now $NAME"

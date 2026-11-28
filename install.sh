#!/usr/bin/env bash
#
# install.sh — Install controlled-system-update auto-mode
# Sets up the script, config, and systemd timer/service
#
# Usage: sudo bash install.sh
# License: MIT
#
set -euo pipefail

INSTALL_PREFIX="${INSTALL_PREFIX:-/usr/local}"
CONFIG_DIR="/etc/controlled-system-update"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "=== Controlled System Update Installer ==="
echo

# Check root
if [[ $EUID -ne 0 ]]; then
    echo "ERROR: Must run as root (use sudo)"
    exit 1
fi

# 1. Install the script
echo "[1/5] Installing auto-update.sh to ${INSTALL_PREFIX}/bin/"
install -Dm755 "${SCRIPT_DIR}/scripts/auto-update.sh" "${INSTALL_PREFIX}/bin/auto-update.sh"
echo "  -> Installed ${INSTALL_PREFIX}/bin/auto-update.sh"

# 2. Install config — preserve existing configuration during reinstall
echo "[2/5] Installing configuration"

install -d -m 700 "$CONFIG_DIR"

if [[ -e "${CONFIG_DIR}/auto-update.conf" ]]; then
    # Existing config found — preserve it, install new template as .dist
    install -m 600 \
        "${SCRIPT_DIR}/config/auto-update.conf" \
        "${CONFIG_DIR}/auto-update.conf.dist"

    chmod 600 "${CONFIG_DIR}/auto-update.conf"

    echo "  -> Existing configuration preserved"
    echo "  -> New template installed as auto-update.conf.dist"
else
    install -m 600 \
        "${SCRIPT_DIR}/config/auto-update.conf" \
        "${CONFIG_DIR}/auto-update.conf"

    echo "  -> Installed new configuration"
fi

echo "  -> EDIT ${CONFIG_DIR}/auto-update.conf to set your Telegram bot token and chat ID!"

# 3. Install systemd units
echo "[3/5] Installing systemd units"
install -Dm644 "${SCRIPT_DIR}/systemd/controlled-system-update.service" \
    /etc/systemd/system/controlled-system-update.service
if [[ "$INSTALL_PREFIX" != "/usr/local" ]]; then
    sed -i "s|^ExecStart=/usr/local/bin/auto-update.sh$|ExecStart=${INSTALL_PREFIX}/bin/auto-update.sh|" \
        /etc/systemd/system/controlled-system-update.service
fi
install -Dm644 "${SCRIPT_DIR}/systemd/controlled-system-update.timer" \
    /etc/systemd/system/controlled-system-update.timer
systemctl daemon-reload
echo "  -> Installed service + timer"

# 4. Create log and state directories
echo "[4/5] Creating log and state directories"
install -d -m 750 /var/log/controlled-system-update
install -d -m 750 /var/lib/controlled-system-update
echo "  -> /var/log/controlled-system-update/"
echo "  -> /var/lib/controlled-system-update/"

# 5. Enable and restart timer (restart picks up any OnCalendar schedule changes)
echo "[5/5] Enabling timer"
systemctl enable controlled-system-update.timer
systemctl restart controlled-system-update.timer
echo "  -> Timer enabled and restarted"

echo
echo "=== Installation Complete ==="
echo
echo "Next steps:"
echo "  1. Edit ${CONFIG_DIR}/auto-update.conf — set TG_BOT_TOKEN and TG_CHAT_ID"
echo "  2. Test via systemd (preferred): sudo systemctl start controlled-system-update.service"
echo "     Or dry-test without reboot:   sudo REBOOT_MODE=never ${INSTALL_PREFIX}/bin/auto-update.sh"
echo "  3. Check timer:     systemctl status controlled-system-update.timer"
echo "  4. View logs:       journalctl -u controlled-system-update -f"
echo "  5. Check next run:  systemctl list-timers controlled-system-update"
echo
echo "To uninstall:"
echo "  systemctl disable --now controlled-system-update.timer"
echo "  rm -f ${INSTALL_PREFIX}/bin/auto-update.sh"
echo "  rm -f /etc/systemd/system/controlled-system-update.{service,timer}"
echo "  systemctl daemon-reload"

#!/usr/bin/env bash
#
# controlled-system-update: Automatic system update script
# Updates: OS packages, Snap, Docker images, Hermes Agent, Hermes external
#          skills, Python/uv tools, npm globals
# Notifies Telegram ONLY on failure (silent on success)
#
# Part of: https://github.com/Green-Needle-Tech/controlled-system-update
# License: MIT
# Author: Liew Wei Sung (Green-Needle-Tech)
#
set -uo pipefail

# ─── Configuration ───────────────────────────────────────────────────────────

CONFIG_FILE="${CSU_CONFIG:-/etc/controlled-system-update/auto-update.conf}"

# Validate that a root-sourced config/inventory file is owned by uid 0 and not
# writable by group or others. Uses `stat -L` so symlinks are checked against
# their target, and fails CLOSED if stat cannot inspect the file.
validate_root_config_file() {
    local file="$1"
    local file_uid file_mode

    if ! file_uid="$(stat -L -c '%u' "$file" 2>/dev/null)" || [[ ! "$file_uid" =~ ^[0-9]+$ ]]; then
        printf 'ERROR: Cannot inspect ownership of %s\n' "$file" >&2
        return 1
    fi
    if ! file_mode="$(stat -L -c '%a' "$file" 2>/dev/null)" || [[ ! "$file_mode" =~ ^[0-7]+$ ]]; then
        printf 'ERROR: Cannot inspect permissions of %s\n' "$file" >&2
        return 1
    fi

    if [[ "$file_uid" != "0" ]]; then
        printf 'ERROR: %s must be owned by root\n' "$file" >&2
        return 1
    fi

    if (( 8#$file_mode & 8#022 )); then
        printf 'ERROR: %s must not be writable by group or others\n' "$file" >&2
        return 1
    fi

    return 0
}

# Preserve explicit environment overrides so precedence matches SPEC.md §3.2:
#   environment > config file > built-in default
_CSU_CONFIG_KEYS=(
    TG_BOT_TOKEN TG_CHAT_ID HOSTNAME_LABEL NOTIFY_LEVEL NOTIFY_IMMEDIATE
    UPDATE_DOCKER UPDATE_HERMES UPDATE_SNAP UPDATE_NPM UPDATE_PYTHON UPDATE_HINDSIGHT
    INCLUDE_PHASED_UPDATES PKG_HOLDS REBOOT_MODE REBOOT_DELAY
    DIST_UPGRADE AUTO_REMOVE LOG_RETENTION_DAYS
    HERMES_CLI HERMES_USER_HOME HERMES_HOME HERMES_USER
    HERMES_UPDATE_TIMEOUT HERMES_UPDATE_FAIL_THRESHOLD HERMES_STATE_DIR
    HERMES_GATEWAY_RESTART_TIMEOUT HERMES_SKILLS_MODE HERMES_SKILLS_AUDIT
    HERMES_SKILLS_SCOPE HERMES_SKILLS_TIMEOUT
    HINDSIGHT_VENV_PY HINDSIGHT_SERVICE HINDSIGHT_URL HINDSIGHT_STARTUP_TIMEOUT
    APT_TIMEOUT DOCKER_TIMEOUT SNAP_TIMEOUT NPM_TIMEOUT PYTHON_TIMEOUT
    DIAGNOSTIC_ENABLED LOG_DIR LOG_FILE LOCK_FILE SKILLS_INVENTORY_FILE
)
declare -A _CSU_ENV_OVERRIDES=()
for _csu_key in "${_CSU_CONFIG_KEYS[@]}"; do
    if [[ -v "$_csu_key" ]]; then
        _CSU_ENV_OVERRIDES["$_csu_key"]="${!_csu_key}"
    fi
done

# Load config if it exists — source directly (no set -a; secrets should not
# be exported to every child process like apt, docker, git, npm, etc.)
if [[ -f "$CONFIG_FILE" ]]; then
    validate_root_config_file "$CONFIG_FILE" || exit 1
    # shellcheck source=/dev/null
    source "$CONFIG_FILE"
fi

# Re-apply explicit environment overrides over config-file values
for _csu_key in "${!_CSU_ENV_OVERRIDES[@]}"; do
    printf -v "$_csu_key" '%s' "${_CSU_ENV_OVERRIDES[$_csu_key]}"
done
unset _csu_key _CSU_ENV_OVERRIDES _CSU_CONFIG_KEYS

# Telegram settings (can be overridden in config or env)
TG_BOT_TOKEN="${TG_BOT_TOKEN:-}"
TG_CHAT_ID="${TG_CHAT_ID:-}"
HOSTNAME_LABEL="${HOSTNAME_LABEL:-$(hostname -s)}"

# Paths and privilege (Hermes deployment profile)
# Hermes may be installed for root or for a regular user (e.g. /home/ubuntu).
# All paths are auto-detected at runtime; any value set in the config
# file or environment takes precedence over detection.
#
# Detection order:
#   HERMES_CLI:       config/env -> `hermes` on PATH -> common install locations
#   HERMES_USER_HOME: config/env -> user owning the running gateway process
#                     -> user configured on hermes-gateway.service
#                     -> user owning the CLI binary -> /root
#   HERMES_HOME:      config/env -> ${HERMES_USER_HOME}/.hermes
#   HERMES_USER:      config/env -> owner of ${HERMES_USER_HOME} -> root
#
# Privilege drop: when this script runs as root but Hermes is owned by a
# regular user, all hermes invocations run as that user via runuser(1).
# Running git as root inside a user-owned checkout triggers git's
# "dubious ownership" protection (safe.directory); running as the owner
# avoids it entirely without weakening git's security defaults.
detect_hermes_cli() {
    local candidate
    if command -v hermes &>/dev/null; then
        command -v hermes
        return 0
    fi
    for candidate in \
        /usr/local/bin/hermes \
        /usr/bin/hermes \
        /opt/hermes/bin/hermes \
        /root/.local/bin/hermes \
        /home/*/.local/bin/hermes \
        /usr/local/lib/hermes-agent/venv/bin/hermes \
        /root/.hermes/hermes-agent/venv/bin/hermes \
        /home/*/.hermes/hermes-agent/venv/bin/hermes; do
        if [[ -x "$candidate" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

# Resolve the home directory of a UID via getent passwd
home_of_uid() {
    local uid="$1"
    if [[ -n "$uid" ]] && command -v getent &>/dev/null; then
        getent passwd "$uid" 2>/dev/null | cut -d: -f6
    fi
}

# Resolve the home directory of a username via getent passwd
home_of_user() {
    local user="$1"
    if [[ -n "$user" ]] && command -v getent &>/dev/null; then
        getent passwd "$user" 2>/dev/null | cut -d: -f6
    fi
}

detect_hermes_user_home() {
    local cli="$1" uid home gw_pid svc_user
    # Strongest signal: the user the actual gateway interpreter process runs as.
    # Match the interpreter invocation rather than loose `hermes.*gateway` so
    # unrelated shells or log tails cannot skew user detection.
    while IFS= read -r gw_pid; do
        [[ -z "$gw_pid" ]] && continue
        uid="$(ps -o uid= -p "$gw_pid" 2>/dev/null | tr -d ' ' || true)"
        home="$(home_of_uid "$uid")"
        if [[ -n "$home" ]]; then
            printf '%s\n' "$home"
            return 0
        fi
    done < <(
        pgrep -f 'hermes_cli\.main[[:space:]]+gateway[[:space:]]+run' 2>/dev/null || true
        pgrep -f 'venv/bin/python.*gateway[[:space:]]+run' 2>/dev/null || true
    )

    # Next signal: User= configured on the system hermes-gateway.service unit
    if command -v systemctl &>/dev/null && systemctl cat hermes-gateway.service &>/dev/null; then
        svc_user="$(systemctl show -p User --value hermes-gateway.service 2>/dev/null || true)"
        if [[ -n "$svc_user" ]]; then
            home="$(home_of_user "$svc_user")"
            if [[ -n "$home" ]]; then
                printf '%s\n' "$home"
                return 0
            fi
        fi
    fi

    # Fall back to the user owning the CLI binary (following symlinks to the
    # real installation when /usr/local/bin/hermes points into a user venv)
    uid="$(stat -L -c '%u' "$cli" 2>/dev/null || stat -c '%u' "$cli" 2>/dev/null || true)"
    home="$(home_of_uid "$uid")"
    if [[ -n "$home" ]]; then
        printf '%s\n' "$home"
        return 0
    fi
    return 1
}

if [[ -z "${HERMES_CLI:-}" ]]; then
    HERMES_CLI="$(detect_hermes_cli)" || HERMES_CLI=""
fi

if [[ -z "${HERMES_USER_HOME:-}" ]]; then
    HERMES_USER_HOME=""
    if [[ -n "$HERMES_CLI" ]]; then
        HERMES_USER_HOME="$(detect_hermes_user_home "$HERMES_CLI")" || HERMES_USER_HOME=""
    fi
    if [[ -z "$HERMES_USER_HOME" ]]; then
        HERMES_USER_HOME="/root"
    fi
fi

if [[ -z "${HERMES_HOME:-}" ]]; then
    HERMES_HOME="${HERMES_USER_HOME}/.hermes"
fi

# Resolve the user Hermes runs as. When this script runs as root (e.g. via
# the systemd service) but Hermes is installed for a regular user, hermes
# commands must run as that user: git refuses to operate on a repo owned
# by a different user ("dubious ownership") and `hermes update` runs git
# inside the installation checkout.
if [[ -z "${HERMES_USER:-}" ]]; then
    HERMES_USER=""
    if [[ -n "$HERMES_USER_HOME" ]]; then
        HERMES_USER="$(stat -c '%U' "$HERMES_USER_HOME" 2>/dev/null || true)"
    fi
    if [[ -z "$HERMES_USER" || "$HERMES_USER" == "UNKNOWN" ]]; then
        HERMES_USER="root"
    fi
fi

HERMES_UID="$(id -u "$HERMES_USER" 2>/dev/null || printf '0')"
[[ "$HERMES_UID" =~ ^[0-9]+$ ]] || HERMES_UID=0

# runuser wrapper: run a command as $HERMES_USER when privilege drop is
# needed. As root with a non-root HERMES_USER, uses runuser -u (no PAM
# password prompt). Otherwise runs the command directly.
hermes_privileged_cmd() {
    if [[ $EUID -eq 0 && "$HERMES_USER" != "root" ]] && command -v runuser &>/dev/null; then
        runuser -u "$HERMES_USER" -- "$@"
    else
        "$@"
    fi
}

# Build env(1) key=value arguments for Hermes commands:
# - HOME and HERMES_HOME
# - PATH including user-local bins (~/.local/bin, ~/.hermes/node/bin) because
#   systemd's default PATH omits them and `hermes update` invokes uv/node/npm
# - XDG_RUNTIME_DIR and DBUS_SESSION_BUS_ADDRESS when the user's systemd
#   session bus exists, so `systemctl --user` works from root-run systemd units
hermes_env_args() {
    local extra_path="" dir
    for dir in \
        "${HERMES_USER_HOME}/.local/bin" \
        "${HERMES_HOME}/node/bin" \
        "${HERMES_USER_HOME}/.volta/bin" \
        "${HERMES_USER_HOME}/.bun/bin" \
        "${HERMES_USER_HOME}/.cargo/bin"; do
        if [[ -d "$dir" ]]; then
            extra_path="${extra_path:+${extra_path}:}${dir}"
        fi
    done

    local merged_path="${extra_path:+${extra_path}:}${PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
    printf '%s\n' \
        "HOME=${HERMES_USER_HOME}" \
        "HERMES_HOME=${HERMES_HOME}" \
        "PATH=${merged_path}"

    local runtime_dir="/run/user/${HERMES_UID}"
    if [[ -d "$runtime_dir" ]]; then
        printf '%s\n' "XDG_RUNTIME_DIR=${runtime_dir}"
        if [[ -S "${runtime_dir}/bus" ]]; then
            printf '%s\n' "DBUS_SESSION_BUS_ADDRESS=unix:path=${runtime_dir}/bus"
        fi
    fi
}

HERMES_UPDATE_TIMEOUT="${HERMES_UPDATE_TIMEOUT:-1800}"

# Consecutive hermes-update failures before git-repair escalation (0 = never).
# Repeated identical failures (e.g. corrupted git object database: "BUG:
# builtin/pack-objects.c ... should_include_obj") never self-heal by retrying.
HERMES_UPDATE_FAIL_THRESHOLD="${HERMES_UPDATE_FAIL_THRESHOLD:-3}"

# Persistent state directory for cross-run counters.
HERMES_STATE_DIR="${HERMES_STATE_DIR:-/var/lib/controlled-system-update}"

# Hermes external skill update mode
# off:    do nothing
# check:  report available external skill updates without installing
# update: update all provenance-tracked external skills
HERMES_SKILLS_MODE="${HERMES_SKILLS_MODE:-check}"
HERMES_SKILLS_AUDIT="${HERMES_SKILLS_AUDIT:-true}"
HERMES_SKILLS_SCOPE="${HERMES_SKILLS_SCOPE:-all}"
HERMES_SKILLS_TIMEOUT="${HERMES_SKILLS_TIMEOUT:-600}"

# Optional inventory of required GitHub skills (for verification only)
# Populated from /etc/controlled-system-update/hermes-skills.conf if present
HERMES_REQUIRED_GITHUB_SKILLS=()

# Load optional skill inventory file if present (validated identically to CONFIG_FILE)
SKILLS_INVENTORY_FILE="${SKILLS_INVENTORY_FILE:-/etc/controlled-system-update/hermes-skills.conf}"
if [[ -f "$SKILLS_INVENTORY_FILE" ]]; then
    validate_root_config_file "$SKILLS_INVENTORY_FILE" || exit 1
    # shellcheck source=/dev/null
    source "$SKILLS_INVENTORY_FILE"
fi

# Per-phase command timeouts (seconds) — guarantees SPEC.md §4.1 #3 (no phase
# can hang indefinitely on a stalled mirror, registry, or package lock).
APT_TIMEOUT="${APT_TIMEOUT:-1800}"
DOCKER_TIMEOUT="${DOCKER_TIMEOUT:-900}"
SNAP_TIMEOUT="${SNAP_TIMEOUT:-600}"
NPM_TIMEOUT="${NPM_TIMEOUT:-600}"
PYTHON_TIMEOUT="${PYTHON_TIMEOUT:-600}"

# Logging
LOG_DIR="${LOG_DIR:-/var/log/controlled-system-update}"
LOG_FILE="${LOG_FILE:-${LOG_DIR}/auto-update-$(date +%Y%m%d-%H%M%S).log}"
LAST_LOG="${LOG_DIR}/last-run.log"

# Package holds (space-separated list to exclude from upgrades)
PKG_HOLDS="${PKG_HOLDS:-}"

# Reboot policy:
#   always   — compulsory reboot after every run (default since v4.0.0)
#   required — reboot only when /run/reboot-required is present
#   never    — never schedule a reboot (useful for manual dry tests)
REBOOT_MODE="${REBOOT_MODE:-always}"

# Delay (in minutes) before reboot — gives time to cancel if needed
# Use `shutdown -c` to cancel a scheduled reboot
REBOOT_DELAY="${REBOOT_DELAY:-5}"

# Whether to run dist-upgrade (can remove packages — riskier)
DIST_UPGRADE="${DIST_UPGRADE:-false}"

# Whether to run apt-get autoremove — opt-in for safety
AUTO_REMOVE="${AUTO_REMOVE:-false}"

# Log retention: delete log files older than N days (0 = disable cleanup)
LOG_RETENTION_DAYS="${LOG_RETENTION_DAYS:-30}"

# Whether to update Docker images
UPDATE_DOCKER="${UPDATE_DOCKER:-true}"

# Whether to update Hermes Agent
UPDATE_HERMES="${UPDATE_HERMES:-true}"

# Whether to update Snap packages
UPDATE_SNAP="${UPDATE_SNAP:-true}"

# Whether to update npm global packages — opt-in (not OS maintenance)
UPDATE_NPM="${UPDATE_NPM:-false}"

# Whether to update Python/uv tools — opt-in (not OS maintenance)
UPDATE_PYTHON="${UPDATE_PYTHON:-false}"

# Whether to update the Hindsight memory server (pip packages in the Hermes
# venv + service restart) — opt-in. Hindsight is NOT in hermes-agent's
# lockfile (installed manually via pip into the shared venv), so `hermes
# update` never touches it. Upgrades can break the torch/sentence-transformers
# stack (see 2026-09-21 incident), which is why this stays opt-in and
# self-verifies + rolls back on failure.
UPDATE_HINDSIGHT="${UPDATE_HINDSIGHT:-false}"
HINDSIGHT_VENV_PY="${HINDSIGHT_VENV_PY:-/usr/local/lib/hermes-agent/venv/bin/python}"
HINDSIGHT_SERVICE="${HINDSIGHT_SERVICE:-hindsight-api}"
HINDSIGHT_URL="${HINDSIGHT_URL:-http://localhost:8888}"
# Timeout in seconds for the post-restart health/version poll
HINDSIGHT_STARTUP_TIMEOUT="${HINDSIGHT_STARTUP_TIMEOUT:-90}"

# ─── Full Diagnostic ─────────────────────────────────────────────────────────

# Run a comprehensive post-update diagnostic (beyond basic health checks)
DIAGNOSTIC_ENABLED="${DIAGNOSTIC_ENABLED:-true}"

# Timeout for `hermes gateway restart`. This is NOT the skills timeout: the
# gateway drains in-flight agent turns before stopping, so the command can
# legitimately run for many minutes. It must still be bounded, and it must be
# comfortably below the unit's TimeoutStartSec.
HERMES_GATEWAY_RESTART_TIMEOUT="${HERMES_GATEWAY_RESTART_TIMEOUT:-600}"

# Notification policy:
#   error   — notify only on errors (quietest)
#   warning — notify on errors and warnings (default, legacy behaviour)
#   always  — always send a run summary
NOTIFY_LEVEL="${NOTIFY_LEVEL:-warning}"

# Diagnostic report file (written by run_full_diagnostic)
DIAGNOSTIC_REPORT="${LOG_DIR}/diagnostic-report.txt"

# ─── Platform detection ──────────────────────────────────────────────────────
#
# Supported: Debian/Ubuntu on amd64 and arm64, Ubuntu 22.04 through 26.04 LTS
# (Resolute Raccoon) and later. Everything below is derived at runtime — the
# script must never assume x86_64, a specific apt generation, or GNU coreutils
# (Ubuntu 25.10+ ships Rust uutils coreutils by default).

OS_ID="$(. /etc/os-release 2>/dev/null && printf '%s' "${ID:-unknown}")"
OS_VERSION_ID="$(. /etc/os-release 2>/dev/null && printf '%s' "${VERSION_ID:-0}")"
OS_CODENAME="$(. /etc/os-release 2>/dev/null && printf '%s' "${VERSION_CODENAME:-unknown}")"
HOST_ARCH="$(uname -m)"
if command -v dpkg &>/dev/null; then
    DPKG_ARCH="$(dpkg --print-architecture 2>/dev/null || printf 'unknown')"
else
    DPKG_ARCH="unknown"
fi

# apt major generation. Ubuntu 26.04 ships apt 3.x (new solver3 resolver,
# columnar output, `apt history-undo`). apt-get remains the stable scripting
# interface in both generations, which is why every call below uses apt-get.
APT_MAJOR=0
if command -v apt-get &>/dev/null; then
    APT_MAJOR="$(apt-get --version 2>/dev/null | awk 'NR==1 {split($2, v, "."); print v[1]}')"
    [[ "$APT_MAJOR" =~ ^[0-9]+$ ]] || APT_MAJOR=0
fi

# Phased updates: Ubuntu rolls some updates out to a fraction of machines.
# A fleet that silently diverges is harder to reason about than one that
# takes phased updates uniformly, but forcing them is a policy choice.
INCLUDE_PHASED_UPDATES="${INCLUDE_PHASED_UPDATES:-false}"

# Common apt-get options for every invocation in this script:
# - preserve local conffiles non-interactively
# - wait up to 180s if apt-daily / unattended-upgrades holds the dpkg lock
# - bound slow/hung mirrors with retries + 30s per-request timeouts
apt_opts() {
    printf '%s\n' \
        -o Dpkg::Options::=--force-confdef \
        -o Dpkg::Options::=--force-confold \
        -o Dpkg::Use-Pty=0 \
        -o DPkg::Lock::Timeout=180 \
        -o Acquire::Retries=3 \
        -o Acquire::http::Timeout=30 \
        -o Acquire::https::Timeout=30
    if [[ "$INCLUDE_PHASED_UPDATES" == "true" ]]; then
        printf '%s\n' -o APT::Get::Always-Include-Phased-Updates=true
    fi
}

# Reboot marker. /var/run is a symlink to /run on every modern systemd
# distribution, but checking both is free and survives odd images.
reboot_is_required() {
    [[ -f /run/reboot-required || -f /var/run/reboot-required ]]
}

# ─── Helpers ─────────────────────────────────────────────────────────────────

# All log output goes to stderr on purpose. Several helpers return data on
# stdout via command substitution (detect_* helpers); logging to stdout
# would splice log lines into that data. main() merges stderr into the log
# file, so nothing is lost.
log() {
    local level="$1"; shift
    local msg="$*"
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    echo "[${ts}] [${level}] ${msg}" >&2
}

log_info()  { log "INFO"  "$@"; }
log_warn()  { log "WARN"  "$@"; }
log_error() { log "ERROR" "$@"; }

# Escape dynamic text for Telegram parse_mode=HTML so characters like `<`, `>`,
# or `&` in command output never cause Telegram HTTP 400 errors that drop alerts.
# Uses POSIX sed (rather than bash ${s//pat/&...}) because Bash 5.2+ enables
# patsub_replacement by default, where unescaped `&` expands to the match.
html_escape() {
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

# Return the current line count of $LOG_FILE (0 if not yet created).
log_line_count() {
    if [[ -r "${LOG_FILE:-}" ]]; then
        wc -l < "$LOG_FILE" 2>/dev/null | tr -d ' '
    else
        printf '0'
    fi
}

# Extract a short single-line excerpt of output appended to $LOG_FILE after line $1.
log_excerpt_since() {
    local start_line="${1:-0}" max_lines="${2:-3}"
    [[ -r "${LOG_FILE:-}" ]] || return 0
    tail -n "+$((start_line + 1))" "$LOG_FILE" 2>/dev/null \
        | grep -v '^[[:space:]]*$' \
        | tail -n "$max_lines" \
        | tr '\n' ' ' \
        | cut -c 1-240 || true
}

# Telegram notification (failure/warning, or summary when NOTIFY_LEVEL=always).
# - Passes bot token via stdin curl config so it never appears in /proc/cmdline.
# - Bounds network calls with connect/max timeouts so flaky networks never stall.
# - Truncates cleanly by character count (safe for UTF-8 emojis).
# - Falls back to plain text if Telegram rejects HTML (HTTP 400), so alerts
#   are never silently dropped.
notify_telegram() {
    local message="$1"
    if [[ -z "$TG_BOT_TOKEN" || -z "$TG_CHAT_ID" ]]; then
        log_warn "Telegram notification skipped: TG_BOT_TOKEN or TG_CHAT_ID not set"
        return 0
    fi

    # Truncate safely by characters (Telegram hard limit is 4096 chars).
    local payload="$message"
    if (( ${#payload} > 3950 )); then
        payload="${payload:0:3900}"$'\n... [truncated — see log file]'
    fi

    local response
    response="$(curl -s -o /dev/null -w '%{http_code}' \
        --connect-timeout 10 \
        --max-time 30 \
        --config - \
        -X POST \
        --data-urlencode "chat_id=${TG_CHAT_ID}" \
        --data-urlencode "text=${payload}" \
        --data-urlencode "parse_mode=HTML" \
        --data-urlencode "disable_web_page_preview=true" \
        <<< "url = \"https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage\"" \
        2>/dev/null || echo "000")"

    # If HTML parsing fails (e.g. truncation cut across a tag), retry as plain text.
    if [[ "$response" == "400" ]]; then
        local plain
        plain="$(printf '%s' "$payload" | sed -E 's/<[^>]*>//g')"
        response="$(curl -s -o /dev/null -w '%{http_code}' \
            --connect-timeout 10 \
            --max-time 30 \
            --config - \
            -X POST \
            --data-urlencode "chat_id=${TG_CHAT_ID}" \
            --data-urlencode "text=${plain}" \
            --data-urlencode "disable_web_page_preview=true" \
            <<< "url = \"https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage\"" \
            2>/dev/null || echo "000")"
    fi

    if [[ "$response" != "200" ]]; then
        log_warn "Telegram notification failed (HTTP ${response})"
    fi
}

# Track errors for final notification
ERRORS=""
add_error() {
    local section="$1"; shift
    local detail="$*"
    local esc_section esc_detail esc_host
    esc_section="$(html_escape "$section")"
    esc_detail="$(html_escape "$detail")"
    esc_host="$(html_escape "$HOSTNAME_LABEL")"
    ERRORS+=$'\n'"<b>[${esc_section}]</b> ${esc_detail}"
    # Immediate critical alert: notify as soon as a high/critical error occurs,
    # not only in the end-of-run summary. Toggle with NOTIFY_IMMEDIATE=false.
    if [[ "${NOTIFY_IMMEDIATE:-true}" == "true" ]]; then
        notify_telegram \
            "<b>🚨 [${esc_host}] CRITICAL</b>"$'\n'"<b>[${esc_section}]</b> ${esc_detail}"$'\n'$'\n'"(Sent immediately; full summary follows at end of run.)"
    fi
}

# Track warnings (non-fatal)
WARNINGS=""
add_warning() {
    local section="$1"; shift
    local detail="$*"
    local esc_section esc_detail
    esc_section="$(html_escape "$section")"
    esc_detail="$(html_escape "$detail")"
    WARNINGS+=$'\n'"<b>[${esc_section}]</b> ${esc_detail}"
}

# ─── Lock management (atomic via flock) ───────────────────────────────────────

LOCK_FILE="${LOCK_FILE:-/var/lock/controlled-system-update.lock}"
LOCK_FD=200

acquire_lock() {
    mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || true
    # Open in append mode (>>) so a blocked second instance never truncates
    # the active holder's lock file before flock -n fails.
    exec 200>>"$LOCK_FILE"
    if ! flock -n "$LOCK_FD"; then
        local lock_real lock_pids=""
        lock_real="$(readlink -f "$LOCK_FILE" 2>/dev/null || printf '%s' "$LOCK_FILE")"
        if command -v lslocks &>/dev/null; then
            lock_pids="$(lslocks -u -n -o PID,PATH 2>/dev/null \
                | awk -v p="$lock_real" '$2 == p {print $1}' \
                | sort -u | tr '\n' ' ' | sed 's/ *$//' || true)"
        fi
        if [[ -z "$lock_pids" && -r "$LOCK_FILE" ]]; then
            lock_pids="$(head -1 "$LOCK_FILE" 2>/dev/null | tr -dc '0-9' || true)"
        fi
        [[ -z "$lock_pids" ]] && lock_pids="unknown"
        log_error "Another update is already running (PID: ${lock_pids})"
        exit 1
    fi
    printf '%s\n' "$$" > "$LOCK_FILE" 2>/dev/null || true
    # flock is automatically released when the process exits — no trap needed
}

# ─── Update functions ────────────────────────────────────────────────────────

# Helper: extract service names from `needrestart -b` output.
# `needrestart -b` emits two-field lines: `NEEDRESTART-SVC: ssh.service`
parse_needrestart_services() {
    awk '/^NEEDRESTART-SVC:/ {print $2}'
}

update_os_packages() {
    log_info "=== OS Package Update ==="

    # Apply package holds if configured (read into array to avoid globbing)
    if [[ -n "$PKG_HOLDS" ]]; then
        log_info "Holding packages: $PKG_HOLDS"
        local -a hold_pkgs=()
        read -ra hold_pkgs <<< "$PKG_HOLDS"
        local pkg
        for pkg in "${hold_pkgs[@]}"; do
            apt-mark hold "$pkg" 2>/dev/null || true
        done
    fi

    local -a apt_flags
    mapfile -t apt_flags < <(apt_opts)

    # Self-heal an interrupted dpkg state (e.g. from an earlier crash or OOM)
    # before running apt-get, otherwise apt-get upgrade aborts immediately.
    if [[ -n "$(dpkg --audit 2>/dev/null || true)" ]]; then
        log_warn "Detected interrupted dpkg state — running dpkg --configure -a"
        if ! timeout --signal=TERM --kill-after=30s "$APT_TIMEOUT" \
            env DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 \
            dpkg --configure -a --force-confdef --force-confold >> "$LOG_FILE" 2>&1; then
            add_error "OS" "dpkg --configure -a failed while recovering interrupted package state"
            log_error "dpkg --configure -a failed"
            return 1
        fi
    fi

    local log_start excerpt
    log_start="$(log_line_count)"
    log_info "Running apt-get update..."
    if ! timeout --signal=TERM --kill-after=30s "$APT_TIMEOUT" \
        env DEBIAN_FRONTEND=noninteractive \
        apt-get update -qq \
        -o DPkg::Lock::Timeout=180 \
        -o Acquire::Retries=3 \
        -o Acquire::http::Timeout=30 \
        -o Acquire::https::Timeout=30 \
        >> "$LOG_FILE" 2>&1; then
        excerpt="$(log_excerpt_since "$log_start" 3)"
        add_error "OS" "apt-get update failed${excerpt:+: ${excerpt}}"
        log_error "apt-get update failed"
        return 1
    fi

    log_start="$(log_line_count)"
    log_info "Running apt-get upgrade (apt ${APT_MAJOR}.x, ${DPKG_ARCH})..."
    # NEEDRESTART_SUSPEND=1 prevents apt's dpkg hook from running needrestart
    # redundantly/interactively; we invoke needrestart cleanly once below.
    if ! timeout --signal=TERM --kill-after=30s "$APT_TIMEOUT" \
        env DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 \
        apt-get upgrade -y \
        "${apt_flags[@]}" \
        >> "$LOG_FILE" 2>&1; then
        excerpt="$(log_excerpt_since "$log_start" 3)"
        add_error "OS" "apt-get upgrade failed${excerpt:+: ${excerpt}}"
        log_error "apt-get upgrade failed"
        if (( APT_MAJOR >= 3 )); then
            # apt 3.x (Ubuntu 26.04+) records transactions and can roll back.
            log_error "Rollback available: apt history-info 0 / sudo apt history-undo 0"
            add_error "OS" "Rollback available on apt 3.x: 'apt history-info 0' then 'sudo apt history-undo 0'"
        fi
        return 1
    fi

    if [[ "$DIST_UPGRADE" == "true" ]]; then
        log_start="$(log_line_count)"
        log_info "Running apt-get dist-upgrade (DIST_UPGRADE=true)..."
        if ! timeout --signal=TERM --kill-after=30s "$APT_TIMEOUT" \
            env DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 \
            apt-get dist-upgrade -y \
            "${apt_flags[@]}" \
            >> "$LOG_FILE" 2>&1; then
            excerpt="$(log_excerpt_since "$log_start" 3)"
            add_error "OS" "apt-get dist-upgrade failed${excerpt:+: ${excerpt}}"
            log_error "apt-get dist-upgrade failed"
            return 1
        fi
    else
        log_info "Skipping dist-upgrade (DIST_UPGRADE=false) — use manual mode for dist-upgrade"
    fi

    if [[ "$AUTO_REMOVE" == "true" ]]; then
        log_info "Running apt-get autoremove (AUTO_REMOVE=true)..."
        if ! timeout --signal=TERM --kill-after=30s "$APT_TIMEOUT" \
            env DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 \
            apt-get autoremove -y \
            -o DPkg::Lock::Timeout=180 \
            >> "$LOG_FILE" 2>&1; then
            add_warning "OS" "apt-get autoremove had issues (non-fatal)"
            log_warn "apt-get autoremove had issues"
        fi
    else
        log_info "Skipping autoremove (AUTO_REMOVE=false)"
    fi

    log_info "Running apt-get autoclean..."
    timeout --signal=TERM --kill-after=30s 300 \
        env DEBIAN_FRONTEND=noninteractive \
        apt-get autoclean -y -o DPkg::Lock::Timeout=180 >> "$LOG_FILE" 2>&1 || true

    # Run needrestart to check for services needing restart after library upgrades
    if command -v needrestart &>/dev/null; then
        log_info "Running needrestart to identify services needing restart..."
        local nr_output
        nr_output="$(timeout --signal=TERM --kill-after=30s 120 needrestart -b 2>/dev/null || true)"
        if [[ -n "$nr_output" ]]; then
            local nr_services
            nr_services="$(printf '%s\n' "$nr_output" | parse_needrestart_services || true)"
            if [[ -n "$nr_services" ]]; then
                log_info "needrestart identified services to restart: $(printf '%s\n' "$nr_services" | tr '\n' ' ')"
                # Restart services via needrestart in automatic non-interactive mode
                timeout --signal=TERM --kill-after=30s 300 \
                    env DEBIAN_FRONTEND=noninteractive \
                    needrestart -r a >> "$LOG_FILE" 2>&1 || true
                log_info "Service restarts completed via needrestart"
            else
                log_info "needrestart: no services need restarting"
            fi
        fi
    else
        log_info "needrestart not installed, skipping service restart check"
    fi

    # Log whether a reboot is required
    if reboot_is_required; then
        local reboot_pkgs=""
        if [[ -f /run/reboot-required.pkgs ]]; then
            reboot_pkgs="$(sort -u /run/reboot-required.pkgs 2>/dev/null | tr '\n' ' ')"
        fi
        log_info "System reboot is required${reboot_pkgs:+ (packages: ${reboot_pkgs})}"
    fi

    log_info "OS package update complete"
}

update_snap_packages() {
    log_info "=== Snap Package Update ==="
    if ! command -v snap &>/dev/null; then
        log_info "Snap not installed, skipping"
        return 0
    fi
    if [[ "$UPDATE_SNAP" != "true" ]]; then
        log_info "Snap updates disabled, skipping"
        return 0
    fi
    if command -v systemctl &>/dev/null; then
        if ! systemctl is-active --quiet snapd.service 2>/dev/null \
            && ! systemctl is-active --quiet snapd.socket 2>/dev/null; then
            log_info "snapd service/socket not active, skipping"
            return 0
        fi
    fi

    log_info "Running snap refresh..."
    if ! timeout --signal=TERM --kill-after=30s "$SNAP_TIMEOUT" \
        snap refresh >> "$LOG_FILE" 2>&1; then
        add_warning "Snap" "snap refresh had issues (non-fatal)"
        log_warn "snap refresh had issues"
    fi
    log_info "Snap update complete"
}

update_docker_images() {
    log_info "=== Docker Image Update ==="
    if ! command -v docker &>/dev/null; then
        log_info "Docker not installed, skipping"
        return 0
    fi
    if [[ "$UPDATE_DOCKER" != "true" ]]; then
        log_info "Docker updates disabled, skipping"
        return 0
    fi

    # Wait briefly if docker.service was just restarted by needrestart
    local wait_i=0
    while ! docker info >/dev/null 2>&1; do
        if (( wait_i >= 15 )); then
            if command -v systemctl &>/dev/null && systemctl is-enabled --quiet docker.service 2>/dev/null; then
                add_warning "Docker" "Docker daemon is not responding — skipping image updates"
                log_warn "Docker daemon not responding"
            else
                log_info "Docker daemon not running, skipping"
            fi
            return 0
        fi
        sleep 3
        wait_i=$((wait_i + 3))
    done

    # Get all running containers with their images
    local containers
    containers="$(docker ps --format '{{.Names}}|{{.Image}}' 2>/dev/null || true)"
    if [[ -z "$containers" ]]; then
        log_info "No running Docker containers, skipping"
        return 0
    fi

    local updated=0
    local failed=0

    # Group containers by Compose project for efficient batch recreation
    local -a compose_projects=()
    local -A seen_projects=()

    while IFS='|' read -r name image; do
        [[ -z "$name" ]] && continue
        # Skip images that are locally built (bare 12..64-char hex IDs or sha256:...)
        if [[ "$image" =~ ^(sha256:)?[a-f0-9]{12,64}$ ]]; then
            log_info "Skipping locally-built image (ID): $image (container: $name)"
            continue
        fi

        # Check if this container is part of a Compose project
        local compose_project
        compose_project="$(
            docker inspect \
                --format '{{ index .Config.Labels "com.docker.compose.project" }}' \
                "$name" 2>/dev/null || true
        )"

        if [[ -n "$compose_project" ]]; then
            if [[ -z "${seen_projects[$compose_project]:-}" ]]; then
                seen_projects["$compose_project"]=1
                compose_projects+=("$compose_project")
            fi
            continue
        fi

        # Standalone container — pull and check for updates
        # Do NOT classify images without '/' as local; official Docker Hub images
        # like nginx:latest, postgres:17, redis:alpine are valid registry images.
        # Pin the pull to this host's architecture. Multi-arch manifests
        # normally resolve correctly on their own, but being explicit keeps
        # mixed amd64/arm64 fleets from silently pulling an emulated image
        # when a manifest list is incomplete.
        local pull_platform=""
        case "$DPKG_ARCH" in
            amd64) pull_platform="linux/amd64" ;;
            arm64) pull_platform="linux/arm64" ;;
            armhf) pull_platform="linux/arm/v7" ;;
        esac

        log_info "Pulling image: $image (container: $name${pull_platform:+, ${pull_platform}})"
        if timeout --signal=TERM --kill-after=30s "$DOCKER_TIMEOUT" \
            docker pull ${pull_platform:+--platform "$pull_platform"} "$image" >> "$LOG_FILE" 2>&1; then
            local new_id old_id
            new_id="$(docker inspect --format '{{.Id}}' "$image" 2>/dev/null || echo "")"
            old_id="$(docker inspect --format '{{.Image}}' "$name" 2>/dev/null || echo "")"
            if [[ -n "$new_id" && -n "$old_id" && "$new_id" != "$old_id" ]]; then
                log_info "Image updated for $name, manual recreate needed"
                add_warning "Docker" "Image updated for standalone container $name — manual recreate needed"
            fi
        else
            add_error "Docker" "Failed to pull image $image for container $name"
            log_error "Failed to pull $image"
            failed=$((failed + 1))
        fi
    done <<< "$containers"

    # Process Compose projects as a group
    local project
    for project in "${compose_projects[@]}"; do
        local first_cid compose_files compose_dir
        first_cid="$(docker ps --filter "label=com.docker.compose.project=$project" -q 2>/dev/null | head -1)"
        [[ -z "$first_cid" ]] && continue

        compose_files="$(
            docker inspect \
                --format '{{ index .Config.Labels "com.docker.compose.project.config_files" }}' \
                "$first_cid" 2>/dev/null || true
        )"
        compose_dir="$(
            docker inspect \
                --format '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' \
                "$first_cid" 2>/dev/null || true
        )"

        # Build explicit -f arguments from com.docker.compose.project.config_files
        # (comma-separated) so non-default filenames like compose.prod.yml work.
        local -a compose_f_args=()
        if [[ -n "$compose_files" ]]; then
            local -a raw_files=()
            local cf
            IFS=',' read -ra raw_files <<< "$compose_files"
            for cf in "${raw_files[@]}"; do
                [[ -z "$cf" ]] && continue
                if [[ -f "$cf" ]]; then
                    compose_f_args+=(-f "$cf")
                elif [[ -n "$compose_dir" && -f "${compose_dir}/${cf}" ]]; then
                    compose_f_args+=(-f "${compose_dir}/${cf}")
                fi
            done
        fi

        # Fallback: search standard compose filenames in working_dir
        if [[ ${#compose_f_args[@]} -eq 0 && -n "$compose_dir" ]]; then
            local f
            for f in docker-compose.yml docker-compose.yaml compose.yml compose.yaml; do
                if [[ -f "${compose_dir}/${f}" ]]; then
                    compose_f_args=(-f "${compose_dir}/${f}")
                    break
                fi
            done
        fi

        if [[ -z "$compose_dir" || ! -d "$compose_dir" || ${#compose_f_args[@]} -eq 0 ]]; then
            add_warning "Docker" "Compose project $project: no compose file found (dir: ${compose_dir:-unknown})"
            continue
        fi

        log_info "Updating Compose project: $project (dir: $compose_dir)"
        # Pull registry images (ignoring locally built services) and run `up -d`
        # WITHOUT --force-recreate so Compose only recreates containers whose
        # image or config actually changed, avoiding needless nightly downtime.
        if (
            cd "$compose_dir" || exit 1
            if ! timeout --signal=TERM --kill-after=30s "$DOCKER_TIMEOUT" \
                docker compose "${compose_f_args[@]}" pull --ignore-buildable >> "$LOG_FILE" 2>&1; then
                # Older Compose versions may not support --ignore-buildable
                timeout --signal=TERM --kill-after=30s "$DOCKER_TIMEOUT" \
                    docker compose "${compose_f_args[@]}" pull >> "$LOG_FILE" 2>&1 || exit 1
            fi
            timeout --signal=TERM --kill-after=30s "$DOCKER_TIMEOUT" \
                docker compose "${compose_f_args[@]}" up -d >> "$LOG_FILE" 2>&1
        ); then
            updated=$((updated + 1))
            log_info "Compose project $project updated"
        else
            add_error "Docker" "Failed to update Compose project $project"
            failed=$((failed + 1))
        fi
    done

    # Prune dangling images
    log_info "Pruning dangling images..."
    timeout --signal=TERM --kill-after=30s 300 \
        docker image prune -f >> "$LOG_FILE" 2>&1 || true

    log_info "Docker update complete: $updated projects updated, $failed failed"
}

run_hermes() {
    local -a env_args
    mapfile -t env_args < <(hermes_env_args)
    hermes_privileged_cmd env "${env_args[@]}" "$HERMES_CLI" "$@"
}

run_hermes_with_timeout() {
    local -a env_args
    mapfile -t env_args < <(hermes_env_args)
    # hermes_privileged_cmd must wrap timeout (not the other way round):
    # timeout(1) execs its argument, and a shell function is not a binary.
    hermes_privileged_cmd timeout \
        --signal=TERM \
        --kill-after=30s \
        "$HERMES_SKILLS_TIMEOUT" \
        env "${env_args[@]}" "$HERMES_CLI" "$@"
}

# Return 0 if Hermes is installed as a SYSTEM systemd unit (hermes-gateway.service),
# regardless of whether the unit is currently active, inactive, or failed.
# Checking `systemctl is-active` alone is wrong when the gateway crashed: a down
# system unit returns inactive and would be misclassified as a user gateway.
hermes_is_system_gateway() {
    if command -v systemctl &>/dev/null; then
        if systemctl cat hermes-gateway.service >/dev/null 2>&1; then
            return 0
        fi
    fi
    [[ -f /etc/systemd/system/hermes-gateway.service || -f /lib/systemd/system/hermes-gateway.service || -f /usr/lib/systemd/system/hermes-gateway.service ]]
}

# Detect a genuinely running Hermes gateway.
#
# `pgrep -f 'hermes.*gateway run'` is too loose: it matches any shell whose
# command line merely mentions those words (an admin grepping the logs, this
# script's own subshell, an agent session running a diagnostic). A false
# positive hides a dead gateway; a false negative triggers a pointless
# restart. Match the actual interpreter invocation, and accept the systemd
# system or user unit as an equally authoritative signal.
gateway_is_running() {
    if pgrep -f 'hermes_cli\.main[[:space:]]+gateway[[:space:]]+run' >/dev/null 2>&1; then
        return 0
    fi
    # python -m hermes_cli.main gateway run may appear with a full venv path
    if pgrep -f 'venv/bin/python.*gateway[[:space:]]+run' >/dev/null 2>&1; then
        return 0
    fi
    if command -v systemctl &>/dev/null; then
        if systemctl is-active --quiet hermes-gateway.service 2>/dev/null; then
            return 0
        fi
        # Check the Hermes user's systemd --user unit with their runtime bus env
        local -a env_args
        mapfile -t env_args < <(hermes_env_args)
        if hermes_privileged_cmd env "${env_args[@]}" \
            systemctl --user is-active --quiet hermes-gateway.service 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

# Restart the gateway through the supported, BOUNDED command.
#
# Never `hermes gateway run --replace` from this script: it runs in the
# foreground and will hold the systemd unit open until TimeoutStartSec
# kills the whole update (the 2026-09-16 failure).
restart_hermes_gateway() {
    [[ -x "$HERMES_CLI" ]] || return 1

    # Self-deadlock guard. `hermes gateway restart` drains in-flight agent
    # turns before stopping (up to agent.restart_after_turn_timeout +
    # restart_drain_timeout, which can be ~30 min). If this script is itself
    # running inside an agent turn — e.g. an operator ran it from a Hermes
    # session rather than the systemd timer — the gateway waits for this very
    # process to finish while this process waits for the gateway. Neither
    # yields, and only the outer timeout breaks it. Observed 2026-09-17.
    if [[ -n "${HERMES_AGENT:-}${AI_AGENT:-}${HERMES_UI_SESSION_ID:-}" ]]; then
        log_warn "Running inside a Hermes agent session — skipping gateway restart to avoid a drain deadlock"
        add_warning "Hermes" \
            "Gateway restart skipped: running inside an agent session. Restart manually with 'hermes gateway restart'."
        return 1
    fi

    log_info "Restarting Hermes gateway (bounded to ${HERMES_GATEWAY_RESTART_TIMEOUT}s)..."

    local -a env_args
    mapfile -t env_args < <(hermes_env_args)

    # PRIVILEGE SELECTION: a SYSTEM gateway (hermes-gateway.service installed
    # at system scope) refuses restart from a non-root user ("System gateway
    # restart requires root"), even when it is currently stopped/failed.
    # A USER gateway must be restarted as $HERMES_USER with its user D-Bus env.
    local restart_rc=0
    if hermes_is_system_gateway; then
        log_info "System gateway detected (hermes-gateway.service) — restarting as root"
        if [[ $EUID -eq 0 ]]; then
            timeout \
                --signal=TERM \
                --kill-after=30s \
                "$HERMES_GATEWAY_RESTART_TIMEOUT" \
                env "${env_args[@]}" \
                "$HERMES_CLI" gateway restart >>"$LOG_FILE" 2>&1 || restart_rc=$?
            if (( restart_rc != 0 )) && command -v systemctl &>/dev/null; then
                log_warn "hermes gateway restart failed (rc=$restart_rc) — falling back to systemctl restart hermes-gateway.service"
                restart_rc=0
                timeout \
                    --signal=TERM \
                    --kill-after=30s \
                    "$HERMES_GATEWAY_RESTART_TIMEOUT" \
                    systemctl restart hermes-gateway.service >>"$LOG_FILE" 2>&1 || restart_rc=$?
            fi
        elif sudo -n true 2>/dev/null; then
            # tee as root: the redirect would otherwise run in the unprivileged
            # shell and fail on the root-owned $LOG_FILE (ShellCheck SC2024).
            sudo -n timeout \
                --signal=TERM \
                --kill-after=30s \
                "$HERMES_GATEWAY_RESTART_TIMEOUT" \
                env "${env_args[@]}" \
                "$HERMES_CLI" gateway restart 2>&1 \
                | sudo -n tee -a "$LOG_FILE" >/dev/null
            restart_rc=${PIPESTATUS[0]}
            if (( restart_rc != 0 )) && command -v systemctl &>/dev/null; then
                log_warn "hermes gateway restart failed (rc=$restart_rc) — falling back to sudo systemctl restart hermes-gateway.service"
                sudo -n timeout \
                    --signal=TERM \
                    --kill-after=30s \
                    "$HERMES_GATEWAY_RESTART_TIMEOUT" \
                    systemctl restart hermes-gateway.service 2>&1 \
                    | sudo -n tee -a "$LOG_FILE" >/dev/null
                restart_rc=${PIPESTATUS[0]}
            fi
        else
            log_warn "System gateway detected but not root and no passwordless sudo — cannot restart"
            return 1
        fi
    else
        # User gateway: keep the privilege drop (git dubious-ownership etc.)
        # and pass user runtime bus env so `systemctl --user` succeeds.
        # timeout must stay INSIDE hermes_privileged_cmd (timeout execs binaries, not functions).
        hermes_privileged_cmd timeout \
            --signal=TERM \
            --kill-after=30s \
            "$HERMES_GATEWAY_RESTART_TIMEOUT" \
            env "${env_args[@]}" \
            "$HERMES_CLI" gateway restart >>"$LOG_FILE" 2>&1 || restart_rc=$?
    fi

    if (( restart_rc == 0 )); then
        sleep 5
        if gateway_is_running; then
            log_info "Hermes gateway restarted successfully"
            return 0
        fi
        log_warn "Hermes gateway restart returned success but no gateway is running"
        return 1
    fi
    log_warn "Hermes gateway restart command failed (rc=$restart_rc)"
    return 1
}

# Detect the Hermes install directory from the CLI's own report and run a
# bounded git repair (fsck + gc) as the repo-owning user. Non-destructive:
# fsck only reports; gc repacks, which clears the most common corruption
# mode seen 2026-09-22..27 (broken packs after interrupted fetches caused
# "BUG: builtin/pack-objects.c: should_include_obj ..." every night).
repair_hermes_git_repo() {
    local install_dir
    install_dir="$(run_hermes --version 2>/dev/null | sed -n 's/^Install directory:[[:space:]]*//p' | head -1)"
    [[ -n "$install_dir" && -d "$install_dir/.git" ]] || return 1
    log_info "Running git fsck + gc on $install_dir (as user: $HERMES_USER)..."
    if hermes_privileged_cmd timeout --signal=TERM --kill-after=30s 600 \
        git -C "$install_dir" fsck --no-dangling >>"$LOG_FILE" 2>&1; then
        log_info "git fsck passed"
    else
        log_warn "git fsck reported problems (see log)"
    fi
    hermes_privileged_cmd timeout --signal=TERM --kill-after=30s 900 \
        git -C "$install_dir" gc --prune=now >>"$LOG_FILE" 2>&1 || return 1
    log_info "git gc completed"
    return 0
}

# Repair root-owned files inside a user-owned Hermes installation.
#
# The updater refuses to touch a checkout containing files owned by another
# user: "refusing to update <dir>: <file> is owned by uid 0, not the current
# uid 1000; repair ownership before retrying" (observed 2026-09-30 with
# venv/bin/tqdm). Root-owned files get in when anything runs pip/python as
# root against the shared venv — historically the Hindsight phase of this very
# script. This pre-flight hands every root-owned file back to the directory's
# owner (only those files; it never touches other users' ownership) so the
# nightly update self-heals instead of failing until a human chowns by hand.
# Uses `chown -h` so symlinks (e.g. venv/bin/python3 -> /usr/bin/python3)
# are NEVER dereferenced onto system binaries.
repair_hermes_install_ownership() {
    [[ $EUID -eq 0 ]] || return 0   # needs root to chown; harmless no-op otherwise
    [[ -x "$HERMES_CLI" ]] || return 0

    local install_dir owner_uid owner_gid bad_count
    install_dir="$(run_hermes --version 2>/dev/null \
        | sed -n 's/^Install directory:[[:space:]]*//p' | head -1)"
    [[ -n "$install_dir" && -d "$install_dir" ]] || return 0

    owner_uid="$(stat -c '%u' "$install_dir" 2>/dev/null || true)"
    owner_gid="$(stat -c '%g' "$install_dir" 2>/dev/null || true)"
    [[ -n "$owner_uid" ]] || return 0
    # Nothing to do for root-owned installs (root-owned files are expected).
    (( owner_uid != 0 )) || return 0

    bad_count="$(find "$install_dir" -xdev -uid 0 -print 2>/dev/null | wc -l | tr -d ' ')"
    (( bad_count > 0 )) || return 0

    log_warn "Found $bad_count root-owned file(s) in $install_dir — repairing ownership to $owner_uid:$owner_gid"
    if find "$install_dir" -xdev -uid 0 \
        -exec chown -h "$owner_uid:$owner_gid" {} + >> "$LOG_FILE" 2>&1; then
        add_warning "Hermes" \
            "Repaired $bad_count root-owned file(s) in $install_dir (chown -h to $owner_uid) — 'hermes update' would have refused to run; find what ran pip as root against the venv"
        log_info "Ownership repair complete"
    else
        add_error "Hermes" \
            "Could not chown $bad_count root-owned file(s) in $install_dir — 'hermes update' will likely refuse to run; MANUAL: sudo chown -hR $owner_uid:$owner_gid $install_dir"
        return 1
    fi
    return 0
}

update_hermes_agent() {
    log_info "=== Hermes Agent Update ==="

    if [[ "$UPDATE_HERMES" != "true" ]]; then
        log_info "Hermes updates disabled, skipping"
        return 0
    fi

    if [[ ! -x "$HERMES_CLI" ]]; then
        add_warning "Hermes" "Hermes CLI not executable at $HERMES_CLI"
        return 0
    fi

    # Pre-flight: the updater refuses to run on a checkout containing
    # root-owned files; repair them (as the install's owner) first.
    repair_hermes_install_ownership || true

    local old_version new_version
    old_version="$(run_hermes --version 2>/dev/null | head -1 || printf 'unknown')"
    [[ -z "$old_version" ]] && old_version="unknown"
    log_info "Current Hermes version: $old_version"

    local -a env_args
    mapfile -t env_args < <(hermes_env_args)

    log_info "Running supported Hermes updater (as user: $HERMES_USER)..."
    local log_start update_rc=0 excerpt=""
    log_start="$(log_line_count)"
    hermes_privileged_cmd timeout \
        --signal=TERM \
        --kill-after=30s \
        "$HERMES_UPDATE_TIMEOUT" \
        env "${env_args[@]}" \
        "$HERMES_CLI" update --yes >>"$LOG_FILE" 2>&1 || update_rc=$?

    new_version="$(run_hermes --version 2>/dev/null | head -1 || printf 'unknown')"
    [[ -z "$new_version" ]] && new_version="unknown"

    # Consecutive-failure escalation (2026-09-27): after N failures in a row,
    # repair the install git repo and retry once so the host can self-heal in
    # the same run instead of waiting another 24 hours.
    local fail_file="${HERMES_STATE_DIR}/hermes-update-failures" fail_count=0
    mkdir -p "$HERMES_STATE_DIR" 2>/dev/null || true
    [[ -r "$fail_file" ]] && fail_count="$(head -1 "$fail_file" 2>/dev/null || printf '0')"
    [[ "$fail_count" =~ ^[0-9]+$ ]] || fail_count=0

    if (( update_rc != 0 )); then
        if (( update_rc == 124 || update_rc == 137 )); then
            fail_count=$((fail_count + 1))
            printf '%s\n' "$fail_count" > "$fail_file" 2>/dev/null || true
            add_error "Hermes" "hermes update timed out after ${HERMES_UPDATE_TIMEOUT}s"
            log_error "Hermes update timed out"
            # Do not leave the gateway dead if the updater stopped it before timing out.
            if ! gateway_is_running; then
                log_warn "Gateway not running after timed-out update — attempting restart"
                restart_hermes_gateway || true
            fi
            return 1
        fi

        excerpt="$(log_excerpt_since "$log_start" 3)"
        fail_count=$((fail_count + 1))
        printf '%s\n' "$fail_count" > "$fail_file" 2>/dev/null || true

        if (( HERMES_UPDATE_FAIL_THRESHOLD > 0 && fail_count >= HERMES_UPDATE_FAIL_THRESHOLD )); then
            log_warn "hermes update has now failed $fail_count consecutive run(s) — attempting git repository repair"
            if repair_hermes_git_repo; then
                log_info "Retrying hermes update --yes after git repair..."
                update_rc=0
                log_start="$(log_line_count)"
                hermes_privileged_cmd timeout \
                    --signal=TERM \
                    --kill-after=30s \
                    "$HERMES_UPDATE_TIMEOUT" \
                    env "${env_args[@]}" \
                    "$HERMES_CLI" update --yes >>"$LOG_FILE" 2>&1 || update_rc=$?
                new_version="$(run_hermes --version 2>/dev/null | head -1 || printf 'unknown')"
                [[ -z "$new_version" ]] && new_version="unknown"
                if (( update_rc == 0 )); then
                    printf '0\n' > "$fail_file" 2>/dev/null || true
                    add_warning "Hermes" "hermes update succeeded on retry after git fsck/gc repair ($old_version -> $new_version)"
                    log_info "Hermes update succeeded after git repair"
                else
                    excerpt="$(log_excerpt_since "$log_start" 3)"
                    add_warning "Hermes" "hermes update failed $fail_count consecutive time(s); ran git fsck/gc repair and retried (rc=$update_rc) — investigate if failures continue"
                fi
            else
                add_warning "Hermes" "hermes update failed $fail_count consecutive time(s) and git repair could not run — MANUAL INTERVENTION REQUIRED (run 'git fsck' in the Hermes install dir)"
            fi
        fi
    fi

    if (( update_rc != 0 )); then
        # A common partial failure: the new code IS pulled and installed,
        # but the updater's own gateway relaunch or dashboard cleanup crashed
        # (e.g. an ImportError from mixed sys.modules against the new
        # checkout). A bounded `hermes gateway restart` recovers this without
        # human intervention.
        log_warn "hermes update exited non-zero (rc=$update_rc) — attempting gateway recovery"
        if restart_hermes_gateway; then
            if [[ "$new_version" != "$old_version" && "$new_version" != "unknown" ]]; then
                add_warning "Hermes" \
                    "hermes update exited $update_rc after updating ($old_version -> $new_version); gateway restarted cleanly (recovered)"
            else
                add_warning "Hermes" \
                    "hermes update exited $update_rc (version unchanged: $new_version); gateway is running${excerpt:+ — ${excerpt}}"
            fi
            log_info "Recovered from partial Hermes update failure"
        else
            add_error "Hermes" "hermes update failed (rc=$update_rc) and gateway recovery did not succeed${excerpt:+: ${excerpt}}"
            log_error "Hermes update failed and could not be recovered"
            return 1
        fi
    else
        # Clean update: reset the consecutive-failure counter.
        printf '0\n' > "$fail_file" 2>/dev/null || true
    fi

    log_info "Hermes version after update: $new_version"

    # `hermes doctor --fix` can block on network probes — bound it.
    if ! run_hermes_with_timeout doctor --fix >>"$LOG_FILE" 2>&1; then
        add_warning "Hermes" "hermes doctor --fix reported problems after update"
    fi

    # Verify the gateway actually survived the update.
    if ! gateway_is_running; then
        log_warn "Gateway not running after update — restarting"
        if ! restart_hermes_gateway; then
            add_error "Hermes" "Gateway is not running after update and could not be restarted"
        fi
    fi
}

update_hermes_skills() {
    log_info "=== Hermes External Skills Update ==="

    if [[ ! -x "$HERMES_CLI" ]]; then
        add_warning \
            "Hermes Skills" \
            "Hermes CLI is not executable at $HERMES_CLI"
        return 0
    fi

    case "$HERMES_SKILLS_MODE" in
        off)
            log_info "External Hermes skill checks are disabled"
            return 0
            ;;

        check)
            log_info \
                "Checking all tracked unofficial and hub-installed skills"

            if ! run_hermes_with_timeout \
                skills check >>"$LOG_FILE" 2>&1; then
                add_warning \
                    "Hermes Skills" \
                    "Unable to check one or more external skills"
            fi
            ;;

        update)
            log_info \
                "Checking all tracked unofficial and hub-installed skills"

            if ! run_hermes_with_timeout \
                skills check >>"$LOG_FILE" 2>&1; then
                add_warning \
                    "Hermes Skills" \
                    "External skill update check reported an error"
            fi

            log_info \
                "Updating changed GitHub, URL, tap, and hub-installed skills"

            if ! run_hermes_with_timeout \
                skills update >>"$LOG_FILE" 2>&1; then
                add_warning \
                    "Hermes Skills" \
                    "One or more external skills could not be updated"
            fi
            ;;

        *)
            add_error \
                "Configuration" \
                "Invalid HERMES_SKILLS_MODE: $HERMES_SKILLS_MODE"
            return 1
            ;;
    esac

    if [[ "$HERMES_SKILLS_AUDIT" == "true" ]]; then
        log_info "Auditing all Hermes-managed external skills"

        if ! run_hermes_with_timeout \
            skills audit >>"$LOG_FILE" 2>&1; then
            add_warning \
                "Hermes Skills" \
                "External skill security audit reported an error"
        fi
    fi
}

verify_required_hermes_skills() {
    if [[ ${#HERMES_REQUIRED_GITHUB_SKILLS[@]} -eq 0 ]]; then
        return 0
    fi

    log_info "Verifying required Hermes skill inventory..."

    local inventory
    local identifier
    local missing=0

    if ! inventory="$(
        run_hermes_with_timeout skills list --source hub 2>>"$LOG_FILE"
    )"; then
        add_warning \
            "Hermes Skills" \
            "Unable to read the installed skill inventory"
        return 0
    fi

    for identifier in "${HERMES_REQUIRED_GITHUB_SKILLS[@]}"; do
        if ! grep -Fq -- "$identifier" <<<"$inventory"; then
            add_warning \
                "Hermes Skills" \
                "Required GitHub skill is not provenance-tracked: $identifier"
            missing=1
        fi
    done

    return "$missing"
}

update_python_packages() {
    log_info "=== Python Package Update ==="
    if [[ "$UPDATE_PYTHON" != "true" ]]; then
        log_info "Python updates disabled, skipping"
        return 0
    fi
    local uv_bin="${UV_BIN:-${HERMES_USER_HOME}/.local/bin/uv}"
    if [[ ! -x "$uv_bin" ]] && command -v uv &>/dev/null; then
        uv_bin="$(command -v uv)"
    fi
    if [[ ! -x "$uv_bin" ]]; then
        log_info "uv not found, skipping Python package updates"
        return 0
    fi

    # Update uv-managed tools if any (run as HERMES_USER — tools live in
    # the user's home, and root-owned files in a user home cause breakage)
    local -a env_args
    mapfile -t env_args < <(hermes_env_args)

    log_info "Updating uv-installed tools (as user: $HERMES_USER)..."
    if ! hermes_privileged_cmd timeout \
        --signal=TERM \
        --kill-after=30s \
        "$PYTHON_TIMEOUT" \
        env "${env_args[@]}" \
        "$uv_bin" tool upgrade --all >> "$LOG_FILE" 2>&1; then
        add_warning "Python" "uv tool upgrade --all had issues (non-fatal)"
        log_warn "uv tool upgrade --all had issues"
    fi
    log_info "Python package update complete"
}

update_npm_packages() {
    log_info "=== npm Global Package Update ==="
    if ! command -v npm &>/dev/null; then
        log_info "npm not installed, skipping"
        return 0
    fi
    if [[ "$UPDATE_NPM" != "true" ]]; then
        log_info "npm updates disabled, skipping"
        return 0
    fi

    local outdated
    # npm outdated exits 1 when packages are outdated; --json emits JSON map.
    outdated="$(timeout --signal=TERM --kill-after=30s 120 npm outdated -g --json 2>/dev/null || true)"
    [[ -z "$outdated" ]] && outdated="{}"
    if printf '%s' "$outdated" | python3 -c "import sys,json; d=json.load(sys.stdin); sys.exit(0 if isinstance(d, dict) and d else 1)" 2>/dev/null; then
        log_info "Updating outdated global npm packages..."
        if ! timeout --signal=TERM --kill-after=30s "$NPM_TIMEOUT" \
            npm update -g >> "$LOG_FILE" 2>&1; then
            add_warning "npm" "npm update -g had issues (non-fatal)"
            log_warn "npm update -g had issues"
        fi
    else
        log_info "All global npm packages up to date"
    fi
    log_info "npm package update complete"
}

hindsight_current_version() {
    # Returns the api_version reported by the running server, or "" if down.
    curl -s --connect-timeout 5 -m 10 "$HINDSIGHT_URL/version" 2>/dev/null \
        | python3 -c "import sys,json; print(json.load(sys.stdin).get('api_version',''))" \
        2>/dev/null || true
}

# Run a command as the owner of the Hindsight venv when this script runs as
# root but the venv belongs to a regular user (the standard root-hosted
# Hermes deployment: /usr/local/lib/hermes-agent owned by uid 1000).
#
# Running pip as root against that venv is the ORIGINAL CAUSE of the 2026-09-30
# incident: root-owned files (venv/bin/tqdm etc.) made `hermes update` refuse
# to run ("owned by uid 0, not the current uid 1000"). Every venv write —
# pip install, pip show (cache), import checks — must run as the venv owner,
# with HOME set to the venv owner's home so pip caches don't hit /root.
hindsight_privileged_pip() {
    local venv_owner venv_home
    venv_owner="$(stat -c '%U' "$HINDSIGHT_VENV_PY" 2>/dev/null || true)"
    if [[ $EUID -eq 0 && -n "$venv_owner" && "$venv_owner" != "root" && "$venv_owner" != "UNKNOWN" ]] \
        && command -v runuser &>/dev/null; then
        venv_home="$(home_of_user "$venv_owner")"
        if [[ -n "$venv_home" ]]; then
            runuser -u "$venv_owner" -- env HOME="$venv_home" "$@"
        else
            runuser -u "$venv_owner" -- "$@"
        fi
    else
        "$@"
    fi
}

hindsight_rollback() {
    local old_pkg_ver="$1" restart_after="${2:-false}"
    if [[ -n "$old_pkg_ver" ]]; then
        log_warn "Rolling back Hindsight packages to $old_pkg_ver..."
        hindsight_privileged_pip timeout --signal=TERM --kill-after=30s "$PYTHON_TIMEOUT" \
            "$HINDSIGHT_VENV_PY" -m pip install \
            "hindsight-all==$old_pkg_ver" "hindsight-api==$old_pkg_ver" \
            >> "$LOG_FILE" 2>&1 || true
        if [[ "$restart_after" == "true" ]]; then
            log_info "Restarting $HINDSIGHT_SERVICE after rollback..."
            systemctl restart "$HINDSIGHT_SERVICE" >> "$LOG_FILE" 2>&1 || true
        fi
    fi
}

update_hindsight() {
    log_info "=== Hindsight Memory Server Update ==="
    if [[ "$UPDATE_HINDSIGHT" != "true" ]]; then
        log_info "Hindsight updates disabled, skipping"
        return 0
    fi
    if [[ ! -x "$HINDSIGHT_VENV_PY" ]]; then
        log_info "Hindsight venv python not found at $HINDSIGHT_VENV_PY, skipping"
        return 0
    fi
    if ! systemctl cat "$HINDSIGHT_SERVICE" &>/dev/null; then
        log_info "systemd unit $HINDSIGHT_SERVICE not found, skipping"
        return 0
    fi

    local old_version
    old_version="$(hindsight_current_version)"
    if [[ -z "$old_version" ]]; then
        # A failed upgrade on a server that is already down risks making the
        # script the scapegoat for a pre-existing outage. Bail out loudly.
        add_error "Hindsight" \
            "$HINDSIGHT_URL/version unreachable BEFORE update — not touching a down server"
        return 1
    fi
    log_info "Hindsight running version: $old_version"

    # Installed package versions (for rollback)
    local old_pkg_ver
    old_pkg_ver="$(hindsight_privileged_pip "$HINDSIGHT_VENV_PY" -m pip show hindsight-api 2>/dev/null \
        | awk '/^Version:/{print $2}')"

    log_info "Upgrading hindsight-all + hindsight-api via pip (as venv owner)..."
    if ! hindsight_privileged_pip timeout --signal=TERM --kill-after=30s "$PYTHON_TIMEOUT" \
        "$HINDSIGHT_VENV_PY" -m pip install -U hindsight-all hindsight-api \
        >> "$LOG_FILE" 2>&1; then
        add_error "Hindsight" "pip install -U hindsight-all hindsight-api failed"
        return 1
    fi

    # Pre-restart sanity check: the embedding/LLM stack must still import.
    # This catches the 2026-09-21-style torch/sentence-transformers binary
    # mismatch BEFORE we restart the service into a crash loop.
    if ! hindsight_privileged_pip timeout --signal=TERM --kill-after=30s 120 \
        "$HINDSIGHT_VENV_PY" -c "import torch, sentence_transformers, huggingface_hub" \
        >> "$LOG_FILE" 2>&1; then
        log_error "Post-upgrade import check failed — rolling back to ${old_pkg_ver:-previous}"
        hindsight_rollback "$old_pkg_ver" false
        add_error "Hindsight" \
            "Upgrade broke torch/sentence-transformers imports; rolled back to ${old_pkg_ver:-unknown}"
        return 1
    fi

    log_info "Restarting $HINDSIGHT_SERVICE..."
    if ! timeout --signal=TERM --kill-after=30s 120 systemctl restart "$HINDSIGHT_SERVICE"; then
        hindsight_rollback "$old_pkg_ver" true
        add_error "Hindsight" "systemctl restart $HINDSIGHT_SERVICE failed; attempted rollback to ${old_pkg_ver:-unknown}"
        return 1
    fi

    # Poll /version until the server answers (model loading can take ~30s)
    local waited=0 new_version=""
    while (( waited < HINDSIGHT_STARTUP_TIMEOUT )); do
        new_version="$(hindsight_current_version)"
        [[ -n "$new_version" ]] && break
        sleep 5
        (( waited += 5 ))
    done
    if [[ -z "$new_version" ]]; then
        log_error "Hindsight did not answer within ${HINDSIGHT_STARTUP_TIMEOUT}s — rolling back"
        hindsight_rollback "$old_pkg_ver" true
        add_error "Hindsight" \
            "Server did not answer $HINDSIGHT_URL/version within ${HINDSIGHT_STARTUP_TIMEOUT}s of restart; rolled back to ${old_pkg_ver:-unknown}"
        return 1
    fi

    local health
    health="$(curl -s --connect-timeout 5 -m 10 "$HINDSIGHT_URL/health" 2>/dev/null || true)"
    if ! grep -qE '"status"[[:space:]]*:[[:space:]]*"healthy"' <<<"$health"; then
        log_error "Hindsight /health check failed ($health) — rolling back"
        hindsight_rollback "$old_pkg_ver" true
        add_error "Hindsight" "Server up (v$new_version) but /health not healthy: $health; rolled back to ${old_pkg_ver:-unknown}"
        return 1
    fi

    if [[ "$new_version" == "$old_version" ]]; then
        log_info "Hindsight already at latest ($new_version)"
    else
        log_info "Hindsight updated: $old_version -> $new_version"
    fi
    log_info "Hindsight update complete (v$new_version, healthy)"
    return 0
}

# ─── Health checks ───────────────────────────────────────────────────────────

# Deduplication flags so run_full_diagnostic() writes all 13 sections to the
# report without firing duplicate immediate Telegram alerts for conditions
# already reported by run_health_checks().
_HEALTH_REPORTED_SYSTEMD=false
_HEALTH_REPORTED_DOCKER_EXITED=false
_HEALTH_REPORTED_GATEWAY=false
_HEALTH_REPORTED_DISK=false
_HEALTH_REPORTED_MEMORY=false

# List failed/crashed/crash-looping Docker containers (excludes clean `Exited (0)`
# one-shot init/migration containers).
list_unhealthy_stopped_containers() {
    docker ps -a \
        --filter 'status=exited' \
        --filter 'status=dead' \
        --filter 'status=restarting' \
        --format '{{.Names}} ({{.Status}})' 2>/dev/null \
        | grep -vE 'Exited \(0\)' || true
}

run_health_checks() {
    log_info "=== Post-Update Health Checks ==="
    local failures=0
    _HEALTH_REPORTED_SYSTEMD=false
    _HEALTH_REPORTED_DOCKER_EXITED=false
    _HEALTH_REPORTED_GATEWAY=false
    _HEALTH_REPORTED_DISK=false
    _HEALTH_REPORTED_MEMORY=false

    # Check systemd failed units
    local failed_units
    failed_units="$(systemctl --failed --no-legend 2>/dev/null | awk '{print $1}' || true)"
    if [[ -n "$failed_units" ]]; then
        _HEALTH_REPORTED_SYSTEMD=true
        add_warning "Health" "Failed systemd units: $(printf '%s\n' "$failed_units" | tr '\n' ' ')"
        log_warn "Failed systemd units: $failed_units"
    fi

    # Check Docker containers (non-zero exited, dead, or crash-looping)
    if command -v docker &>/dev/null && docker info >/dev/null 2>&1; then
        local bad_containers
        bad_containers="$(list_unhealthy_stopped_containers)"
        if [[ -n "$bad_containers" ]]; then
            _HEALTH_REPORTED_DOCKER_EXITED=true
            add_warning "Health" "Failed/restarting Docker containers: $(printf '%s\n' "$bad_containers" | tr '\n' ' ')"
            log_warn "Failed/restarting containers: $bad_containers"
        fi
    fi

    # Check Hermes gateway
    if [[ -x "$HERMES_CLI" ]]; then
        if ! gateway_is_running; then
            _HEALTH_REPORTED_GATEWAY=true
            add_error "Health" "Hermes gateway is not running"
            log_error "Hermes gateway DOWN"
            failures=$((failures + 1))
        fi
    fi

    # Check disk space (-P enforces POSIX single-line output even on long LVM paths)
    local disk_usage
    disk_usage="$(LC_ALL=C df -P / 2>/dev/null | awk 'NR==2 {print $5}' | tr -d '%')"
    if [[ "$disk_usage" =~ ^[0-9]+$ ]]; then
        if (( disk_usage > 90 )); then
            _HEALTH_REPORTED_DISK=true
            add_error "Health" "Disk usage at ${disk_usage}% on /"
            log_error "Critical disk usage: ${disk_usage}%"
            failures=$((failures + 1))
        elif (( disk_usage > 80 )); then
            _HEALTH_REPORTED_DISK=true
            add_warning "Health" "Disk usage at ${disk_usage}% on /"
        fi
    fi

    # Check memory
    local mem_avail
    mem_avail="$(LC_ALL=C free -m 2>/dev/null | awk '/^Mem:/ {print $7}')"
    if [[ "$mem_avail" =~ ^[0-9]+$ ]] && (( mem_avail < 256 )); then
        _HEALTH_REPORTED_MEMORY=true
        add_warning "Health" "Low available memory: ${mem_avail}MB"
    fi

    # Check load average
    local load1 load1_x100 cpu_count
    load1="$(LC_ALL=C awk '{print $1}' /proc/loadavg 2>/dev/null || true)"
    load1_x100="$(LC_ALL=C awk '{printf "%d", $1 * 100}' /proc/loadavg 2>/dev/null || true)"
    cpu_count="$(nproc 2>/dev/null || printf '1')"
    if [[ "$load1_x100" =~ ^[0-9]+$ && "$cpu_count" =~ ^[0-9]+$ ]] && (( cpu_count > 0 && load1_x100 > cpu_count * 200 )); then
        add_warning "Health" "High load average: ${load1} (CPUs: ${cpu_count})"
    fi

    log_info "Health checks complete: $failures failures"
    return $failures
}

# ─── Diagnostic finding logging ──────────────────────────────────────────────

# diag_finding <category> <error|warning> <message>
# Records a diagnostic finding in the report and notification system.
diag_finding() {
    local category="$1" level="$2"; shift 2
    local msg="$*"

    if [[ "$level" == "error" ]]; then
        add_error "Diagnostic" "$msg"
        log_error "[$category] $msg"
    else
        add_warning "Diagnostic" "$msg"
        log_warn "[$category] $msg"
    fi
}

# ─── Full Diagnostic ────────────────────────────────────────────────────────

# Comprehensive post-update diagnostic. Goes beyond the basic health checks
# (systemd, Docker, Hermes gateway, disk/memory/load) to also cover:
#   - dpkg package integrity (dpkg --audit)
#   - Broken dependencies (apt-get check)
#   - systemd journal errors in the last 30 minutes
#   - Network reachability (default gateway + HTTPS fallback + DNS resolution)
#   - Listening ports summary (unexpected services)
#   - Docker container health for all containers
#   - Hermes doctor (if available)
#   - Filesystem errors (dmesg)
#
# Writes a structured report to $DIAGNOSTIC_REPORT and returns 0 if clean,
# 1 if issues found.
run_full_diagnostic() {
    log_info "=== Full Post-Update Diagnostic ==="

    local report="$DIAGNOSTIC_REPORT"
    local issues=0
    mkdir -p "$(dirname "$report")" 2>/dev/null || true
    : > "$report"

    {
        echo "=== Controlled System Update — Full Diagnostic ==="
        echo "Host: $HOSTNAME_LABEL"
        echo "Platform: ${OS_ID} ${OS_VERSION_ID} (${OS_CODENAME}) ${HOST_ARCH}/${DPKG_ARCH}"
        echo "apt: ${APT_MAJOR}.x   kernel: $(uname -r)"
        echo "Date: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
        echo ""
    } >> "$report"

    # 1. dpkg audit — checks for half-installed/broken packages
    local dpkg_audit
    dpkg_audit="$(dpkg --audit 2>&1 || true)"
    if [[ -n "$dpkg_audit" ]]; then
        echo "--- dpkg Audit (ISSUES) ---" >> "$report"
        echo "$dpkg_audit" >> "$report"
        echo "" >> "$report"
        issues=$((issues + 1))
        diag_finding dpkg warning "dpkg audit found issues"
    else
        echo "--- dpkg Audit: OK ---" >> "$report"
        echo "" >> "$report"
    fi

    # 2. Broken dependencies
    local apt_check apt_check_rc=0
    apt_check="$(timeout --signal=TERM --kill-after=15s 120 apt-get check 2>&1)" || apt_check_rc=$?
    if (( apt_check_rc != 0 )) || printf '%s\n' "$apt_check" | grep -qiE 'broken|unmet dependencies|^E:'; then
        echo "--- apt-get check (ISSUES) ---" >> "$report"
        echo "$apt_check" >> "$report"
        echo "" >> "$report"
        issues=$((issues + 1))
        diag_finding apt error "apt-get check found broken dependencies"
    else
        echo "--- apt-get check: OK ---" >> "$report"
        echo "" >> "$report"
    fi

    # 3. systemd failed units (detailed)
    local failed_units
    failed_units="$(systemctl --failed --no-legend 2>/dev/null || true)"
    if [[ -n "$failed_units" ]]; then
        echo "--- Failed systemd Units ---" >> "$report"
        echo "$failed_units" >> "$report"
        echo "" >> "$report"
        issues=$((issues + 1))
        if [[ "$_HEALTH_REPORTED_SYSTEMD" != "true" ]]; then
            diag_finding systemd warning "Failed systemd units detected"
        fi
    else
        echo "--- systemd Failed Units: None ---" >> "$report"
        echo "" >> "$report"
    fi

    # 4. systemd journal errors in last 30 min (-q suppresses "-- No entries --")
    local journal_errors
    journal_errors="$(journalctl -q --since '30 min ago' --no-pager \
        -p err 2>/dev/null | tail -50 || true)"
    if [[ -n "$journal_errors" ]]; then
        echo "--- Journal Errors (last 30 min, up to 50 lines) ---" >> "$report"
        echo "$journal_errors" >> "$report"
        echo "" >> "$report"
        issues=$((issues + 1))
        diag_finding journal warning "Journal errors in last 30 minutes"
    else
        echo "--- Journal Errors (last 30 min): None ---" >> "$report"
        echo "" >> "$report"
    fi

    # 5. Docker container health
    if command -v docker &>/dev/null && docker info >/dev/null 2>&1; then
        local docker_ps
        docker_ps="$(docker ps -a --format \
            'table {{.Names}}\t{{.Status}}\t{{.Image}}' 2>/dev/null || true)"
        echo "--- Docker Containers ---" >> "$report"
        echo "$docker_ps" >> "$report"
        echo "" >> "$report"

        # Check for unhealthy containers
        local unhealthy
        unhealthy="$(docker ps --filter 'health=unhealthy' \
            --format '{{.Names}}' 2>/dev/null || true)"
        if [[ -n "$unhealthy" ]]; then
            echo "--- Unhealthy Docker Containers ---" >> "$report"
            echo "$unhealthy" >> "$report"
            echo "" >> "$report"
            issues=$((issues + 1))
            diag_finding docker warning "Unhealthy Docker containers: $(printf '%s\n' "$unhealthy" | tr '\n' ' ')"
        fi

        # Check for non-zero exited, dead, or crash-looping containers
        local exited
        exited="$(list_unhealthy_stopped_containers)"
        if [[ -n "$exited" ]]; then
            echo "--- Failed/Restarting Docker Containers ---" >> "$report"
            echo "$exited" >> "$report"
            echo "" >> "$report"
            issues=$((issues + 1))
            if [[ "$_HEALTH_REPORTED_DOCKER_EXITED" != "true" ]]; then
                diag_finding docker warning "Failed/restarting Docker containers detected"
            fi
        fi
    else
        echo "--- Docker: Not installed or not running ---" >> "$report"
        echo "" >> "$report"
    fi

    # 6. Hermes gateway + doctor
    if [[ -x "$HERMES_CLI" ]]; then
        if gateway_is_running; then
            echo "--- Hermes Gateway: Running ---" >> "$report"
        else
            echo "--- Hermes Gateway: DOWN ---" >> "$report"
            issues=$((issues + 1))
            if [[ "$_HEALTH_REPORTED_GATEWAY" != "true" ]]; then
                diag_finding hermes error "Hermes gateway is DOWN"
            fi
        fi

        local hermes_doctor doctor_rc=0
        hermes_doctor="$(run_hermes_with_timeout doctor --fix 2>&1)" || doctor_rc=$?
        echo "--- Hermes Doctor (--fix) ---" >> "$report"
        echo "$hermes_doctor" >> "$report"
        echo "" >> "$report"
        # Check exit code first; avoid false positives on "0 failed" / "0 errors" / "no errors"
        if (( doctor_rc != 0 )) || printf '%s\n' "$hermes_doctor" \
            | grep -viE '\b0[[:space:]]+(fail|error)|no[[:space:]]+(fail|error)' \
            | grep -qiE '^\s*(✗|❌|\[?FAIL\]?|\[?ERROR\]?)|\bfailed\b'; then
            issues=$((issues + 1))
            diag_finding hermes warning "Hermes doctor reported problems"
        fi
    else
        echo "--- Hermes: CLI not found ---" >> "$report"
        echo "" >> "$report"
    fi

    # 7. Disk space (all mounts)
    echo "--- Disk Usage ---" >> "$report"
    df -h >> "$report" 2>&1
    echo "" >> "$report"
    local root_usage
    root_usage="$(LC_ALL=C df -P / 2>/dev/null | awk 'NR==2 {print $5}' | tr -d '%')"
    if [[ "$root_usage" =~ ^[0-9]+$ ]]; then
        if (( root_usage > 90 )); then
            issues=$((issues + 1))
            if [[ "$_HEALTH_REPORTED_DISK" != "true" ]]; then
                diag_finding disk error "Disk usage critical: ${root_usage}% on /"
            fi
        elif (( root_usage > 80 )); then
            issues=$((issues + 1))
            if [[ "$_HEALTH_REPORTED_DISK" != "true" ]]; then
                diag_finding disk warning "Disk usage high: ${root_usage}% on /"
            fi
        fi
    fi

    # 8. Memory
    echo "--- Memory ---" >> "$report"
    free -h >> "$report" 2>&1
    echo "" >> "$report"
    local mem_avail
    mem_avail="$(LC_ALL=C free -m 2>/dev/null | awk '/^Mem:/ {print $7}')"
    if [[ "$mem_avail" =~ ^[0-9]+$ ]] && (( mem_avail < 256 )); then
        issues=$((issues + 1))
        if [[ "$_HEALTH_REPORTED_MEMORY" != "true" ]]; then
            diag_finding memory warning "Low available memory: ${mem_avail}MB"
        fi
    fi

    # 9. Network: default gateway reachability (with HTTPS fallback for cloud
    # VPSes whose hypervisor drops ICMP to the virtual router)
    local default_gw
    default_gw="$(ip route show default 2>/dev/null | awk '{print $3; exit}' || true)"
    if [[ -n "$default_gw" ]]; then
        echo "--- Network: Gateway ($default_gw) ---" >> "$report"
        if ping -c 1 -W 3 "$default_gw" >/dev/null 2>&1; then
            echo "Gateway reachable (ICMP): YES" >> "$report"
        elif curl -sSf --connect-timeout 5 --max-time 10 -o /dev/null https://deb.debian.org 2>/dev/null \
            || curl -sSf --connect-timeout 5 --max-time 10 -o /dev/null https://api.github.com 2>/dev/null; then
            echo "Gateway ICMP blocked; outbound HTTPS reachability: YES" >> "$report"
        else
            echo "Gateway reachable: NO (ICMP and HTTPS probe failed)" >> "$report"
            issues=$((issues + 1))
            diag_finding network warning "Network connectivity check failed (gateway $default_gw and outbound HTTPS unreachable)"
        fi
    else
        echo "--- Network: No default gateway ---" >> "$report"
        issues=$((issues + 1))
        diag_finding network warning "No default gateway found"
    fi
    echo "" >> "$report"

    # 10. DNS resolution
    echo "--- DNS Resolution ---" >> "$report"
    if timeout --signal=TERM --kill-after=5s 10 getent hosts github.com >/dev/null 2>&1 \
        || timeout --signal=TERM --kill-after=5s 10 nslookup github.com >/dev/null 2>&1; then
        echo "DNS resolution: OK" >> "$report"
    else
        echo "DNS resolution: FAILED" >> "$report"
        issues=$((issues + 1))
        diag_finding dns warning "DNS resolution failed"
    fi
    echo "" >> "$report"

    # 11. Listening ports (for awareness)
    echo "--- Listening Ports (ss) ---" >> "$report"
    ss -tlnp 2>/dev/null | head -30 >> "$report" || true
    echo "" >> "$report"

    # 12. dmesg errors (filesystem, hardware)
    echo "--- dmesg Errors (last 20) ---" >> "$report"
    dmesg --level=err,crit,alert,emerg 2>/dev/null | tail -20 >> "$report" || true
    echo "" >> "$report"

    # 13. Load average
    echo "--- Load Average ---" >> "$report"
    cat /proc/loadavg >> "$report"
    echo "" >> "$report"

    # Summary
    {
        echo "=== Diagnostic Summary ==="
        echo "Total findings: $issues"
    } >> "$report"
    log_info "Full diagnostic complete: $issues finding(s)"
    log_info "Diagnostic report: $report"

    if (( issues > 0 )); then
        return 1
    fi
    return 0
}

# ─── Compulsory reboot (end of run) ──────────────────────────────────────────

schedule_compulsory_reboot() {
    case "$REBOOT_MODE" in
        never)
            log_info "Reboot skipped (REBOOT_MODE=never)"
            return 0
            ;;
        required)
            if ! reboot_is_required; then
                log_info "No reboot required (REBOOT_MODE=required)"
                return 0
            fi
            ;;
        always)
            ;;
        *)
            add_error "Configuration" "Invalid REBOOT_MODE: $REBOOT_MODE (expected always|required|never)"
            return 1
            ;;
    esac

    local delay="$REBOOT_DELAY"
    if [[ ! "$delay" =~ ^[0-9]+$ ]]; then
        log_warn "Invalid REBOOT_DELAY='$delay' — defaulting to 5 minutes"
        delay=5
    fi

    local reason="Compulsory reboot after controlled system update"
    if [[ "$REBOOT_MODE" == "required" ]]; then
        reason="Reboot required after controlled system update"
    fi

    if ! shutdown -r "+${delay}" "$reason"; then
        add_error "OS" "Failed to schedule reboot"
        return 1
    fi

    log_info "Reboot scheduled in ${delay} minutes (REBOOT_MODE=${REBOOT_MODE})"
    local esc_host
    esc_host="$(html_escape "$HOSTNAME_LABEL")"
    notify_telegram \
        "[${esc_host}] Reboot scheduled in ${delay} minutes (${REBOOT_MODE}). Cancel with: shutdown -c"
}

# ─── Main ────────────────────────────────────────────────────────────────────

_TEE_PID=""
flush_and_exit() {
    local code="${1:-0}"
    if [[ -n "$_TEE_PID" ]]; then
        exec >&- 2>&-
        wait "$_TEE_PID" 2>/dev/null || true
    fi
    exit "$code"
}

main() {
    # Acquire the exclusive flock BEFORE touching log files or last-run.log so
    # a rejected concurrent invocation never clobbers the active run's symlink.
    acquire_lock

    # Setup logging
    mkdir -p "$LOG_DIR"
    : > "$LOG_FILE"
    ln -sfn "$(basename "$LOG_FILE")" "$LAST_LOG"
    exec > >(tee -a "$LOG_FILE") 2>&1
    _TEE_PID=$!

    log_info "========================================"
    log_info "Controlled System Update - $(date)"
    log_info "Host: $HOSTNAME_LABEL"
    log_info "Platform: ${OS_ID} ${OS_VERSION_ID} (${OS_CODENAME}) ${HOST_ARCH}/${DPKG_ARCH}, apt ${APT_MAJOR}.x, kernel $(uname -r)"
    log_info "========================================"

    # Log rotation: delete old log files
    if [[ "${LOG_RETENTION_DAYS:-0}" =~ ^[0-9]+$ ]] && (( LOG_RETENTION_DAYS > 0 )); then
        find "$LOG_DIR" -name "auto-update-*.log" -mtime "+${LOG_RETENTION_DAYS}" -delete 2>/dev/null || true
        log_info "Cleaned up log files older than ${LOG_RETENTION_DAYS} days"
    fi

    if ! command -v apt-get &>/dev/null; then
        log_error "apt-get not found — this script supports Debian/Ubuntu only"
        local esc_host
        esc_host="$(html_escape "$HOSTNAME_LABEL")"
        notify_telegram "<b>[${esc_host}] System Update ABORTED</b>"$'\n'"apt-get not found; Debian/Ubuntu required."
        flush_and_exit 1
    fi

    # Run all update phases (each function handles its own errors via add_error/add_warning)
    update_os_packages || true
    update_snap_packages || true
    update_docker_images || true
    update_hermes_agent || true
    update_hermes_skills || true
    verify_required_hermes_skills || true
    update_python_packages || true
    update_npm_packages || true
    update_hindsight || true

    # Health checks
    run_health_checks || true

    # Full diagnostic (reporting only, controlled by DIAGNOSTIC_ENABLED)
    if [[ "$DIAGNOSTIC_ENABLED" == "true" ]]; then
        run_full_diagnostic || true
    else
        log_info "Full diagnostic disabled (DIAGNOSTIC_ENABLED=${DIAGNOSTIC_ENABLED}), skipping"
    fi

    # Schedule reboot after all updates, health checks, and diagnostics are done
    # (before building summary so any reboot-scheduling error is reported).
    schedule_compulsory_reboot || true

    # Final assessment
    log_info "========================================"
    log_info "Update run completed at $(date)"
    log_info "========================================"

    # Build summary
    local has_errors=false
    local has_warnings=false

    if [[ -n "$ERRORS" ]]; then
        has_errors=true
    fi
    if [[ -n "$WARNINGS" ]]; then
        has_warnings=true
    fi

    local esc_host esc_log header
    esc_host="$(html_escape "$HOSTNAME_LABEL")"
    esc_log="$(html_escape "$LOG_FILE")"
    header=$'\n'"Time: $(date '+%Y-%m-%d %H:%M:%S %Z')"
    header+=$'\n'"Platform: ${OS_ID} ${OS_VERSION_ID} ${DPKG_ARCH}"

    if $has_errors; then
        local message
        message="<b>[${esc_host}] System Update FAILED</b>"
        message+="$header"
        message+=$'\n'"$ERRORS"
        if $has_warnings; then
            message+=$'\n'$'\n'"<b>Warnings:</b>"
            message+="$WARNINGS"
        fi
        message+=$'\n'$'\n'"Log: ${esc_log}"
        log_error "Update completed with errors - sending Telegram notification"
        notify_telegram "$message"
        flush_and_exit 1
    elif $has_warnings; then
        if [[ "$NOTIFY_LEVEL" == "error" ]]; then
            log_info "Update completed with warnings - suppressed (NOTIFY_LEVEL=error)"
            flush_and_exit 0
        fi
        local message
        message="<b>[${esc_host}] System Update Completed with Warnings</b>"
        message+="$header"
        message+=$'\n'"$WARNINGS"
        message+=$'\n'$'\n'"Log: ${esc_log}"
        log_warn "Update completed with warnings - sending Telegram notification"
        notify_telegram "$message"
        flush_and_exit 0
    else
        if [[ "$NOTIFY_LEVEL" == "always" ]]; then
            notify_telegram "<b>[${esc_host}] System Update OK</b>${header}"$'\n'$'\n'"No issues found."
        fi
        log_info "Update completed successfully - no issues"
        flush_and_exit 0
    fi
}


# Sourcing guard: `CSU_SOURCE_ONLY=1 source scripts/auto-update.sh` loads every
# function for unit testing without performing an update. Production paths are
# unaffected — the variable is never set by the systemd unit or the installer.
if [[ -z "${CSU_SOURCE_ONLY:-}" ]]; then
    main "$@"
fi

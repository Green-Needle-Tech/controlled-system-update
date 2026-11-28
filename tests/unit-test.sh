#!/usr/bin/env bash
#
# unit-test.sh — Unit tests for controlled-system-update core helpers & fixes
#
# Sources auto-update.sh with CSU_SOURCE_ONLY=1 and tests:
#   - Config ownership/permission validation (fail-closed)
#   - Telegram HTML escaping and real newline formatting
#   - needrestart -b two-field parsing
#   - Reboot policies (always, required, never) and shutdown-before-notify ordering
#   - npm outdated --json parsing
#   - Docker failed/restarting container filtering (excludes Exited (0))
#   - Non-clobbering flock lock contention
#   - Symlink-safe chown -h in repair_hermes_install_ownership
#   - DIAGNOSTIC_ENABLED=false guard
#
# Usage: bash tests/unit-test.sh
# License: MIT
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
FAILURES=""

pass() { echo "PASS  $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL  $1"; FAIL=$((FAIL + 1)); FAILURES+=$'\n'"  - $1"; }

export CSU_SOURCE_ONLY=1
export CSU_CONFIG=/nonexistent
export SKILLS_INVENTORY_FILE=/nonexistent
export LOG_DIR=/tmp
# shellcheck source=/dev/null
source "${REPO}/scripts/auto-update.sh"

echo "=== controlled-system-update unit tests ==="

# 1. validate_root_config_file: fails closed on missing file
if ! validate_root_config_file /nonexistent/csu-file 2>/dev/null; then
    pass "validate_root_config_file fails closed on missing file"
else
    fail "validate_root_config_file did not reject missing file"
fi

# 2. validate_root_config_file: rejects non-root owned file (when running non-root)
if [[ $EUID -ne 0 ]]; then
    tmp_cfg="$(mktemp)"
    chmod 600 "$tmp_cfg"
    if ! validate_root_config_file "$tmp_cfg" 2>/dev/null; then
        pass "validate_root_config_file rejects non-root owned file"
    else
        fail "validate_root_config_file accepted non-root owned file"
    fi
    rm -f "$tmp_cfg"
else
    tmp_cfg="$(mktemp)"
    chmod 660 "$tmp_cfg"
    if ! validate_root_config_file "$tmp_cfg" 2>/dev/null; then
        pass "validate_root_config_file rejects group-writable root file"
    else
        fail "validate_root_config_file accepted group-writable root file"
    fi
    rm -f "$tmp_cfg"
fi

# 3. html_escape escapes &, <, >
escaped="$(html_escape 'a & b <tag> -> "ok"')"
if [[ "$escaped" == 'a &amp; b &lt;tag&gt; -&gt; "ok"' ]]; then
    pass "html_escape escapes &, <, and >"
else
    fail "html_escape returned unexpected value: $escaped"
fi

# 4. add_error / add_warning emit real newlines (not literal \n) and escape HTML
(
    NOTIFY_IMMEDIATE=false
    ERRORS=""
    WARNINGS=""
    add_error "OS" "failed <pkg> & deps"
    add_warning "Docker" "image a -> b"
    if [[ "$ERRORS" == *$'\n'"<b>[OS]</b> failed &lt;pkg&gt; &amp; deps" ]] \
        && [[ "$ERRORS" != *'\n'* ]] \
        && [[ "$WARNINGS" == *$'\n'"<b>[Docker]</b> image a -&gt; b" ]] \
        && [[ "$WARNINGS" != *'\n'* ]]; then
        exit 0
    fi
    exit 1
)
if (( $? == 0 )); then
    pass "add_error/add_warning use real newlines and escape HTML"
else
    fail "add_error/add_warning emitted literal \\n or unescaped HTML"
fi

# 5. parse_needrestart_services extracts field 2 from `needrestart -b` output
nr_sample=$'NEEDRESTART-VER: 3.6\nNEEDRESTART-KCUR: 6.8.0\nNEEDRESTART-SVC: ssh.service\nNEEDRESTART-SVC: dbus.service\n'
nr_parsed="$(printf '%s' "$nr_sample" | parse_needrestart_services | tr '\n' ' ' | sed 's/ *$//')"
if [[ "$nr_parsed" == "ssh.service dbus.service" ]]; then
    pass "parse_needrestart_services extracts service names from field 2"
else
    fail "parse_needrestart_services returned '$nr_parsed' (expected 'ssh.service dbus.service')"
fi

# 6. schedule_compulsory_reboot: REBOOT_MODE=never does not call shutdown
(
    export REBOOT_MODE=never
    shutdown() { echo "SHOULD_NOT_CALL" >&2; return 1; }
    notify_telegram() { echo "SHOULD_NOT_NOTIFY" >&2; return 0; }
    schedule_compulsory_reboot >/dev/null 2>&1
)
if (( $? == 0 )); then
    pass "schedule_compulsory_reboot skips reboot when REBOOT_MODE=never"
else
    fail "schedule_compulsory_reboot failed under REBOOT_MODE=never"
fi

# 7. schedule_compulsory_reboot: REBOOT_MODE=required skips when marker absent
(
    export REBOOT_MODE=required
    reboot_is_required() { return 1; }
    shutdown() { return 99; }
    notify_telegram() { return 99; }
    schedule_compulsory_reboot >/dev/null 2>&1
)
if (( $? == 0 )); then
    pass "schedule_compulsory_reboot skips reboot when REBOOT_MODE=required and no marker"
else
    fail "schedule_compulsory_reboot did not skip when marker absent"
fi

# 8. schedule_compulsory_reboot: shutdown failure records error and does NOT falsely notify
(
    export REBOOT_MODE=always
    export REBOOT_DELAY=5
    export NOTIFY_IMMEDIATE=false
    ERRORS=""
    notified_file="$(mktemp)"
    rm -f "$notified_file"
    shutdown() { return 1; }
    notify_telegram() { printf 'SENT' > "$notified_file"; }
    schedule_compulsory_reboot >/dev/null 2>&1
    rc=$?
    if (( rc != 0 )) && [[ -n "$ERRORS" ]] && [[ ! -f "$notified_file" ]]; then
        exit 0
    fi
    rm -f "$notified_file"
    exit 1
)
if (( $? == 0 )); then
    pass "schedule_compulsory_reboot records error and skips false notification when shutdown fails"
else
    fail "schedule_compulsory_reboot misbehaved on shutdown failure"
fi

# 9. schedule_compulsory_reboot: shutdown success notifies AFTER scheduling
(
    export REBOOT_MODE=always
    export REBOOT_DELAY=7
    order_file="$(mktemp)"
    shutdown() { printf 'shutdown:%s\n' "$2" >> "$order_file"; return 0; }
    notify_telegram() { printf 'notify\n' >> "$order_file"; }
    schedule_compulsory_reboot >/dev/null 2>&1
    rc=$?
    order="$(tr '\n' ',' < "$order_file")"
    rm -f "$order_file"
    [[ $rc -eq 0 && "$order" == "shutdown:+7,notify," ]]
)
if (( $? == 0 )); then
    pass "schedule_compulsory_reboot schedules shutdown +delay before notifying"
else
    fail "schedule_compulsory_reboot did not schedule before notifying"
fi

# 10. update_npm_packages uses --json (not --format=json) and updates when outdated
(
    export UPDATE_NPM=true
    export LOG_FILE
    LOG_FILE="$(mktemp)"
    called_file="$(mktemp)"
    npm() {
        if [[ "${1:-}" == "outdated" ]]; then
            printf 'outdated:%s\n' "$*" >> "$called_file"
            printf '{"typescript":{"current":"5.0.0","latest":"5.8.0"}}\n'
            return 1
        elif [[ "${1:-}" == "update" ]]; then
            printf 'update:%s\n' "$*" >> "$called_file"
            return 0
        fi
    }
    timeout() {
        # Strip timeout flags and duration, execute command
        while [[ "${1:-}" == --* ]]; do shift; done
        shift
        "$@"
    }
    update_npm_packages >/dev/null 2>&1
    out="$(cat "$called_file")"
    rm -f "$LOG_FILE" "$called_file"
    grep -q 'outdated:outdated -g --json' <<<"$out" && grep -q 'update:update -g' <<<"$out"
)
if (( $? == 0 )); then
    pass "update_npm_packages uses 'npm outdated -g --json' and invokes 'npm update -g'"
else
    fail "update_npm_packages did not detect outdated packages via --json"
fi

# 11. list_unhealthy_stopped_containers excludes clean Exited (0) and keeps crashes/restarting
(
    docker() {
        cat <<'EOF'
init-job (Exited (0) 2 hours ago)
broken-app (Exited (1) 5 minutes ago)
crash-loop (Restarting (1) 3 seconds ago)
EOF
    }
    res="$(list_unhealthy_stopped_containers)"
    ! grep -q 'init-job' <<<"$res" \
        && grep -q 'broken-app' <<<"$res" \
        && grep -q 'crash-loop' <<<"$res"
)
if (( $? == 0 )); then
    pass "list_unhealthy_stopped_containers ignores Exited (0) and catches crashed/restarting"
else
    fail "list_unhealthy_stopped_containers filtering failed"
fi

# 12. acquire_lock does not clobber active holder's lock file on contention
(
    tmp_lock="$(mktemp)"
    printf '99999\n' > "$tmp_lock"
    exec {hold_fd}>>"$tmp_lock"
    flock -n "$hold_fd"
    (
        export LOCK_FILE="$tmp_lock"
        acquire_lock >/dev/null 2>&1
    )
    rc=$?
    content="$(cat "$tmp_lock")"
    flock -u "$hold_fd"
    exec {hold_fd}>&-
    rm -f "$tmp_lock"
    (( rc != 0 )) && [[ "$content" == "99999" ]]
)
if (( $? == 0 )); then
    pass "acquire_lock rejects concurrent run without truncating active lock file"
else
    fail "acquire_lock either allowed concurrent run or truncated the lock file"
fi

# 13. repair_hermes_install_ownership uses chown -h (never dereferences symlinks)
if grep -q 'chown -h ' "${REPO}/scripts/auto-update.sh"; then
    pass "repair_hermes_install_ownership uses symlink-safe 'chown -h'"
else
    fail "repair_hermes_install_ownership missing '-h' flag on chown"
fi

# 14. journalctl uses -q to avoid '-- No entries --' false positive
if grep -q 'journalctl -q ' "${REPO}/scripts/auto-update.sh"; then
    pass "run_full_diagnostic invokes 'journalctl -q' to avoid false positives"
else
    fail "run_full_diagnostic missing '-q' on journalctl"
fi

# 15. main() respects DIAGNOSTIC_ENABLED=false
if grep -q 'if \[\[ "\$DIAGNOSTIC_ENABLED" == "true" \]\]; then' "${REPO}/scripts/auto-update.sh"; then
    pass "main() guards run_full_diagnostic with DIAGNOSTIC_ENABLED"
else
    fail "main() does not check DIAGNOSTIC_ENABLED"
fi

echo ""
echo "=========================================="
echo "Passed: $PASS   Failed: $FAIL"
if (( FAIL > 0 )); then
    echo -e "Failures:${FAILURES}"
    exit 1
fi
echo "All unit tests passed."
exit 0

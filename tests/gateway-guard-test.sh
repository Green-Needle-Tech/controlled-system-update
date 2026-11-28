#!/usr/bin/env bash
#
# gateway-guard-test.sh — Unit tests for the gateway restart deadlock guard
#
# Sources auto-update.sh in a sandboxed mode (CSU_SOURCE_ONLY=1 prevents
# main() from running) and asserts that restart_hermes_gateway() bails
# immediately when called from inside a Hermes agent session, instead of
# deadlocking against the in-flight turn.
#
# Usage: bash tests/gateway-guard-test.sh
# License: MIT
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
FAILURES=""

# Source the script without executing main()
export CSU_SOURCE_ONLY=1
export CSU_CONFIG=/nonexistent
export LOG_DIR=/tmp
# shellcheck source=/dev/null
source "${REPO}/scripts/auto-update.sh"

echo "=== gateway restart deadlock guard ==="

# `hermes gateway restart` drains in-flight agent turns. Called from inside an
# agent session it waits for the very process that called it. The guard must
# bail immediately rather than hang until an outer timeout fires.
(
    export HERMES_AGENT=true
    start=$(date +%s)
    restart_hermes_gateway >/dev/null 2>&1
    rc=$?
    end=$(date +%s)
    elapsed=$((end - start))
    if (( rc != 0 && elapsed < 10 )); then
        echo "PASS  guard returns immediately inside an agent session (rc=$rc, ${elapsed}s)"
        exit 0
    fi
    echo "FAIL  guard did not bail inside an agent session (rc=$rc, ${elapsed}s)"
    exit 1
)
if (( $? == 0 )); then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); FAILURES+=$'\n  - gateway restart guard'; fi

# The restart must use its own budget, not the (smaller) skills timeout.
if [[ "${HERMES_GATEWAY_RESTART_TIMEOUT:-}" == "600" ]]; then
    echo "PASS  gateway restart has a dedicated timeout budget (600s)"
    PASS=$((PASS + 1))
else
    echo "FAIL  HERMES_GATEWAY_RESTART_TIMEOUT not set as expected"
    FAIL=$((FAIL + 1))
    FAILURES+=$'\n  - gateway restart timeout budget'
fi

# System gateway detection must succeed even when hermes-gateway.service is DOWN
# (systemctl is-active fails, but systemctl cat succeeds).
(
    systemctl() {
        case "${1:-}" in
            is-active) return 3 ;;
            cat) [[ "${2:-}" == "hermes-gateway.service" ]] && return 0 || return 1 ;;
            *) return 1 ;;
        esac
    }
    if hermes_is_system_gateway; then
        echo "PASS  hermes_is_system_gateway detects a DOWN system unit"
        exit 0
    fi
    echo "FAIL  hermes_is_system_gateway missed a DOWN system unit"
    exit 1
)
if (( $? == 0 )); then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); FAILURES+=$'\n  - system gateway down detection'; fi

# When system gateway is DOWN and we are non-root without passwordless sudo,
# restart_hermes_gateway must NOT fall through to the user-gateway runuser branch.
(
    unset HERMES_AGENT AI_AGENT HERMES_UI_SESSION_ID
    mock_cli="$(mktemp)"
    printf '#!/usr/bin/env bash\necho USER_BRANCH_CALLED\nexit 0\n' > "$mock_cli"
    chmod +x "$mock_cli"
    export HERMES_CLI="$mock_cli"
    export LOG_FILE
    LOG_FILE="$(mktemp)"
    hermes_is_system_gateway() { return 0; }
    sudo() { return 1; }
    hermes_privileged_cmd() { echo "WRONG_PRIVILEGE_DROP" >&2; return 99; }
    out="$(restart_hermes_gateway 2>&1)"
    rc=$?
    rm -f "$mock_cli" "$LOG_FILE"
    if [[ $EUID -ne 0 ]]; then
        if (( rc != 0 )) && ! grep -q "WRONG_PRIVILEGE_DROP" <<<"$out"; then
            echo "PASS  DOWN system gateway does not fall through to user privilege drop"
            exit 0
        fi
        echo "FAIL  DOWN system gateway fell through or succeeded unexpectedly (rc=$rc, out=$out)"
        exit 1
    else
        echo "PASS  DOWN system gateway handled as root (EUID=0)"
        exit 0
    fi
)
if (( $? == 0 )); then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); FAILURES+=$'\n  - system gateway privilege routing'; fi

# hermes_env_args must include user-local bin directory on PATH when present.
(
    tmp_home="$(mktemp -d)"
    mkdir -p "${tmp_home}/.local/bin"
    export HERMES_USER_HOME="$tmp_home"
    export HERMES_HOME="${tmp_home}/.hermes"
    env_out="$(hermes_env_args)"
    rm -rf "$tmp_home"
    if grep -q "^PATH=${tmp_home}/.local/bin:" <<<"$env_out" \
        && grep -q "^HOME=${tmp_home}$" <<<"$env_out" \
        && grep -q "^HERMES_HOME=${tmp_home}/.hermes$" <<<"$env_out"; then
        echo "PASS  hermes_env_args exports HOME, HERMES_HOME, and ~/.local/bin in PATH"
        exit 0
    fi
    echo "FAIL  hermes_env_args missing expected env vars: $env_out"
    exit 1
)
if (( $? == 0 )); then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); FAILURES+=$'\n  - hermes_env_args PATH'; fi

echo ""
echo "=========================================="
echo "Passed: $PASS   Failed: $FAIL"
if (( FAIL > 0 )); then
    echo -e "Failures:${FAILURES}"
    exit 1
fi
echo "All gateway guard tests passed."
exit 0

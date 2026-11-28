# Changelog

All notable changes to this project are documented in this file.
Format based on [Keep a Changelog](https://keepachangelog.com/), dates in UTC.

## [4.2.0] - 2026-11-27

Unattended VPS reliability and optimization release. Fixes multiple bugs that
could cause silent alert drops, false-positive nightly warnings, OOM kills, or
failed Hermes/Docker/apt/npm updates during unattended operation.

### Fixed
- **DOWN system gateway was misclassified as a user gateway.**
  `restart_hermes_gateway()` checked `systemctl is-active hermes-gateway.service`,
  which returns inactive when the gateway crashed — causing recovery to fall
  through to `runuser` and fail with "System gateway restart requires root".
  `hermes_is_system_gateway()` now checks unit installation (`systemctl cat` /
  unit files) regardless of runtime state, and falls back to `systemctl restart
  hermes-gateway.service` if `hermes gateway restart` fails.
- **Systemd `--user` bus and user-local `PATH` missing under root systemd units.**
  `hermes_env_args()` now exports `~/.local/bin` (plus node/bun/volta/cargo bins
  if present) in `PATH`, and `XDG_RUNTIME_DIR` + `DBUS_SESSION_BUS_ADDRESS` when
  `/run/user/<uid>` exists, so `hermes update`, `hermes gateway restart`, and
  `gateway_is_running()` work reliably for non-root Hermes installs.
- **Symlink-dereferencing `chown` in `repair_hermes_install_ownership()`.**
  Now uses `chown -h` so root-owned venv symlinks (such as `venv/bin/python3 ->
  /usr/bin/python3`) never change ownership of system binaries.
- **`needrestart -b` parsing bug (`$3` instead of `$2`).** `needrestart -b`
  prints two fields (`NEEDRESTART-SVC: <unit>`), so `$3` was always empty and
  `needrestart -r a` never actually ran. Also exports `NEEDRESTART_SUSPEND=1`
  during `apt-get` so dpkg hooks do not run `needrestart` twice.
- **`DIAGNOSTIC_ENABLED` was ignored in `main()`.** Now skips
  `run_full_diagnostic` when `DIAGNOSTIC_ENABLED != "true"`.
- **Telegram notifications: literal `\n`, unescaped HTML, missing timeouts, and
  token on cmdline.** Switched to real newlines (`$'\n'`), added Bash-5.2-safe
  `html_escape()`, added `--connect-timeout 10 --max-time 30`, passed the URL
  via `curl --config -` so `TG_BOT_TOKEN` stays out of `/proc/cmdline`, truncated
  by character count (UTF-8 safe), and added automatic plain-text fallback on
  HTTP 400.
- **Reboot scheduling ordering bugs.** `schedule_compulsory_reboot()` now runs
  `shutdown -r` before sending the reboot notification (never falsely claiming
  reboot was scheduled on failure) and executes before `has_errors` is evaluated
  so scheduling failures properly fail the run.
- **Lock acquisition & log flush races.** `acquire_lock()` now runs before
  creating `$LOG_FILE` or repointing `last-run.log`, opens in append mode (`>>`)
  so blocked instances never truncate an active lock file, and `flush_and_exit()`
  waits for the `tee` process substitution before exiting.
- **Docker Compose updates ignored `config_files` and recreated unchanged
  containers.** Now passes explicit `-f` flags from Compose labels, drops
  `--force-recreate` so only changed containers recreate, and passes
  `--ignore-buildable` with fallback.
- **`npm outdated -g --format=json` was invalid.** Fixed to `--json` (previous
  flag never emitted JSON, causing `update_npm_packages` to always skip updates).
- **`uv tool upgrade --all` replaces brittle `uv tool list --format json`.**
- **False-positive nightly diagnostic alerts & duplicate critical alerts.**
  Added `-q` to `journalctl` (suppresses `-- No entries --`), switched `df` to
  POSIX `LC_ALL=C df -P /` (safe on long LVM device paths), added HTTPS fallback
  when cloud VPS hypervisors block ICMP to the default gateway, ignored clean
  `Exited (0)` containers while detecting `status=restarting` crash loops,
  improved `hermes doctor --fix` failure matching, and deduplicated alerts
  between `run_health_checks()` and `run_full_diagnostic()`.
- **Config security & precedence.** `validate_root_config_file()` now fails
  closed, uses `stat -L` (follows symlinks), also validates
  `SKILLS_INVENTORY_FILE`, and explicit environment variables now truly take
  precedence over `auto-update.conf` (matching SPEC.md §3.2).
- **Hindsight rollback on post-restart failure.** Now rolls back and restarts
  the service if `/version` or `/health` fails after restart (not only on import
  check failure), passes `HOME` of the venv owner, and accepts formatted JSON.

### Changed
- **Adaptive systemd memory limits.** Replaced hard `MemoryMax=1G` (which could
  OOM-kill `hermes update`'s Node/Vite build, `uv`, `pip`, or `dpkg` mid-update)
  with `MemoryHigh=70%` and `MemoryMax=85%`.
- **Unattended apt resilience.** Added `-o DPkg::Lock::Timeout=180` (waits for
  `apt-daily` / `unattended-upgrades`), Acquire retries/timeouts, automatic
  `dpkg --configure -a` recovery for interrupted states, per-phase command
  timeouts (`APT_TIMEOUT`, `DOCKER_TIMEOUT`, `SNAP_TIMEOUT`, `NPM_TIMEOUT`,
  `PYTHON_TIMEOUT`), and concise error excerpts in Telegram alerts.
- **Immediate same-run retry after Hermes git repair.** When consecutive failures
  trigger `git fsck/gc`, the script now retries `hermes update --yes` once in
  the same run instead of waiting another 24 hours.
- **Optional `REBOOT_MODE`** (`always` default | `required` | `never`) for
  dry-run testing or reboot-when-required setups while preserving compulsory
  reboot as the default.
- **`install.sh`** now honors `INSTALL_PREFIX` in the systemd service unit,
  creates `/var/lib/controlled-system-update` (`750`), and restarts the timer on
  reinstall so schedule changes take effect immediately.

### Added
- `tests/unit-test.sh` (15 assertions) and expanded `tests/gateway-guard-test.sh`
  (5 assertions), wired into CI and `e2e-test.sh`.
- Documented `REBOOT_MODE`, `UPDATE_HINDSIGHT`, `HERMES_UPDATE_FAIL_THRESHOLD`,
  `HERMES_STATE_DIR`, and per-phase timeout keys in `config/auto-update.conf`.

## [4.1.0] - 2026-09-27

### Fixed
- **Gateway restart privilege now matches gateway type.** A SYSTEM gateway
  (`systemctl is-active hermes-gateway.service`) refuses restart from a
  non-root user ("System gateway restart requires root"), so routing the
  recovery `hermes gateway restart` through the runuser privilege drop to
  `$HERMES_USER` made the recovery path dead code on root-hosted gateways
  (observed 2026-09-26/27: `hermes update` rc=1 → recovery → "requires root"
  → whole run marked failed even though the code had pulled fine).
  `restart_hermes_gateway` now detects the system unit and restarts as root
  (direct when EUID=0, else `sudo -n` with the log written via `sudo tee` to
  satisfy ShellCheck SC2024); user gateways keep the privilege drop.

### Added
- **Consecutive-failure escalation for `hermes update`.** Repeated identical
  fetch failures never self-heal by retrying (2026-09-22..27: corrupted git
  packs caused `BUG: builtin/pack-objects.c ... should_include_obj` on every
  nightly run with no escalation). After `HERMES_UPDATE_FAIL_THRESHOLD`
  (default 3, 0 = never) consecutive failures, the script runs bounded
  `git fsck` + `git gc --prune=now` on the install repo as the repo-owning
  user and escalates the Telegram notification to MANUAL INTERVENTION
  REQUIRED if repair cannot run. Counter persists in `HERMES_STATE_DIR`
  (default `/var/lib/controlled-system-update`) and resets only on a clean
  rc=0 update (a "recovered" run still counts).
- SKILL.md documents both pitfalls and the two new config keys.

## [4.0.0] - 2026-09-22

### Removed
- **LLM auto-remediation removed entirely.** The diagnostic → LLM → remediate
  loop (`llm_get_remediation`, `is_command_safe`, `run_diagnostic_and_reminate`,
  `detect_llm_api_key`), all LLM config options (`LLM_REMEDIATION_ENABLED`,
  `LLM_API_URL`, `LLM_MODEL`, `LLM_API_KEY`, `LLM_TIMEOUT`,
  `LLM_MAX_REMEDIATION_ATTEMPTS`, `REMEDIATION_CMD_TIMEOUT`,
  `REMEDIATE_ON_ACTIONABLE_ONLY`, `DIAGNOSTIC_ADVISORY`), and the actionable/
  advisory finding classification have been removed. A clean reboot is a
  simpler, more reliable recovery than asking a model to patch a broken host
  unattended at 01:00.

### Changed
- **Compulsory server reboot after every run.** `AUTO_REBOOT` (opt-in, default
  false) is replaced by `schedule_compulsory_reboot()` — the server reboots
  after every update run regardless of `/var/run/reboot-required`. `REBOOT_DELAY`
  (default 5 minutes) provides a grace period; cancel with `shutdown -c`.
- **Diagnostic retained for reporting only.** `run_full_diagnostic()` still
  runs and writes the diagnostic report, but no remediation is attempted.
- **`tests/safety-gate-test.sh` renamed to `tests/gateway-guard-test.sh`.**
  Only the gateway restart deadlock guard test is retained; all
  `is_command_safe()` assertions are removed (the function no longer exists).
- **CI workflow updated.** The `safety-gate` job is now `gateway-guard`.

### Rationale
The LLM auto-remediation feature was the source of three production incidents
(§8.1–8.3 in SPEC.md): log lines executed as commands, a foreground gateway
hung the systemd unit, and a gateway restart deadlock. While each was fixed
with increasing layers of safety controls (allowlist, blocklist, metacharacter
rejection, per-command timeouts, deadlock guards), the fundamental approach of
asking a model to fix a broken host unattended is inherently fragile. A
compulsory reboot achieves the same goal — a clean state after updates — with
zero risk of executing a wrong command.


## [3.2.0] - 2026-09-19

### Added
- **Immediate critical Telegram alerts.** `add_error` now sends a `🚨 CRITICAL`
  Telegram message the moment a high/critical error is recorded (apt/Docker/
  Hermes failures, gateway down, disk usage critical, broken packages), instead
  of waiting for the end-of-run summary. Controlled by `NOTIFY_IMMEDIATE`
  (default `true`; set `false` for summary-only notifications).

## [3.1.0] - 2026-09-19

### Changed
- **Timer now runs at 01:00 SGT (Asia/Singapore) instead of 04:00 (server-local time).**
  `OnCalendar=*-*-* 01:00:00 Asia/Singapore` pins the schedule to UTC+08
  regardless of the host's timezone setting. Re-run `install.sh` (or
  `systemctl daemon-reload`) to apply.

## [3.0.1] - 2026-09-17

Follow-up to 3.0.0, found while verifying 3.0.0 on the reference host.

### Fixed
- **`hermes gateway restart` could deadlock the update run.** The command
  drains in-flight agent turns before stopping (up to
  `agent.restart_after_turn_timeout` + `restart_drain_timeout`, observed as a
  ~1995s budget). When the script runs *inside* a Hermes agent session — an
  operator invoking it from a session rather than via the systemd timer — the
  gateway waits for the very process that asked it to restart, and that
  process waits for the gateway. Neither yields; only an outer timeout breaks
  it. A verification run was SIGTERMed at 900s this way.
  `restart_hermes_gateway()` now detects an agent session (`HERMES_AGENT`,
  `AI_AGENT`, `HERMES_UI_SESSION_ID`) and skips the restart with a warning
  telling the operator to run it manually. The systemd timer path, where
  those variables are unset, is unaffected.
- The gateway restart was bounded by `HERMES_SKILLS_TIMEOUT` (600s), which is
  semantically wrong and smaller than the gateway's own drain budget. It now
  has a dedicated `HERMES_GATEWAY_RESTART_TIMEOUT` (default 600s).
- An LLM-suggested `hermes gateway restart` bypassed the guard by going
  through the generic remediation executor. It is now routed through the
  guarded helper.

### Added
- `HERMES_GATEWAY_RESTART_TIMEOUT` config option.
- Two safety-gate assertions covering the deadlock guard and its budget
  (46 assertions total).

## [3.0.0] - 2026-09-17

Incident-driven hardening release. On 2026-09-16 a production run was killed
by `TimeoutStartSec` after the LLM remediation loop executed its own log
output as shell commands and then ran `hermes gateway run --replace` in the
foreground. Both faults, and the class of faults behind them, are fixed here.
Also adds Ubuntu 26.04 LTS (Resolute Raccoon) and arm64 support.

### Fixed
- **Log lines were executed as remediation commands.** `log()` wrote to
  stdout, and `llm_get_remediation()` returns its command list on stdout via
  command substitution, so every `[INFO] …` line emitted inside that function
  was spliced into the command list and run. All logging now goes to stderr;
  only data goes to stdout. (Root cause, 2026-09-16.)
- **`hermes gateway run --replace` hung the systemd unit.** The command runs
  a gateway in the foreground and never returns, so the update service ran
  until systemd terminated it 55 minutes later. Foreground/never-ending
  commands are now blocklisted, and `hermes gateway restart` (bounded) is the
  supported remediation. (Root cause, 2026-09-16.)
- **`Umask=0077` in the systemd unit was silently ignored** — the correct
  directive is `UMask=` (capital M). systemd logged
  `Unknown key name 'Umask'` on every daemon-reload and the unit ran with the
  default umask. CI now fails on the typo.
- **Gateway detection produced false positives.** `pgrep -f
  'hermes.*gateway run'` matched any process whose command line merely
  mentioned those words — an admin's grep, this script's own subshell, an
  agent session. On the reference host the old pattern matched 3 processes
  where 1 gateway was running. Replaced with `gateway_is_running()`, which
  matches the real interpreter invocation and accepts the systemd unit state.
- **A partially failed `hermes update` aborted the phase** even when the new
  code had been pulled and installed successfully and only the updater's own
  gateway relaunch had crashed (e.g. `ImportError` from mixed `sys.modules`).
  This exact failure occurred on 2026-09-16. The script now attempts a
  bounded `hermes gateway restart` and reports a recovered warning instead of
  a hard error.
- `hermes doctor` is now run under a timeout in both the update and
  diagnostic phases; it could previously block on network probes.

### Security
- **Remediation is now allowlist-gated, not blocklist-only.** A command must
  match a known-safe remediation form (`systemctl restart <unit>`, `docker
  restart <container>`, `apt-get install -f`, `dpkg --configure -a`,
  `journalctl --vacuum-*`, `hermes gateway restart`, …) before the blocklist
  is even consulted. A blocklist alone cannot be sound against free-form text
  produced by a model.
- **Shell metacharacters are rejected outright** (`;` `|` `&` `` ` `` `$(` `>` `<`).
  Previously an allowed verb could smuggle arbitrary commands, e.g.
  `systemctl restart nginx; rm -rf /var`.
- **`eval` removed** from the remediation path. Commands are split into an
  argv array and executed directly.
- **Per-command hard timeout** (`REMEDIATION_CMD_TIMEOUT`, default 120s), so
  no single command can consume the unit's whole time budget again.
- Text that looks like a log line is rejected as a command (defence in depth
  against the root cause above).
- New `tests/safety-gate-test.sh`: 44 assertions covering both incident
  regressions, metacharacter smuggling, destructive commands and
  never-ending commands. Wired into CI.

### Added
- **Ubuntu 26.04 LTS (Resolute Raccoon) support.** Runtime detection of OS
  ID/version/codename, `uname -m`, `dpkg --print-architecture` and the apt
  major generation. All package operations continue to use `apt-get`, which
  is the stable scripting interface across apt 2.x and apt 3.x.
- **arm64/amd64 portability.** Docker pulls are pinned to the host
  architecture (`--platform linux/arm64` / `linux/amd64` / `linux/arm/v7`),
  so mixed fleets cannot silently acquire an emulated image from an
  incomplete manifest list. No GNU-coreutils-only behaviour is relied upon
  (Ubuntu 25.10+ ships Rust uutils coreutils).
- **apt 3.x rollback guidance**: on a failed upgrade on Ubuntu 26.04+, the
  error output and Telegram message point at `apt history-info 0` /
  `sudo apt history-undo 0`.
- **Actionable vs advisory diagnostic findings.** Journal noise, memory
  pressure and load average no longer trigger the LLM remediation loop; they
  are reported only. Controlled by `DIAGNOSTIC_ADVISORY` (default:
  `journal memory load`) and `REMEDIATE_ON_ACTIONABLE_ONLY` (default: true).
  This stops nightly remediation churn on a healthy-but-busy host.
- `NOTIFY_LEVEL` (`error` | `warning` | `always`) to control Telegram volume.
- `INCLUDE_PHASED_UPDATES` to opt into Ubuntu phased updates fleet-wide.
- Reboot detection checks `/run/reboot-required` as well as
  `/var/run/reboot-required`, and logs the packages requiring the reboot.
- Platform line (OS, codename, arch, apt generation, kernel) in the startup
  log, the diagnostic report header and every Telegram notification.
- Preflight abort with a clear message when `apt-get` is absent.
- `CSU_SOURCE_ONLY=1` sourcing guard so the script's functions can be unit
  tested without running an update.
- CI matrix: syntax + safety-gate tests on `ubuntu-24.04`,
  `ubuntu-24.04-arm` and `ubuntu-latest`; a systemd unit-file job that
  rejects silently-ignored directives.

### Changed
- `TimeoutStartSec` raised from 3600 to 5400 seconds. A full run includes
  `hermes update`, which rebuilds the web UI; on slower arm64 hosts that plus
  a large image pull crowded the old one-hour budget. Every inner phase keeps
  its own tighter timeout, so this is only a backstop.
- The LLM system prompt now states the allowlist explicitly and forbids
  foreground commands, so rejected suggestions are rare rather than routine.

### Upgrade notes
- Re-run `sudo bash install.sh`. Existing configuration is preserved and the
  new template lands as `auto-update.conf.dist`.
- `systemctl daemon-reload` is required for the `UMask` and
  `TimeoutStartSec` changes to take effect.
- Behaviour change: advisory-only findings no longer trigger remediation.
  Set `REMEDIATE_ON_ACTIONABLE_ONLY="false"` to restore 2.x behaviour.

## [2.6.0] - 2026-09-05

### Added
- Full post-update diagnostic (`run_full_diagnostic`): dpkg audit, apt-get check for broken dependencies, systemd failed units, journal errors (last 30 min), Docker container health (unhealthy + exited/dead), Hermes gateway status + `hermes doctor`, disk usage (all mounts), memory, network gateway reachability, DNS resolution, listening ports summary, dmesg errors, load average
- LLM-based auto-remediation (`llm_get_remediation`, `run_diagnostic_and_remediate`): sends diagnostic report to an OpenAI-compatible LLM API, parses suggested remediation commands, safety-checks each against a blocklist, executes safe ones, re-runs the diagnostic — repeats up to `LLM_MAX_REMEDIATION_ATTEMPTS` (default: 3) rounds
- Command safety blocklist (`is_command_safe`): blocks `rm -rf /`, `mkfs`, `dd of=/dev/`, `shutdown`, `reboot`, `halt`, `fdisk`, `parted`, `wipefs`, `chmod -R 777 /`, fork bombs, `curl|sh`, `apt-get remove/purge`, `systemctl disable/mask`, `pip/npm uninstall`, and other destructive patterns
- LLM API key auto-detection from `~/.hermes/.env` (`OPENROUTER_API_KEY` then `OPENAI_API_KEY`)
- New config options: `DIAGNOSTIC_ENABLED`, `LLM_REMEDIATION_ENABLED`, `LLM_API_URL`, `LLM_MODEL`, `LLM_API_KEY`, `LLM_TIMEOUT`, `LLM_MAX_REMEDIATION_ATTEMPTS`
- Diagnostic report saved to `/var/log/controlled-system-update/diagnostic-report.txt`
- README and SKILL.md documentation for the diagnostic + remediation feature

### Security
- LLM-suggested commands are validated against a conservative blocklist before execution — destructive commands (rm -rf, mkfs, dd, shutdown, reboot, purge, curl|sh, etc.) are blocked and logged
- LLM API key is never exported to child processes (loaded via direct variable assignment, not `set -a`)

## [2.5.0] - 2026-09-03

### Fixed
- `hermes update` no longer fails with git's "dubious ownership" error when the systemd service runs as root but the hermes-agent git repo is owned by a regular user (e.g. `/home/ubuntu`): all hermes invocations now run as the repo-owning user via `runuser` privilege drop instead of weakening git's `safe.directory` protection
- `timeout` no longer fails with "failed to run command 'hermes_privileged_cmd'" — the privilege wrapper now encloses `timeout` (a shell function cannot be exec'd by `timeout(1)`)

### Added
- `HERMES_USER` auto-detection (owner of the resolved Hermes user home) with config/env override
- uv tool updates also run as the Hermes user — root-owned files in a user home cause later breakage
- Update log now records which user the Hermes updater runs as

## [2.4.0] - 2026-09-03

### Changed
- Hermes paths (`HERMES_CLI`, `HERMES_USER_HOME`, `HERMES_HOME`) are now auto-detected at runtime instead of defaulting to `/root` — works out of the box on hosts where Hermes runs as a regular user (e.g. `/home/ubuntu`)
- Detection order: CLI from PATH then common install locations; user home from the running gateway process owner, then the CLI binary owner; `HERMES_HOME` defaults to `<user home>/.hermes
- Config/env values override detection; the shipped config template no longer hardcodes `/root` paths
- `uv` lookup falls back to `uv` on PATH when not under `HERMES_USER_HOME/.local/bin`

### Fixed
- e2e-test.sh no longer hardcodes `/root/.hermes` for the local skill check

## [2.3.0] - 2026-09-02

### Added
- Hermes external skill check/update/audit phase (`HERMES_SKILLS_MODE`, `HERMES_SKILLS_AUDIT`, `HERMES_SKILLS_SCOPE`, `HERMES_SKILLS_TIMEOUT`)
- Optional required-skill inventory verification (`hermes-skills.conf`, `HERMES_REQUIRED_GITHUB_SKILLS`)
- `run_hermes_with_timeout` helper for consistent skill command execution
- Hermes profile and command timeouts (`HERMES_HOME`, `HERMES_USER_HOME`, `HERMES_UPDATE_TIMEOUT`)
- Non-destructive test mode (`RUN_DESTRUCTIVE_TESTS` gate in e2e-test.sh)
- Configuration ownership and permissions validation before sourcing
- `AUTO_REMOVE` config option (opt-in, default: false)
- `last-run.log` is now a proper symlink (via `ln -sfn`)
- `Umask=0077` on systemd service unit
- `permissions: contents: read` on CI workflow

### Changed
- Hermes updates now use the supported `hermes update --yes` workflow (replaces custom git pull/uv sync/gateway restart logic)
- Bundled skills are synchronized by the Hermes updater (not manually)
- Reboot scheduling occurs only after all update and verification phases (services are not stopped prematurely)
- Existing configuration is preserved during reinstall (new template installed as `.dist`)
- Risky global npm, uv-tool, autoremove, and reboot operations are opt-in (default: false)
- Docker Compose projects are identified using Compose labels (not container names)
- Docker image updates grouped by Compose project for efficient batch recreation
- CI action pinned to version tag instead of `@master`
- Lock error message uses `lslocks` for PID lookup instead of reading lock file content

### Fixed
- Lock tests now acquire a real `flock` (no longer write a fake PID into the lock file)
- E2E tests preserve command exit status (no longer masked by `|| true`)
- Tests no longer perform live updates unless explicitly authorized (`RUN_DESTRUCTIVE_TESTS=true`)
- Official Docker Hub images (e.g. `nginx:latest`, `postgres:17`) are no longer misclassified as local
- `--force-confmiss` removed (was restoring intentionally deleted conffiles, contrary to config-preservation policy)
- `set -a`/`set +a` removed (Telegram secrets are no longer exported to every child process)
- `last-run.log` is now a symlink as documented (was a regular duplicate file)
- Removed unused `LOCK_TIMEOUT` and `HERMES_VENV` configuration variables
- Removed unused `HERMES_DIR`, `HERMES_WEB_DIR`, `UV_BIN` (replaced by Hermes CLI path and `HERMES_USER_HOME`)

### Security
- Configuration secrets are no longer exported to every child process
- CI actions are pinned (no longer using `@master`)
- Hermes skill updates now cover all provenance-tracked external skills (GitHub, URL, tap, hub, community), not just hub-installed
- Hermes skill updates retain scanner enforcement and never use automatic `--force`
- Configuration file ownership (root) and permissions (no group/other write) validated before sourcing

## [2.2.0] - 2026-09-01

### Changed
- Lock mechanism replaced with atomic `flock` (eliminates TOCTOU race condition and stale lock issues)
- Removed `set -e` in favor of explicit error handling via `add_error`/`add_warning` pattern
- `dist-upgrade` now opt-in via `DIST_UPGRADE` config (default: false — safer for automatic mode)
- Docker compose file detection now checks `docker-compose.yml`, `docker-compose.yaml`, `compose.yml`, `compose.yaml`
- Config file installed with permissions 600 (was 644 — contains bot token)
- Load average check no longer depends on `bc` (uses awk + bash arithmetic)
- Bare `except: pass` in inline Python replaced with `except Exception:`
- Removed unused `SCRIPT_DIR` variable

### Added
- `needrestart` integration: automatically restarts services after library upgrades (if installed)
- Log rotation: auto-deletes log files older than `LOG_RETENTION_DAYS` (default: 30)
- Pre-reboot graceful shutdown: stops Docker containers and Hermes gateway before `shutdown`
- GitHub Actions CI workflow with ShellCheck linting
- `CHANGELOG.md`
- `DIST_UPGRADE` config option
- `LOG_RETENTION_DAYS` config option

### Fixed
- Lock file race condition (test-then-set → atomic flock)
- Log files growing indefinitely (no cleanup → 30-day retention)
- Docker compose detection missing `.yaml` and `compose.yml`/`compose.yaml` variants

## [2.1.0] - 2026-09-01

### Changed
- `AUTO_REBOOT` default changed from false to true
- Pre-reboot Telegram notification sent so user is alerted before reboot

### Added
- `REBOOT_DELAY` config option (default: 5 minutes)

## [2.0.2] - 2026-08-31

### Fixed
- Duplicate logging via tee
- Docker local image filter improved
- Config path resolution

## [2.0.0] - 2026-08-31

### Added
- Fully automatic unattended update mode via systemd timer (daily 04:00)
- Updates: OS packages, Snap, Docker images, Hermes Agent, Python/uv tools, npm globals
- Telegram notification on failure/warnings only (silent on success)
- Lock file, low system priority, health checks, config file

## [1.0.0] - 2026-08-30

### Added
- Initial release: staged OS + Hermes update skill with compatibility pre-checks
- Manual SRE procedure with GO/NO-GO gate, dry-run, staged execution, post-verification

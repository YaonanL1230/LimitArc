# LimitArc Technical & Operational Reference

This document holds the detailed operational, protocol, scheduling, storage, and compatibility reference for **LimitArc**. For quick installation and overview, see [README.md](../README.md) ([简体中文](../README_ZH.md)).

> [!NOTE]
> Menu bar labels and native dialog strings inside the app are currently in Simplified Chinese. Both Chinese UI labels and their English meanings are noted where helpful.

## Table of Contents

- [1. Schedule & Power Wake](#1-schedule--power-wake)
- [2. Scheduled Antigravity Wake](#2-scheduled-antigravity-wake)
- [3. Codex Accounts & Custom API Routing](#3-codex-accounts--custom-api-routing)
- [4. Custom API Connection Monitoring](#4-custom-api-connection-monitoring)
- [5. Quota Display, Banked Resets & Pace Forecasting](#5-quota-display-banked-resets--pace-forecasting)
- [6. Google Antigravity Quota & Multi-Account Switching](#6-google-antigravity-quota--multi-account-switching)
- [7. Desktop Orb, Cards & Code Signing](#7-desktop-orb-cards--code-signing)
- [8. Execution, Concurrency & Sleep Protection](#8-execution-concurrency--sleep-protection)
- [9. Storage, Retention & Test Suites](#9-storage-retention--test-suites)
- [10. Compatibility Notes](#10-compatibility-notes)

---

## 1. Schedule & Power Wake

LimitArc starts without saved accounts or scheduled wake periods. It uses the system's IANA time zone by default. `config/defaults.json` supplies shared defaults, `config/local.example.json` shows the empty template, and the ignored `config/local.json` stores local overrides:

```json
{
  "target_timezone": "system",
  "target_times": ["09:00", "14:00"]
}
```

### Scheduler behavior

- When installed via `./src/install.sh`, the `launchd` agent checks every 60 seconds.
- Due slots use the configured calendar date and an offset-bearing timestamp. After a delayed Mac wake, Codex can catch up both periods on that calendar date.
- Use **设置 → 定时唤醒 → 编辑唤醒时间…** (Settings → Scheduled Wake → Edit Wake Times) to configure up to two daily times. The native time picker uses `target_timezone`, writes `target_times` to `config/local.json`, and synchronizes macOS power wake to **1 minute earlier**.
- Choosing a time that has already passed today can trigger today's new slot on the next 60-second check.
- Each quota tile displays today's completed-period count below its quota bars (e.g., `今日完成 0/2`). A checkmark appears once all enabled accounts succeed for that period. Disabled periods are labeled `已跳过` (Skipped) and excluded from the denominator.
- Both daily periods can be unchecked in the wake settings subview; hover over the wake summary or schedule editor row to see the next period and its local wake time.

### macOS `pmset` synchronization

- macOS provides one system-wide repeating wake slot. LimitArc advances that slot to the next enabled period during its existing checks (including at the start of each run).
- Automatic advancement checks `pmset -g sched` against the next local wake time and runs `sudo -n pmset repeat` when noninteractive sudo is permitted.
- If `sudo` requires a password, the runner continues and the CLI/menu surface a synchronization prompt. Authorize manually in Terminal with:

```sh
python3 src/wake.py power-install
```

- Project-owned repeating plans are updated in place; unrelated repeating plans are reported as a conflict. When all Codex accounts and Antigravity wake targets are disabled, the project-owned repeating wake is paused automatically while Apple/other one-time events are preserved.
- Ownership and before/after evidence are stored in `.local/power/`. `pmset` uses minute precision. No root helper or passwordless `sudo` rule is installed.
- A Mac asleep across a Daylight Saving Time (DST) transition may not run the sync check until it wakes, and can initially wake at the previous repeating wall-clock time.

---

## 2. Scheduled Antigravity Wake

The daily launch agent can optionally run the currently signed-in local Antigravity CLI session on the shared schedule (Codex account switches, results, and retries remain isolated to Codex). Configure it in **设置 → 定时唤醒** or in `config/local.json` after installing the app bundle:

```json
{
  "agy_wake": {
    "enabled": false,
    "targets": [
      {
        "account_id": "current",
        "pool": "gemini",
        "model": "gemini-4-hydrogen-low"
      }
    ]
  }
}
```

Use `"account_id": "current"` and at most one model per pool (`gemini` and `claude_gpt`). By default LimitArc chooses the lightest cached model per pool (`gemini-4-hydrogen-low` and `claude-sonnet-5-5-low` fallback, updated from `agy models` and cached in `.local/state/agy-models-cache.json`). You can override or refresh available pool models in **设置 → 定时唤醒**.

### Preview, pilot runs & verification

| Command | Purpose |
| :--- | :--- |
| `python3 src/wake.py agy-preview` | Checks CLI availability, model availability, and quota before enabling; sends no model prompt. |
| `python3 src/wake.py agy-status` | Prints `next_scheduled_slot` and post-slot `status` + `verification` results. |

- **One-slot pilot**: Set `agy_wake.only_slot` to the offset-bearing minute printed as `next_scheduled_slot` by `agy-status`, set `enabled` to `true`, and omit `only_slot` once ready for recurring runs.
- **Late wake & jitter**: When the Mac wakes late, Antigravity considers only the latest due slot on the schedule date. Scheduled runs apply bounded random jitter (`5–25s` initially, `4–12s` between pools) capped against the batch deadline.
- **Execution guardrails**: Requires Antigravity CLI **1.5.22 or later**, runs the unmodified `agy` CLI in a temporary empty workspace under your normal user environment, checks both quota limits via `agy usage --output-format json`, verifies models via `agy models`, skips an already active window, disables AI-credit fallback and tool use, and allows at most one attempt per pool per slot.
- LimitArc checks the Keychain login revision before reading quota, before sending a prompt and during verification. An unreadable revision blocks the preflight. If the login changes before sending, the run stops. You can retry manually after a new preview confirms eligibility and the record shows that no prompt was sent. A change during verification leaves the window unverified.
- **Ledger & verification**: A timeout or lost response records an unknown result. `status` tracks request completion, while `verification` checks whether fresh Google quota readings confirm a new 5-hour window (requiring quota usage and a stable reset timestamp anchored to the request, rather than a drifting idle estimate). Private history lives in `.local/state/agy-runs.sqlite3` with normalized evidence in `work/agy-runs/`.

---

## 3. Codex Accounts & Custom API Routing

### ChatGPT subscriptions (up to 8 isolated profiles)

- LimitArc is designed for switching between a single user's own legitimate personal and work ChatGPT accounts (up to 8 isolated profiles under `.local/accounts/`), not for multi-user sharing or automated bulk rotation.
- Browser sign-in creates an independent `.local/accounts/` directory and enables that account by default. Authorization is bounded to 10 minutes; completed logins are retained even if activation fails so they can be re-enabled from the panel. Duplicate authorization updates/enables the existing profile.
- Selecting a ChatGPT subscription switches the running shared Codex server through its local control socket, verifies the server's account before updating the badge and menu bar percentages, refreshes quota in the background, and saves `~/.codex/auth.json` atomically with mode `0600` for future CLI starts.
- Live switching uses the experimental `chatgptAuthTokens` login flow ([OpenAI app-server authentication](https://learn.chatgpt.com/docs/app-server#3c-log-in-with-externally-managed-chatgpt-tokens-chatgptauthtokens)). Keep LimitArc running so its helper maintains the local socket for token-renewal RPCs (tokens are kept out of helper output).
- LimitArc checks the saved token format and expiration before switching. Without a shared server, a successful switch saves the default for future sessions. The Codex CLI handles renewal and service authorization.
- Before overwriting `~/.codex/auth.json` during a switch, LimitArc backs up the previous default to `.local/backups/default-auth-before-switch.json` and checks for intervening changes. Reconnecting the renewal helper preserves a different default selected by another client. The helper updates the default during renewal only when the email, workspace and previous refresh token match and the file is unchanged.
- If the running server accepts a switch but the default cannot be saved, LimitArc reports both outcomes. The helper follows the confirmed live account. Check the default before restarting Codex. If LimitArc cannot verify the current account, it blocks profile removal.
- Shared-server CLI sessions (including connected Codex terminals or clients) receive the account change; run `/status` to see the updated account. Standalone `--no-daemon` sessions, custom `CODEX_HOME` sessions, and clients bound to a different server require their own switch or restart.

### Custom OpenAI Responses-compatible API routes

- API setup accepts an OpenAI Responses-compatible base URL, an API key, and an optional short display name (≤ 40 characters, saved in `.local/state/api-connections.json`).
- Adding the same normalized URL prompts before replacing its key. Canceling this prompt keeps the previous key. If the saved connection changes during confirmation, reopen the form to review it. If a task starts after saving, the switch prompt explicitly offers to keep the saved connection and defer switching.
- The current API badge requires a matching endpoint, authentication method and key path. If another client changes the route, select the saved connection again to restore it. LimitArc keeps a key referenced by a modified route until you switch away.
- **Transport & key validation**: Remote URLs must use `https://`; `http://` is permitted only for loopback addresses (`localhost`, `127.0.0.1`, `::1`). Keys must be `1–4096` visible ASCII characters with no whitespace.
- **Private key storage**: Keys are stored in `.local/state/api-keys/` (`0600` files inside `0700` directory); Codex `config.toml` references the key file path rather than embedding raw keys.
- **Re-applying & restoring config**: Before restoring a ChatGPT profile, LimitArc backs up the previous `config.toml` to `.local/backups/config-before-chatgpt-switch.toml`.
- **Optional CC Switch compatibility**: If your Codex configuration uses the shared `custom` provider convention (such as with [CC Switch](https://github.com/farion1231/cc-switch)), LimitArc preserves `custom` as the provider ID across switches and picks up locally generated model catalogs for exact URL matches. Open **设置 → 账号与连接**, click **重新应用** on the selected API and confirm **重新应用配置** to adopt the shared ID or reload an updated local catalog.
- **Active sessions**: LimitArc prompts for confirmation if an active task is detected on the shared Codex server. Running Codex processes or external client tabs may retain the previous endpoint/model catalog until reopened, or you can use *"Fork from this response"* below the last completed reply if the provider ID differs.

#### Updating a connection from a local script

Pass the URL, key and optional display name as JSON on standard input to `api-preview`. Show the returned URL, replacement flag and task status to the user. After confirmation, pass the same JSON to `api-add --token <revision>` using the preview’s revision. Include `--tasks-confirmed` only after the user accepts the warning about an active or unknown task. If the connection or task status changes, repeat the preview. Keep the key out of command arguments and logs.

### Account wake toggles, wake models & retries

- Toggling an account's **自动唤醒** switch in **设置 → 定时唤醒** atomically updates its `enabled` flag in `config/local.json`. Disabled accounts are skipped by scheduled and manual runs while remaining selectable for interactive switching.
- Codex scheduled/manual wake requests default to the lightest visible model discovered in `models_cache.json` (e.g., `gpt-6-luna`) at its lowest reasoning effort (e.g., `low`), passed via `--model` and `-c model_reasoning_effort="..."` alongside `--ignore-user-config`. You can override `codex_wake_model` / `codex_wake_reasoning_effort` in **设置 → 定时唤醒** (stored in `config/local.json`).
- Menu-triggered manual runs and retries first check fresh server quotas (both 5-hour and weekly > 0) and require explicit user confirmation; opening the preview never sends a model prompt.
- Post-run quota verification checks for a fresh reading within 90 seconds. If post-run verification fails, details report `重置未验证` (Reset Unverified); unchanged future 5-hour reset timestamps with matching fingerprints report `已执行 · 未重置`.
- Failed scheduled account runs offer **重试唤醒** (Retry Wake) bound by a context token (invalidated if the date, account enablement, or source run changes). Original failures remain in SQLite, linked retries live in `wake_retries`, and independent manual runs (`./src/wake.sh --manual`) never count toward today's scheduled completion denominator.

---

## 4. Custom API Connection Monitoring

In **设置 → 账号与连接 → 连接健康监控 → 监控连接** (Settings → Accounts & Connections → Connection Health → Monitor Connection), choose a saved API route or **不监控** (Do Not Monitor). Selection tracks the route ID across renames and persists across restarts.

### Active health checks (opt-in)

- **自动健康检测** (Auto Health Check) is **off by default**. When enabled, it runs a standalone generation check on startup and every **5 minutes** while LimitArc is running and the Mac is awake.
- It sends a small `POST /responses` request (30-second deadline, 256-token output limit, 60-second manual cooldown) using the saved URL/key, optional per-connection **检测模型 / 推理档位** override (configured in **设置 → 账号与连接 → Codex 自定义 API**, without altering Codex's active default model), or otherwise the matching CC Switch model catalog default (or Codex `config.toml` fallback for the same exact URL), and environment or macOS HTTP(S) proxy settings. Because each generation probe can consume API credits, **⌘R** quota refreshes never trigger a generation check.
- **Outage confirmation, freshness & signal fusion**:
  - HTTP `401` (auth), `403` (access denied), and `407` (proxy auth) are distinguished in details, alongside HTTP status codes for `400`, `408`, `429`, `504`, and `5xx`.
  - Transport/DNS/TLS errors, mid-stream disconnections (`stream`), `504`, and `5xx` upstream errors schedule one confirmation probe **8 seconds** later (showing `复检中…` while pending). Two consecutive outage failures confirm an outage dated to the first failure; auth/rate-limit/incompatible responses and transient single failures do not start outages, and manual checks during an active outage do not duplicate disconnection counts.
  - Active results expire after **10 minutes** (`未检测`) and are cleared on sleep/wake; system wake triggers a 25-second silent grace period. Sleep, restarts, route switches, and sampling gaps break continuity without fabricating durations.
  - For the monitored route, active probes are fused with passive Codex log observations (`APIHealthFusion`): newer or recent (`≤ 180s`) real Codex failures/retries override a passing periodic probe (`调用失败` / `重试中…`) and trigger an opt-in reactive recheck (cooldown-bounded and suppressed for 5 minutes if the light probe still passes), while newer real Codex completions can clear stale active failures.
- **Statistics dashboard (`断连统计与仪表盘`)**:
  - Backed by `.local/state/emerald-health.sqlite3` (disabling checks or removing a route preserves history).
  - Provides **按小时** (24 hourly stacked bars), **按星期** (7 daily totals; click a day to drill down), and a long-term weekday × hour heatmap with configurable range (`4 weeks`, `12 weeks`, `all`), metric (`disconnections per 100 monitored hours`, `raw count`, `availability rate`), and reporting zone (`UTC+8` default or local time zone).

### Passive monitoring for other API routes

- Non-selected saved API routes remain strictly **passive** (zero network probes).
- Every 2 seconds, LimitArc inspects metadata on Codex's local SQLite log (`~/.codex/logs_2.sqlite`), turn history, and WAL files, parsing only newly committed log IDs matching `<base_url>/responses`:
  - **Green**: Fresh linked completion (valid for 10 minutes).
  - **Yellow**: Active observed stream or retry on an in-flight turn.
  - **Red**: Recorded request failure (cleared by a subsequent linked completion).
  - **Gray**: Expired evidence (> 10 minutes) or unverified Codex log format.

---

## 5. Quota Display, Banked Resets & Pace Forecasting

### Codex quota & reset cards

- LimitArc polls the official Codex `account/rateLimits/read` endpoint for the selected or visible accounts. The default background interval is **30 seconds**. Set a whole number from 30 to 86,400 seconds in **设置 → 通用与外观 → 启动与后台刷新**. Press Return or leave the field to save. The menu app stores both services’ intervals in macOS preferences. The account card shows the plan and the 5-hour, weekly, or 30-day windows returned by that account’s `codex` bucket ([Codex App Server protocol](https://learn.chatgpt.com/docs/app-server#6-rate-limits-chatgpt)).
- **Quota color scale**:
  - `40–100%`: Blue (5-hour) / Teal (weekly and 30-day)
  - `20–39%`: Amber
  - `6–19%`: Orange
  - `0–5%`: Red (`0%` or unavailable leaves track empty; unavailable renders `–`)
- A confirmed plan change replaces the previous windows. When the last known paid term has ended, the card shows `套餐待确认` until the service confirms the current plan. A rejected login shows `需重新授权`. Transient network failures retain applicable cached readings labeled `缓存` (Cached) with hover timestamps/errors. Passed reset timestamps display `已重置 · 估算` at 100% until replaced by fresh server data.
- **Burn-rate / pace forecasts**: Hover any quota bar to inspect observed burn-rate and pace projections once enough real samples exist.
- When a login changes during a quota read, LimitArc discards the result. If the email and workspace still match, it retries once. A successful reading becomes eligible for refresh as soon as a reset passes. Failed reads retain their retry delay.
- A switch suggestion appears when the active subscription has `≤ 5%` of its 5-hour quota left and another healthy saved account has `≥ 20%` remaining. Stale readings, estimates and failed reads are excluded.
- **Banked rate-limit reset credits**: The ticket badge displays days until the earliest known expiry (`> 14d` green, `8–14d` orange, `≤ 7d` red, or `0 张可用`). Cached under `.local/banked-resets/` per account identity. **官方查看** opens Codex Usage settings in the browser; **使用** / **核对** invoke the documented earned reset RPC with persistent idempotency keys ([How resets work in Codex](https://help.openai.com/en/articles/20001498-how-resets-work-in-codex), [Earned rate-limit reset RPC](https://learn.chatgpt.com/docs/app-server#8-earned-rate-limit-resets-chatgpt)).
- **Provider status badges**: Read-only background polling of OpenAI and Google Cloud status summaries displays clickable incident badges next to service titles when outages occur.

### Notifications & keyboard shortcuts

Configure macOS notifications under **设置 → 通知与诊断 → 系统通知提醒** (low quota ≤ 20% / ≤ 5%, confirmed reset recovery, wake failures, and confirmed API monitor outages).

| Shortcut / Action | Behavior |
| :--- | :--- |
| `⌘1` / `⌘2` / `⌘3` | Switch popover tab (**概览** Overview / **Codex** / **Antigravity**) |
| `⌘R` | Force refresh active tab (Overview refreshes both quota services) |
| `⌘,` | Open **设置** (`LimitArc · 设置`) |
| `⌘Q` | Quit LimitArc (or right-click menu bar icon) |
| `Esc` | Return from subview, or press again to dismiss popover |

---

## 6. Google Antigravity Quota & Multi-Account Switching

LimitArc supports enrolling and manually switching up to **8** of your own personal/work Google Antigravity accounts while enforcing five strict non-abuse boundaries so provider traffic matches standard single-account official CLI/Desktop usage:

- **Five hard boundaries**:
  1. **Zero third-party OAuth/API network calls**: Never sends OAuth tokens to `daily-cloudcode-pa`, `openidconnect.googleapis.com/v1/userinfo`, or custom OAuth refresh endpoints. Antigravity authentication and quota requests use the official CLI or Desktop app. LimitArc separately reads public provider status feeds and can probe a configured API connection when enabled.
  2. **Zero environment or sandbox spoofing**: Never injects `SSH_CONNECTION`, `AGY_CLI_FORCE_FILE_TOKEN_STORAGE`, or `sandbox-exec` wrappers.
  3. **Active-only quota queries**: `agy usage --output-format json` (requiring `agy` ≥ 1.5.22; older versions show cached readings and an upgrade prompt) reads the current CLI session's quota. LimitArc uses Keychain metadata to establish the initial profile match. The private, per-request CLI log supplies the confirmed account email. LimitArc stores that email in its local quota cache for card tooltips and uses its digest to associate the reading after OAuth renewal. The temporary log is removed after the request. Keychain password data is accessed during explicit account enrollment or switching.
  4. **Never edits Desktop `state.vscdb`**: Switching never writes synthetic rows to `state.vscdb`; it only backs up and clears lightweight auth caches (`needs-auth-cache.json`, `credential-user-scope*`, and legacy `~/.gemini/jetski-standalone-oauth-token`) to `.local/backups/antigravity-switch-*`.
  5. **Zero auto-rotation & manual-only default**: No automatic low-quota switching or background multi-account wake. Quota polling defaults to **manual-only (`⌘R`)**, with an optional **Antigravity 后台轮询** switch for the active login in **设置 → 通用与外观**. Editing the interval also works while the switch is off.
- **Local identity checks and Keychain access**
  - Reads/writes the shared login Keychain item (`service = "gemini"`, `account = "antigravity"`) exclusively through `/usr/bin/security -i` over a private stdin pipe (credentials never appear in process arguments) and verifies byte-for-byte readback after writes.
  - A stable profile ID is derived from the credential’s subject, email or local fingerprint. The last Desktop login in `app_storage.json` cannot establish profile ownership. Profile metadata and optional display names are stored in `.local/antigravity-accounts/profiles.json` with private permissions.
- **Adaptive single vs. multi-account UI**:
  - LimitArc shows the plan name when the CLI identifies it. Each model pool lists its own quota windows and reset times. A weekly-only pool takes one row in account details.
  - With **1 enrolled account**, the `Antigravity` popover tab hides the top quick-switch pill and displays the account's real name/email (with inline rename) and dual pools cleanly; the Medium desktop card keeps the right column titled `Antigravity`.
  - With **2+ enrolled accounts**, the top quick-switch bar appears. Inactive profiles show their last measured quotas and refresh times. If a result's owner is unverified, it appears under **当前登录**. Use **收录当前登录** to check the local credential against saved profiles. A verified match reuses the profile and associates any reading with the same Keychain revision.
  - A historical Desktop email alone cannot merge two profiles. When another client has already signed in to the selected profile, LimitArc keeps the newer Keychain credential and updates the saved profile.
  - An explicit switch to a saved profile that lacks a verified CLI identity reads its quota before completing. If that first read renews the credential, LimitArc verifies the renewed login against the switch target and takes one fresh reading.
- **Cadence, caching & safeguards**:
  - After installation, the menu app uses macOS proxy settings. The installer drops terminal proxy environment variables when it starts the app.
  - Manual **⌘R** has a 30-second cooldown (subject only to that cooldown and active 403/429 provider guards). The active reading is cached under `current` in `.local/antigravity-quota/` (25s read deadline). The automatic interval accepts 1–1,440 whole minutes (default 15). Changing the interval does not enable background polling. A change recalculates the next poll from the most recent reading or polling attempt. Pending retry deadlines still apply. Background polling pauses during system sleep, display sleep, and screen lock (coalescing wake/unlock notifications into a single delayed check sharing the same auto-refresh due time), backs off on transient network/proxy failures (`15 → 30 → 60 → 120` minutes), pauses on explicit sign-out until the Keychain revision changes, and pauses on missing/outdated CLI until installation or upgrade is detected. Last successful readings for linked profiles are also saved under their own IDs and remain available after switching or restarting.
  - **Rate-limit & restriction safeguards** (isolated per profile ID): HTTP `429` or recognized CLI rate-limit errors trigger a persistent **30-minute cooldown**; HTTP `403` with `TOS_VIOLATION`, `PERMISSION_DENIED`, or disabled-account messages sets a persistent local restriction lock until resolved and cleared via **手动恢复检查** (Manual Recovery Check).

---

## 7. Desktop Orb, Cards & Code Signing

- **Controls**: Open via **设置 → 桌面卡片**, or right-click the orb/card. New installs default to click-to-expand (**点击展开**); hover mode (**悬停展开**) previews after 0.25s. Supports sizing, opacity, position lock, desktop-level (**贴合桌面**) vs always-on-top (**常驻置顶**).
- **Dual-lens orb & card**: Shows Codex on the left and Antigravity on the right when both services have active data; falls back to a round orb when only one service is active or locked. The Medium card shows the available Gemini and Claude / GPT pools. Each gauge uses the reported quota windows. A pool with only a weekly quota gets one ring labeled `每周`. Right-click → **Antigravity 显示池** chooses `Gemini`, `Claude`, or **自动取最低** (lower remaining quota; Gemini on ties) for the orb, Small card, and menu bar icon dot.

### Code signing across rebuilds

Default ad-hoc signing supports the menu app, orb and desktop cards. A consistent signing certificate can preserve the app identity across rebuilds. [Apple TN3127](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements/)

1. For the system WidgetKit extension, use an `Apple Development` or `Developer ID Application` certificate with a valid 10-character Team ID. A self-signed Code Signing certificate is an option for the menu app alone.
2. Run `security find-identity -v -p codesigning` and place the SHA-1 fingerprint on one line in the ignored `config/menu-signing.local` (or pass `LIMITARC_SIGNING_IDENTITY` for a single build).
3. Run `./src/menu.sh --install`. Inspect requirements with `codesign -d -r- "/Applications/LimitArc.app"`.

---

## 8. Execution, Concurrency & Sleep Protection

- A singleton file lock prevents concurrent wake runners.
- The runner holds `caffeinate -i -s -w <runner PID>` across the account loop (note: `-s` applies on AC power only; `caffeinate` cannot guarantee closed-lid battery wake or bypass FileVault pre-boot login).
- When `launchd` wakes within 90 seconds before an upcoming slot (e.g., 1-minute-early power wake), it acquires `caffeinate -i -s` immediately and bridges DarkWake until the target minute arrives.
- **Timing & retry budgets**:
  - Up to `90s` for HTTPS network readiness check (`network_wait_seconds`), `120s` per model request (`timeout_seconds`), `360s` total batch budget (`total_timeout_seconds`).
  - Scheduled Codex runs apply `5–30s` initial jitter and `4–15s` inter-account jitter (manual/retry runs execute immediately).
  - Only explicit structured transient errors receive one retry. Interrupted `running` entries are marked `unknown` on the next locked run; failed/unknown scheduled slots are never silently retried on subsequent minutes.

---

## 9. Storage, Retention & Test Suites

### Directory layout & retention

| Path | Tracked | Purpose & Retention |
| :--- | :--- | :--- |
| `src/` | Yes | SwiftUI/AppKit app (`MenuBar.swift`, `Popover/`, `Widget/`), Python backend (`menu_backend.py`, `wake.py`, `agy_wake.py`, `quota.py`, `usage_stats.py`, etc.), and install scripts. |
| `config/` | Partial | Tracked `defaults.json`, `identifiers.json`, `local.example.json`, `daily.plist.template`; ignored `local.json` and `menu-signing.local`. |
| `assets/` | Yes | `LimitArc.png` (packaged as `LimitArc.icns`), preview media, and third-party brand SVGs under `assets/brands/`. |
| `tests/` | Yes | Python unit tests and Swift module/UI verification scripts. |
| `.local/` | **Ignored** | Private credentials (`.local/accounts/`), API keys (`.local/state/api-keys/`), SQLite ledgers, quota snapshots, power evidence (`.local/power/`), and backups (`.local/backups/`, retains 50 most recent). |
| `work/` | **Ignored** | Intermediate build artifacts, `wake.log` / `launcher.log` (rotate at 5 MB `.1`), `work/runs/` & `work/agy-runs/` (retain 200 most recent), and `work/calendar-test-*/`. |
| `exports/` | **Ignored** | Built `exports/LimitArc.app` (installed copy lives at `/Applications/LimitArc.app`). |

> [!WARNING]
> `.local/` contains your private credentials, API keys, and run history. Back it up securely when migrating machines.

### Verification commands

```sh
# Full regression suite (Python unit tests + Swift checks + --build-only)
bash tests/run_all.sh

# Individual suites
python3 -B -m unittest discover -s tests -v
bash tests/check_modules.sh
bash tests/check_antigravity_quota.sh
bash tests/check_api_health.sh
bash tests/check_menu_ui.sh

# Manual & scheduler diagnostics
./src/wake.sh --manual
python3 src/menu_backend.py quota-refresh --force
python3 src/test_schedule.py           # Timing-only launchd interval test (no Codex request)
python3 src/test_schedule.py --request # Interval test that sends requests to enabled accounts
```

---

## 10. Compatibility Notes

- **App & agent identifiers**: App and `launchd` identifiers are configured via `config/identifiers.json` (`com.limitarc.app` / `com.limitarc`).
- **Legacy time-zone compatibility**: Older `schedule` settings without `target_time` / `target_times` are interpreted as legacy `UTC−06:00` times; matching `UTC−06:00` ledger entries are carried forward to avoid replay, and log timestamps retain their existing offset format for continuity.
- **Legacy API route auto-selection**: On upgrade when no monitor preference is saved, LimitArc auto-selects a single route named `Emerald` or `Emerald API` if present; choosing **不监控** persists across restarts.

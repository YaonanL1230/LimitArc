<div align="center">
  <img src="assets/LimitArc.png" width="84" height="84" alt="LimitArc icon">
  <h1>LimitArc</h1>
  <p><strong>Native macOS menu bar &amp; floating dual-lens quota monitor for Codex and Google Antigravity</strong></p>

  <p>
    <a href="https://github.com/YaonanL1230/LimitArc/releases/latest"><img src="https://img.shields.io/github/v/release/YaonanL1230/LimitArc?style=flat-square" alt="Latest Release"></a>
    <img src="https://img.shields.io/badge/macOS-14.0%2B-000000?style=flat-square&logo=apple" alt="macOS 14.0+">
    <img src="https://img.shields.io/badge/Swift-6-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6">
    <img src="https://img.shields.io/badge/Python-3.9%2B-3776AB?style=flat-square&logo=python&logoColor=white" alt="Python 3.9+">
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-green?style=flat-square" alt="License: MIT"></a>
  </p>

  <p><strong>English</strong> | <a href="README_ZH.md">简体中文</a></p>
</div>

---

LimitArc is a native SwiftUI/AppKit macOS utility for switching between **your own** personal and work ChatGPT/Codex accounts (up to 8 isolated profiles), routing custom OpenAI Responses-compatible APIs, and managing your personal/work Google Antigravity accounts (up to 8 profiles) with strictly active-only quota checks via the official `agy` CLI.

> [!NOTE]
> **Intended scope & UI language:** LimitArc is built strictly for single-user workflow visibility and convenience—not for multi-user credential sharing, account pooling, or automated bulk rotation to bypass provider rate limits. Scheduled wake and active API health probes are **opt-in (off by default)**. The app's UI labels are currently in **Simplified Chinese**.

<div align="center">
  <img src="assets/preview-hero.png" width="840" alt="LimitArc menu bar icon, dual-lens floating orb, 2+2 desktop card, and popover">
  <br>
  <details>
    <summary>Watch hover-expand &amp; one-click account switch demo (GIF)</summary>
    <br>
    <img src="assets/preview-demo.gif" width="560" alt="LimitArc hover-expand desktop card and account switching demo">
  </details>
</div>

## Table of Contents

- [Requirements](#requirements)
- [Quick Start](#quick-start)
- [Key Features](#key-features)
- [Privacy, Security & Local Data](#privacy-security--local-data)
- [Code Signing & Verification](#code-signing--verification)
- [FAQ](#faq)
- [Documentation](#documentation)
- [License & Trademarks](#license--trademarks)

---

## Requirements

- **macOS 14.0 (Sonoma)** or later
- **Xcode Command Line Tools** with **Swift 6** (`xcode-select --install`, Xcode 16+ CLT; no full Xcode IDE or paid developer account required for ad-hoc builds)
- **Python 3.9+**
- Official **Codex CLI** (supporting `exec --json`, `--ignore-user-config`, `--ephemeral`, and ChatGPT auth) and/or **Google Antigravity CLI** (`agy` ≥ 1.5.22)

---

## Quick Start

LimitArc releases provide source code. Build the app once on your Mac and keep its source folder in a permanent location. The installed app records that folder and the Python interpreter path and uses both at runtime.

### Get the source

- **Release ZIP.** Open the latest release, choose **Assets → Source code (zip)**, unzip it, and move the extracted folder to a permanent location such as `~/Developer/LimitArc`. In Terminal, run `cd "$HOME/Developer/LimitArc"` (adjust the path if necessary). [Latest release](https://github.com/YaonanL1230/LimitArc/releases/latest)
- **Git clone.** Run these commands to follow the current `main` branch.

  ```sh
  mkdir -p "$HOME/Developer"
  git clone https://github.com/YaonanL1230/LimitArc.git "$HOME/Developer/LimitArc"
  cd "$HOME/Developer/LimitArc"
  ```

### Build and connect an account

Run the installer in the source folder.

```sh
./src/menu.sh --install
```

This builds, signs and launches `/Applications/LimitArc.app`. Click its menu bar icon and open **设置** (`⌘,`). Set up the services you use there.

- **Codex subscription.** Install the official Codex CLI, choose **添加账号** in the ChatGPT account list, and complete browser sign-in.
- **Antigravity.** Install `agy` 1.5.22 or later, sign in with the official CLI or Antigravity Desktop, then click **收录当前登录** and press `⌘R` on the Antigravity tab.

You can also ask Codex or Antigravity to clone this repository into a permanent folder, check the requirements above and run `./src/menu.sh --install`.

### Update or uninstall

**Git clone.** From the same source folder, run `git pull --ff-only && ./src/menu.sh --install`.

**Release ZIP.** Quit LimitArc, download and unzip the new release, and open Terminal in the **newly extracted** folder. Set the destination below to the **existing installation’s source folder**. The command updates the released files in place and preserves your private accounts, settings and run history.

```sh
limitarc_dir="$HOME/Developer/LimitArc"
test -f ./src/menu.sh && test -f "$limitarc_dir/src/menu.sh" && \
  rsync -a --exclude='/.git/' --exclude='/.local/' --exclude='/work/' --exclude='/exports/' \
    --exclude='/config/local.json' --exclude='/config/menu-signing.local' ./ "$limitarc_dir/" && \
  (cd "$limitarc_dir" && ./src/menu.sh --install)
```

**Uninstall.** Quit LimitArc, run `./src/uninstall.sh` in its source folder to remove its login and scheduled wake agents and its power schedule, then remove `/Applications/LimitArc.app`. Deleting the source folder also deletes its saved credentials, settings and logs. To erase the app’s macOS preferences (including the last selected Codex email), run `defaults delete com.limitarc.app` if that domain exists. If you enabled WidgetKit, its shared quota snapshot is at `~/Library/Group Containers/<TeamID>.com.limitarc.shared/widget-snapshot.json`. Codex’s own login in `~/.codex/` and Antigravity’s shared Keychain login belong to those clients. Use their sign-out controls if you also want to end those sessions.

### Optional CLI Commands

| Command | Description |
| :--- | :--- |
| `./src/menu.sh --build-only` | Build and sign `exports/LimitArc.app` without installing to `/Applications`. |
| `./src/install.sh` | Install the optional daily `launchd` wake agent and synchronize `pmset` schedule. |
| `./src/uninstall.sh` | Remove the daily & login `launchd` agents and clear project-owned `pmset` wake (preserves data/logs). |
| `python3 src/wake.py power-install` | Authorize `pmset` wake schedule synchronization in Terminal when `sudo` requires a password. |

---

## Key Features

- **Seamless Codex & API Switching** — Switch cleanly between up to 8 isolated personal/work ChatGPT logins or custom OpenAI Responses-compatible APIs without re-authenticating, with automatic backup of `~/.codex/` state.
- **Unified Dual-Service Quota, Settings & Multi-Account Switching** — View Codex 5-hour and weekly quotas (plus reset card balances and 7-day local usage stats) alongside Google Antigravity **Gemini** and **Claude / GPT** dual-pool quotas with per-row 5-hour and weekly (`MM/dd` + `HH:mm`) reset times. Organize accounts with custom ordering in the unified 5-section Settings window (`⌘,`); Antigravity stays minimal with 1 account and expands to a multi-account view at 2+ accounts while checking only the active login via `agy`.
- **Menu Bar Popover & Floating Dual-Lens Orb** — Glance at real-time status from the menu bar icon, expand the 2+2 symmetric desktop card on hover or click, and get burn-rate tooltips, low-quota switch suggestions, and OpenAI/Google status badges.
- **API Connection Health & Outage Stats** — Track every saved API route passively from local Codex logs, or opt into periodic active health checks with an hourly, weekly, and heatmap disconnection dashboard.
- **Opt-In Scheduled Wake & Sleep Protection** — Configure up to two daily wake slots synchronized 1 minute early via `pmset`, protected against duplicates and premature sleep (see [docs/REFERENCE.md](docs/REFERENCE.md) for protocol and ledger details).

### Keyboard Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `⌘1` / `⌘2` / `⌘3` | Switch tab: **Overview (`概览`)** / **Codex** / **Antigravity** |
| `⌘R` | Force refresh active tab (**Overview** refreshes both services) |
| `⌘,` | Open **Settings & Account Manager (`设置`)** window |
| `⌘Q` | Quit LimitArc |
| `Esc` | Return from subview, or press again to dismiss popover |

### Quota Color Scale

- 🔵 / 🟢 **40–100%** — Blue (5-hour) / Teal (weekly)
- 🟡 **20–39%** — Amber
- 🟠 **6–19%** — Orange
- 🔴 **0–5%** — Red (empty track at `0%` or unavailable `–`)

---

## Privacy, Security & Local Data

- **Local storage.** LimitArc saves its enrolled logins, API keys, quota snapshots and backups in the ignored `.local/` folder, with private file permissions. It stores local settings under `config/`, run logs under `work/`, and the most recent Codex subscription email in macOS preferences. When enabled, WidgetKit stores account display names and quota values in the local App Group. Keep these runtime files private when sharing a copy of the project.
- **Antigravity login and quota.** LimitArc uses the system Keychain for the active login and the official `agy` CLI for provider requests. It reads quota only for the active Antigravity login. Enrollment and switching use `/usr/bin/security -i` via a private stdin pipe. Antigravity Desktop’s `state.vscdb` remains under the desktop client’s control. Card email tooltips use the confirmed account email from the official CLI or saved profile. The app also contacts the public OpenAI and Google Cloud status feeds. Optional active API health checks send a model request using your key to the endpoint you configure.

- **Built-in rate-limit & safety guards**:
  - **403 persistent restriction lock**: Halts automatic Antigravity polling and scheduled wake on restriction responses until resolved and explicitly cleared via **Manual Recovery Check (`手动恢复检查`)**.
  - **429 automatic 30-minute cooldown**: Shared across the menu app and wake helper to prevent repeated requests during rate limits.
  - **Bounded random jitter**: Applied automatically to opt-in scheduled wake runs.
- **Quota checks and scheduled requests**:
  - Antigravity quota refresh reads strictly via `agy usage --output-format json` (`agy ≥ 1.5.22`, never falling back to `-p /usage` or triggering interactive browser OAuth) and defaults to **manual-only (`⌘R`)**. When optional 15-minute background polling is enabled for the active account, it automatically suspends during system sleep, display sleep, and screen lock, backs off on transient network/proxy errors (`15 → 30 → 60 → 120` min), and pauses on sign-out or outdated/missing CLI until recovery. Codex polls `codex` app-server (`30s`) and public OpenAI/Google Cloud status feeds.
  - Scheduled wake and active API probes are **off by default**. When enabled, Codex wake sends a model request for each account enabled for that period. Antigravity wake uses the current login and its enabled target pools. These requests can consume quota.
  - `pmset` power-wake sync runs only on explicit user setup or when noninteractive `sudo -n` is already permitted; LimitArc installs **no root helper or passwordless sudo rule**.

| Directory | Git Status | Contents |
| :--- | :--- | :--- |
| `src/`, `config/`, `assets/`, `docs/`, `tests/` | Tracked | Source code, safe defaults (`config/defaults.json`), icons, docs, and tests. |
| `.local/` | Ignored | Private logins, API keys, SQLite history, quota caches, backups (`50` max), power evidence. |
| `work/`, `exports/` | Ignored | Build caches, rotating logs (`5 MB`), run logs (`200` max), built `LimitArc.app`. |
| `config/local.json`, `config/menu-signing.local` | Ignored | Machine-specific schedule/account flags and optional local signing SHA-1 fingerprint. |

---

## Code Signing & Verification

The menu bar app, floating orb and desktop cards work with the default ad-hoc signature. The optional **system WidgetKit extension** requires an **Apple Development** or **Developer ID Application** certificate with a Team ID. The installer detects eligible identities automatically. To select a specific identity, put its SHA-1 fingerprint from `security find-identity -v -p codesigning` in the ignored `config/menu-signing.local`. A self-signed Code Signing certificate can provide a stable identity for the main app.

Run the full local regression suite (Python unit tests, Swift checks, UI checks, and `--build-only`):

```sh
bash tests/run_all.sh
```

---

## FAQ

1. **Why does Antigravity only refresh the active account manually instead of polling all accounts or auto-rotating?**
   To match normal single-account CLI usage and avoid triggering provider abuse checks, LimitArc never calls Google OAuth/userinfo/cloudcode APIs directly, never writes to `state.vscdb`, and never polls or wakes inactive accounts in the background. Inactive rows show only the last cached snapshot captured before switching; press `⌘R` after switching to query the new active login via `agy`.
   If the current login appears separately from your saved accounts, choose **收录当前登录**. LimitArc verifies the login locally and reuses the matching profile.
2. **Why build from source instead of downloading a prebuilt `.dmg`?**
   The release contains source code for local builds. The installer builds for your Mac and records the paths to your Python interpreter and project folder.
3. **Will an English app UI be supported?**
   The in-app UI is currently Simplified Chinese while documentation is bilingual. Pull requests adding English UI localization (or a language toggle) are welcome and planned for future polish.

---

## Documentation

- [Contributing and releases](CONTRIBUTING.md)
- [Technical & Operational Reference](docs/REFERENCE.md) — detailed scheduling, Antigravity wake, API routing/monitoring, WidgetKit signing, sleep protection, and compatibility notes.
- [Brand Icon Sources & Attribution](assets/brands/README.md) — source list for bundled provider SVGs.

---

## License & Trademarks

- Software source code, documentation, and original LimitArc assets are licensed under the [MIT License](LICENSE).
- Third-party provider trademarks and brand SVGs are excluded from the MIT License; see [TRADEMARKS.md](TRADEMARKS.md) for details.

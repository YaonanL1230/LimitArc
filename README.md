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

See how much Codex and Google Antigravity quota you have left and when each limit resets. Check the menu bar or expand the desktop card, then switch between your own accounts or a saved API connection.

LimitArc supports up to **8 ChatGPT subscriptions** and **8 Antigravity profiles**. It checks Antigravity quota only for the current login. The app interface is in Simplified Chinese.

> [!NOTE]
> LimitArc is for one person's accounts. Account sharing and automatic rotation to bypass service limits are outside its scope. Scheduled wake and active API checks are off by default. Enabling them can consume quota or API credits.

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
- [Quota refresh](#quota-refresh)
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

The installer builds, signs and launches `/Applications/LimitArc.app`. Click the menu bar icon and open **设置 → 账号与连接** (Settings → Accounts & Connections) with `⌘,`.

| Service | First connection |
| --- | --- |
| Codex | Choose **添加账号 → ChatGPT 订阅账号…** and finish signing in through your browser. |
| Antigravity | Sign in with the official CLI or desktop app. Choose **收录当前登录** and press `⌘R` on the Antigravity tab. |
| Custom API | Choose **添加账号 → Codex 自定义 API…**. Enter an OpenAI Responses-compatible base URL and key. Check the address before confirming a key replacement. |

### Update or uninstall

**Git clone.** Quit LimitArc. From the same source folder, run `git pull --ff-only && ./src/menu.sh --install`.

**Release ZIP.** Quit LimitArc, download and unzip the new release, and open Terminal in the **newly extracted** folder. Set the destination below to the **existing installation’s source folder**. The command updates the released files in place and preserves your private accounts, settings and run history.

```sh
limitarc_dir="$HOME/Developer/LimitArc"
test -f ./src/menu.sh && test -f "$limitarc_dir/src/menu.sh" && \
  rsync -a --exclude='/.git/' --exclude='/.local/' --exclude='/work/' --exclude='/exports/' \
    --exclude='/config/local.json' --exclude='/config/menu-signing.local' ./ "$limitarc_dir/" && \
  (cd "$limitarc_dir" && ./src/menu.sh --install)
```

**Moving the source folder**

1. If Codex uses a saved API key from this folder, switch back to a ChatGPT subscription or another independent route first. Quit LimitArc and run `./src/uninstall.sh` from the old location to unload the agents.
2. Move the entire folder, including hidden files. Clear the old build caches in `work/swift-cache/` and `work/menu-build/`. Run `./src/menu.sh --install` from the new location.
3. Restore any login and wake settings you used. Run `./src/install.sh` if you previously installed the daily agent. Select the saved API connection again to refresh the key path. Verify the current account and schedule.

**Uninstalling**

Quit LimitArc and run `./src/uninstall.sh` to remove the login and wake agents and LimitArc's power schedule. Remove `/Applications/LimitArc.app`. Before deleting the source folder, switch Codex away from any API key stored there. Deleting the folder also erases saved credentials, settings and logs.

To erase macOS preferences, including the last selected Codex email, run `defaults delete com.limitarc.app` if that domain exists. If you enabled WidgetKit, remove its snapshot at `~/Library/Group Containers/<TeamID>.com.limitarc.shared/widget-snapshot.json`. Sign out in the official clients if you also want to end the Codex and Antigravity sessions.

### Optional CLI Commands

| Command | Description |
| :--- | :--- |
| `./src/menu.sh --build-only` | Build and sign `exports/LimitArc.app` without installing to `/Applications`. |
| `./src/install.sh` | Install the optional daily `launchd` wake agent and synchronize `pmset` schedule. |
| `./src/uninstall.sh` | Remove the daily & login `launchd` agents and clear project-owned `pmset` wake (preserves data/logs). |
| `python3 src/wake.py power-install` | Authorize `pmset` wake schedule synchronization in Terminal when `sudo` requires a password. |

---

## Quota refresh

Open **设置 → 通用与外观 → 启动与后台刷新**. Enter a whole number and press Return or leave the field to save.

| Service | Default | Interval | Background checks |
| --- | --- | --- | --- |
| Codex | Every 30 seconds | 30–86,400 seconds | Selected or visible accounts |
| Antigravity | Manual | 1–1,440 minutes, initially 15 | Current login only, with **Antigravity 后台轮询** enabled |

Changing the Antigravity interval leaves its switch unchanged. Press `⌘R` to refresh the open tab. Antigravity enforces a 30-second manual cooldown. Quota refreshes do not send a model prompt.

## Key Features

- **Read the limits your plan reports.** Codex cards show available 5-hour, weekly and 30-day windows. Antigravity lists the windows for each Gemini or Claude / GPT pool. A weekly-only pool shows one ring.
- **Check before switching.** Codex switch suggestions use fresh readings. LimitArc checks the running account and warns if it cannot save the new default. Some open clients need to reopen their session to pick up a different API route.
- **Track usage.** View reset credits, usage pace and seven days of local Codex activity. The desktop card follows your menu account order.
- **Monitor API connections.** Local Codex logs provide passive status. You can select a connection for active checks and review outage history.
- **Schedule wake requests.** Set up to two daily times and optionally wake your Mac one minute early. See the [operational reference](docs/REFERENCE.md) for eligibility and sleep protection.

### Keyboard Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `⌘1` / `⌘2` / `⌘3` | Switch between **Overview (`概览`)** / **Codex** / **Antigravity** |
| `⌘R` | Refresh the active tab (**Overview** refreshes both services) |
| `⌘,` | Open **Settings & Account Manager (`设置`)** window |
| `⌘Q` | Quit LimitArc |
| `Esc` | Return from subview, or press again to dismiss popover |

### Quota Color Scale

- 🔵 / 🟢 **40–100%** — Blue (5-hour) / Teal (weekly and 30-day)
- 🟡 **20–39%** — Amber
- 🟠 **6–19%** — Orange
- 🔴 **0–5%** — Red (empty track at `0%` or unavailable `–`)

---

## Privacy, Security & Local Data

- **Local storage.** LimitArc saves its enrolled logins, API keys, quota snapshots and backups in the ignored `.local/` folder, with private file permissions. It stores local settings under `config/`, run logs under `work/`, and the most recent Codex subscription email in macOS preferences. When enabled, WidgetKit stores account display names and quota values in the local App Group. Keep these runtime files private when sharing a copy of the project.
- **Antigravity login and quota.** LimitArc uses the system Keychain for the active login and the official `agy` CLI for provider requests. It reads quota only for the active Antigravity login. Enrollment and switching use `/usr/bin/security -i` via a private stdin pipe. Antigravity Desktop’s `state.vscdb` remains under the desktop client’s control. Card email tooltips use the confirmed account email from the official CLI or saved profile. The app also contacts the public OpenAI and Google Cloud status feeds. Optional active API health checks send a model request using your key to the endpoint you configure.

### Network and power settings

- Antigravity uses `agy usage --output-format json`. Background checks pause during sleep, display sleep or screen lock. Temporary network errors delay retries. Sign-out or an outdated CLI pauses automatic checks until recovery.
- A provider restriction can pause automatic checks and scheduled wake until you resolve it and run **手动恢复检查**. A rate limit triggers a shared 30-minute cooldown. The [reference](docs/REFERENCE.md) covers retry intervals and recovery.
- Codex reads quotas through its local app server. Scheduled wake can send a model request for each enabled Codex account and each enabled Antigravity pool on the current login. Public status feeds refresh separately.
- Power wake uses `pmset` with explicit authorization or an existing noninteractive `sudo` permission. LimitArc installs no privileged helper or passwordless sudo rule.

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

**Why does Codex show 100% with 已重置 · 估算?**

The reset time has passed and LimitArc is waiting for a new reading. The estimate does not qualify for switch suggestions. **套餐待确认** means the current plan needs confirmation. **需重新授权** means the service rejected the login.

**Why does Antigravity show 当前登录 separately?**

LimitArc could not link the active login to a saved profile. Choose **收录当前登录** to verify it locally. Inactive profiles keep their last reading. After switching, press `⌘R` to check the new account.

**Why did Codex switch while the default stayed unchanged?**

The running server accepted the account, but the default login changed elsewhere or could not be saved. Check which account is active before restarting Codex. After resolving the conflict, select the intended login again if necessary.

**Why build from source?**

Releases provide the source for a local build. The installer records the paths to your project and Python interpreter. The [update and move instructions](#update-or-uninstall) explain how to keep those paths valid.

---

## Documentation

- [Release notes](docs/RELEASE_NOTES.md) · [Published releases](https://github.com/YaonanL1230/LimitArc/releases)
- [Contributing and releases](CONTRIBUTING.md)
- [Technical & Operational Reference](docs/REFERENCE.md) — detailed scheduling, Antigravity wake, API routing/monitoring, WidgetKit signing, sleep protection, and compatibility notes.
- [Brand Icon Sources & Attribution](assets/brands/README.md) — source list for bundled provider SVGs.

---

## License & Trademarks

- Software source code, documentation, and original LimitArc assets are licensed under the [MIT License](LICENSE).
- Third-party provider trademarks and brand SVGs are excluded from the MIT License; see [TRADEMARKS.md](TRADEMARKS.md) for details.

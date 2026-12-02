<div align="center">
  <img src="assets/LimitArc.png" width="84" height="84" alt="LimitArc 图标">
  <h1>LimitArc</h1>
  <p><strong>原生 macOS 菜单栏与双镜悬浮球 AI 配额监控工具（支持 Codex 与 Google Antigravity）</strong></p>

  <p>
    <a href="https://github.com/YaonanL1230/LimitArc/releases/latest"><img src="https://img.shields.io/github/v/release/YaonanL1230/LimitArc?style=flat-square" alt="Latest Release"></a>
    <img src="https://img.shields.io/badge/macOS-14.0%2B-000000?style=flat-square&logo=apple" alt="macOS 14.0+">
    <img src="https://img.shields.io/badge/Swift-6-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6">
    <img src="https://img.shields.io/badge/Python-3.9%2B-3776AB?style=flat-square&logo=python&logoColor=white" alt="Python 3.9+">
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-green?style=flat-square" alt="License: MIT"></a>
  </p>

  <p><a href="README.md">English</a> | <strong>简体中文</strong></p>
</div>

---

LimitArc 是一款原生 SwiftUI / AppKit macOS 工具，用于管理**你自己的**个人与工作 ChatGPT / Codex 账号（最多 8 个隔离配置）、切换自定义 OpenAI Responses 兼容 API 路由，并管理个人/工作 Google Antigravity 账号（最多 8 个槽位），通过官方 `agy` CLI 仅查询当前已登录账号配额。

> [!NOTE]
> **适用范围说明：** LimitArc 面向单用户个人工作流的可视化与便捷切换，不用于多用户凭据共享、号池分发或自动批量轮换以绕过服务商速率限制。定时自动唤醒与 API 主动健康检测默认**关闭**，仅在用户显式开启后生效。

<div align="center">
  <img src="assets/preview-hero.png" width="840" alt="LimitArc 菜单栏图标、双镜悬浮球、2+2 对称桌面卡片与弹窗预览">
  <br>
  <details>
    <summary>查看悬停展开与一键切号交互演示（GIF）</summary>
    <br>
    <img src="assets/preview-demo.gif" width="560" alt="LimitArc 悬浮球悬停展开与切号演示动图">
  </details>
</div>

## 目录

- [环境要求](#环境要求)
- [快速开始](#快速开始)
- [核心特性](#核心特性)
- [隐私、安全与本地数据](#隐私安全与本地数据)
- [代码签名与测试验证](#代码签名与测试验证)
- [常见问题](#常见问题)
- [详细文档](#详细文档)
- [开源协议与商标声明](#开源协议与商标声明)

---

## 环境要求

- **macOS 14.0 (Sonoma)** 或更高版本
- **Xcode Command Line Tools**（需支持 **Swift 6**，即 Xcode 16+ CLT，可通过 `xcode-select --install` 安装；本地 ad-hoc 签名无需完整 Xcode 或付费开发者账号）
- **Python 3.9+**
- 官方 **Codex CLI**（支持 `exec --json`、`--ignore-user-config`、`--ephemeral` 与 ChatGPT 登录）和/或 **Google Antigravity CLI**（`agy` ≥ 1.5.18）

---

## 快速开始

### 让 Codex / Antigravity（`agy`）帮你装

直接把下面这句话发给 **Codex** 或 **Google Antigravity（`agy`）**：

```text
帮我把 https://github.com/YaonanL1230/LimitArc.git 克隆到一个固定目录（例如 ~/Developer/LimitArc），检查 macOS 14+、Swift 6 Command Line Tools 和 Python 3.9+ 环境后，执行 `./src/menu.sh --install` 编译并安装 /Applications/LimitArc.app。不要自动开启定时唤醒或执行 sudo pmset。
```

### 手动安装

1. 将仓库克隆到本机**固定目录**（安装后请勿随意移动）：

   ```sh
   git clone https://github.com/YaonanL1230/LimitArc.git
   cd LimitArc
   ```

2. 编译、签名并安装到 `/Applications/LimitArc.app`：

   ```sh
   ./src/menu.sh --install
   ```

3. 点击菜单栏 LimitArc 图标，通过空面板提示或 **账号管理（`⌘,`）** 添加账号或 API 路由。

> [!IMPORTANT]
> 应用包在构建时会记录当前仓库路径与 Python 解释器路径。安装后请保持仓库目录位置不变；若移动了目录，请重新执行 `./src/menu.sh --install`。

### 更新与彻底卸载

- **升级到最新版本：**

  ```sh
  git pull && ./src/menu.sh --install
  ```

- **彻底卸载并清理全部本地数据：**

  1. 卸载后台代理及本项目的 `pmset` 定时计划（此步保留 `.local/` 与 `work/` 数据）：

     ```sh
     ./src/uninstall.sh
     ```

  2. 删除 `/Applications/LimitArc.app` 与克隆下来的 `LimitArc` 仓库目录，即可完全清除程序、私有凭据与日志。

### 常用命令

| 命令 | 说明 |
| :--- | :--- |
| `./src/menu.sh --build-only` | 仅编译签名 `exports/LimitArc.app`，不覆盖 `/Applications`。 |
| `./src/install.sh` | 安装每日 `launchd` 定时唤醒代理并同步 `pmset` 唤醒计划。 |
| `./src/uninstall.sh` | 卸载每日与登录启动代理并清理本项目的 `pmset` 计划（保留本地数据与日志）。 |
| `python3 src/wake.py power-install` | 当 `sudo` 需要密码时，在终端手动授权 `pmset` 系统唤醒计划同步。 |

---

## 核心特性

- **Codex 多账号与 API 路由无感切换** — 在最多 8 个隔离个人/工作 ChatGPT 订阅及自定义 OpenAI Responses 兼容 API 间无缝切换，自动备份 `~/.codex/` 配置与登录态。
- **双服务配额与多号自适应视图** — 同屏展示 Codex 5 小时 / 周配额、额度重置卡与本地 7 天统计，以及 Antigravity **Gemini + Claude / GPT** 双池配额；单号保持极简，2 个以上账号自动展开多号视图，且始终只查当前登录账号。
- **菜单栏弹窗与双镜桌面悬浮球** — 菜单栏彩点即时反馈，支持悬停或点击展开 2+2 对称桌面卡片，提供消耗速率预测、低配额切换建议与官方状态页异常徽标。
- **API 连通监测与断连统计仪表盘** — 默认基于本地 Codex 日志被动追踪所有 API 路由，也可按需开启定时主动探活与小时/星期/热力图统计。
- **按需定时唤醒与防休眠保护** — 支持每日最多两个唤醒时段并自动提前 1 分钟同步系统唤醒，内置防重放账本与防休眠保护（完整协议与机制细节见 [docs/REFERENCE.md](docs/REFERENCE.md)）。

### 快捷键

| 快捷键 | 功能 |
| :--- | :--- |
| `⌘1` / `⌘2` / `⌘3` | 切换 **概览 / Codex / Antigravity** 标签 |
| `⌘R` | 立即刷新当前视图（**概览**同时刷新双服务） |
| `⌘,` | 打开 **账号管理** 窗口 |
| `⌘Q` | 退出 LimitArc |
| `Esc` | 返回上级页面，再按一次收起弹窗 |

### 配额颜色阈值

- 🔵 / 🟢 **40–100%** — 蓝色（5 小时）/ 青绿色（周）
- 🟡 **20–39%** — 琥珀黄
- 🟠 **6–19%** — 橙色
- 🔴 **0–5%** — 红色（`0%` 或 `–` 时轨道为空）

---

## 隐私、安全与本地数据

- **敏感数据全部留在本地**：Codex 账号（`.local/accounts/`）、Antigravity 账号槽位（`.local/antigravity-accounts/`）、API 密钥（`.local/state/api-keys/`）、SQLite 历史、配额缓存与备份均存放在 `.gitignore` 忽略的 `.local/` 中，并以 `0700` 目录 / `0600` 文件权限原子写入。
- **合规 Antigravity 边界（五条红线）**：**绝不**拿 OAuth Token 请求 `userinfo` / `daily-cloudcode-pa` 等接口，**绝不**伪造环境变量或沙盒拦截，**绝不**读写桌面端 `state.vscdb`，也**绝不**对未登录账号发请求或自动轮换。收录与切号仅通过系统 `/usr/bin/security -i` 私有 stdin 管道读写官方 `gemini:antigravity` 凭据并清理轻量认证缓存，网络流量 100% 来自原版 `agy` CLI 或桌面端自身。
- **内置风控与熔断保护**：
  - **403 持久化熔断锁**：遇到服务商限制响应时立即停止自动轮询与定时唤醒，直到问题解除并由用户手动触发 **手动恢复检查**；
  - **429 自动 30 分钟冷却**：菜单栏应用与唤醒助手共享冷却期，避免在限流期间重复请求；
  - **定时唤醒随机抖动**：开启定时唤醒后自动施加有界随机延迟。
- **联网与系统权限边界**：
  - Antigravity 配额默认**仅手动刷新（`⌘R`）**，可在菜单按需开启仅对当前登录账号生效的 15 分钟低频轮询；Codex 通过 `codex` app-server（30 秒）与公开状态页获取摘要。
  - 定时模型唤醒（仅作用于当前已登录账号）与 API 主动健康探测默认**关闭**，不会在未授权时消耗额度。
  - `pmset` 唤醒同步仅在显式授权或已允许免密 `sudo -n` 时执行；本项目**不会安装 root 守护进程或免密 sudo 规则**。

| 目录 / 文件 | Git 状态 | 用途 |
| :--- | :--- | :--- |
| `src/`、`config/`、`assets/`、`docs/`、`tests/` | 已追踪 | 源码、默认配置样例（`config/defaults.json`）、图标、文档与测试。 |
| `.local/` | 已忽略 | 隔离凭据、API 密钥、SQLite 记录、配额快照、配置备份（保留最近 50 份）、电源证据。 |
| `work/`、`exports/` | 已忽略 | 构建缓存、轮转日志（5 MB）、运行记录（保留最近 200 次）及生成的 `LimitArc.app`。 |
| `config/local.json`、`config/menu-signing.local` | 已忽略 | 本机时段/账号开关配置，以及可选的本地代码签名 SHA-1 指纹。 |

---

## 代码签名与测试验证

日常本地使用可直接使用默认的 ad-hoc 签名。若需在更新重编后保持系统权限识别，或启用可选的 WidgetKit 桌面小组件（`LimitArcWidget.appex`），可通过 `security find-identity -v -p codesigning` 获取 `Apple Development`（或自签名代码签名证书）的 SHA-1 指纹，写入被忽略的 `config/menu-signing.local` 后再运行 `./src/menu.sh --install`。

运行完整回归测试（包含 Python 单元测试、Swift 模块检查、UI 检查及 `--build-only` 构建验证）：

```sh
bash tests/run_all.sh
```

---

## 常见问题

1. **为什么 Antigravity 默认仅手动刷新且只查当前登录账号，不做低额度自动切号？**
   为了确保服务端行为与正常官方单号用户一致、避免触发风控，LimitArc 绝不直接拿 Token 请求 Google 接口、不修改 `state.vscdb`，也不在后台探测未登录账号或自动轮换。未登录账号卡片仅展示切走前最后一次缓存的额度；手动切号后按 `⌘R` 即可通过官方 `agy` 刷新新账号额度。
2. **为什么推荐源码编译而不是直接下载 `.dmg`？**
   在没有付费 Apple 开发者公证的情况下，本地通过 Command Line Tools 编译可避免 Gatekeeper 拦截，同时直接将应用绑定到你本机的 Python 解释器与仓库路径。
3. **后续会支持英文界面吗？**
   当前应用内文案为简体中文，文档提供双语版本；后续规划完善英文界面本地化，也欢迎提交 PR 贡献。

---

## 详细文档

- [贡献与发版指南（英文）](CONTRIBUTING.md)
- [技术与运维详细参考（英文）](docs/REFERENCE.md) — 包含唤醒调度、`agy` 试点与校验语义、API 路由与主动/被动监测、WidgetKit 签名、防休眠与旧版本迁移说明。
- [图标来源与归属说明](assets/brands/README.md) — 内置品牌 SVG 的来源列表。

---

## 开源协议与商标声明

- 本项目源代码、文档及 LimitArc 原创资产采用 [MIT License](LICENSE) 开源。
- 仓库中包含的第三方服务商商标与品牌图标不在 MIT 授权范围内，详见 [TRADEMARKS.md](TRADEMARKS.md)。

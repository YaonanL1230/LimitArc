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
- 官方 **Codex CLI**（支持 `exec --json`、`--ignore-user-config`、`--ephemeral` 与 ChatGPT 登录）和/或 **Google Antigravity CLI**（`agy` ≥ 1.5.22）

---

## 快速开始

LimitArc 发布的是源码。首次使用需要在 Mac 上编译一次，并把源码放在固定目录。安装后的应用会记录源码目录和 Python 解释器的路径，运行时仍需访问两者。

### 获取源码

- **下载发布版 ZIP**。在最新发布页的 **Assets** 中选择 **Source code (zip)**，解压后把源码文件夹移到固定位置，例如 `~/Developer/LimitArc`。在终端执行 `cd "$HOME/Developer/LimitArc"` 进入该目录，路径按实际情况调整。[最新发布版](https://github.com/YaonanL1230/LimitArc/releases/latest)
- **使用 Git 克隆**。若希望跟随 `main` 分支更新，在终端执行以下命令。

  ```sh
  mkdir -p "$HOME/Developer"
  git clone https://github.com/YaonanL1230/LimitArc.git "$HOME/Developer/LimitArc"
  cd "$HOME/Developer/LimitArc"
  ```

### 编译和首次登录

在源码目录中运行以下命令。

```sh
./src/menu.sh --install
```

脚本会编译、签名并启动 `/Applications/LimitArc.app`。点击菜单栏图标，打开 **设置（`⌘,`）**，配置你要使用的服务。

- **Codex 订阅**。安装官方 Codex CLI，在 ChatGPT 订阅账号列表中点击 **添加账号**，完成浏览器登录。
- **Antigravity**。安装 `agy` 1.5.22 或以上版本，先通过官方 CLI 或 Antigravity 桌面端登录，再点击 **收录当前登录**，到 Antigravity 标签页按 `⌘R` 查看额度。

也可以让 Codex 或 Antigravity 将本仓库克隆到固定目录，检查上述环境要求后执行 `./src/menu.sh --install`。

### 更新或卸载

**Git 克隆安装**。在原源码目录执行 `git pull --ff-only && ./src/menu.sh --install`。

**ZIP 安装**。退出 LimitArc，下载并解压新版本，在**新解压的目录**中打开终端。将下方目标路径设为**原来安装时的源码目录**。命令会就地更新发布文件，并保留私有账号、设置和运行记录。

```sh
limitarc_dir="$HOME/Developer/LimitArc"
test -f ./src/menu.sh && test -f "$limitarc_dir/src/menu.sh" && \
  rsync -a --exclude='/.git/' --exclude='/.local/' --exclude='/work/' --exclude='/exports/' \
    --exclude='/config/local.json' --exclude='/config/menu-signing.local' ./ "$limitarc_dir/" && \
  (cd "$limitarc_dir" && ./src/menu.sh --install)
```

**卸载**。退出 LimitArc，在源码目录执行 `./src/uninstall.sh`，移除它的登录启动项、定时唤醒任务和电源计划，再删除 `/Applications/LimitArc.app`。删除源码目录也会删除其中保存的凭据、设置和日志。若还要清除 macOS 偏好设置（含上次选中的 Codex 邮箱），可在存在该偏好设置时执行 `defaults delete com.limitarc.app`。若启用过 WidgetKit，小组件共享的额度快照位于 `~/Library/Group Containers/<TeamID>.com.limitarc.shared/widget-snapshot.json`。Codex 在 `~/.codex/` 中的登录和 Antigravity 的共享钥匙串登录归各自客户端管理，如需结束会话，可在对应客户端退出登录。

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
- **双服务配额、统一设置与多号自适应视图** — 同屏展示 Codex 5 小时 / 周配额、额度重置卡与本地 7 天统计，以及 Antigravity **Gemini + Claude / GPT** 双池配额与逐行重置时间（5h 倒计时及周 `MM/dd` + `HH:mm`）；支持在统一 5 分区设置窗口（`⌘,`）中自定义账号顺序，Antigravity 单号保持极简，2 个以上账号自动展开多号视图，且始终只查当前登录账号。
- **菜单栏弹窗与双镜桌面悬浮球** — 菜单栏彩点即时反馈，支持悬停或点击展开 2+2 对称桌面卡片，提供消耗速率预测、低配额切换建议与官方状态页异常徽标。
- **API 连通监测与断连统计仪表盘** — 默认基于本地 Codex 日志被动追踪所有 API 路由，也可按需开启定时主动探活与小时/星期/热力图统计。
- **按需定时唤醒与防休眠保护** — 支持每日最多两个唤醒时段并自动提前 1 分钟同步系统唤醒，内置防重放账本与防休眠保护（完整协议与机制细节见 [docs/REFERENCE.md](docs/REFERENCE.md)）。

### 快捷键

| 快捷键 | 功能 |
| :--- | :--- |
| `⌘1` / `⌘2` / `⌘3` | 切换 **概览 / Codex / Antigravity** 标签 |
| `⌘R` | 立即刷新当前视图（**概览**同时刷新双服务） |
| `⌘,` | 打开 **设置与账号管理** 窗口 |
| `⌘Q` | 退出 LimitArc |
| `Esc` | 返回上级页面，再按一次收起弹窗 |

### 配额颜色阈值

- 🔵 / 🟢 **40–100%** — 蓝色（5 小时）/ 青绿色（周）
- 🟡 **20–39%** — 琥珀黄
- 🟠 **6–19%** — 橙色
- 🔴 **0–5%** — 红色（`0%` 或 `–` 时轨道为空）

---

## 隐私、安全与本地数据

- **本地数据**。LimitArc 把已收录的登录凭据、API 密钥、额度快照和备份保存在 Git 忽略的 `.local/` 中，并设置私有文件权限。本机配置保存在 `config/`，运行日志保存在 `work/`，上次选中的 Codex 订阅邮箱保存在 macOS 偏好设置中。启用 WidgetKit 后，账号显示名和额度会写入本机 App Group。对外分享项目副本时，请保管好这些运行数据。
- **Antigravity 登录与额度**。LimitArc 通过系统钥匙串访问当前登录，使用官方 `agy` CLI 向服务商请求额度，只读取当前登录的 Antigravity 账号。收录和切号时，应用通过私有标准输入管道调用 `/usr/bin/security -i`。桌面端的 `state.vscdb` 由 Antigravity 自己管理。卡面悬停提示使用官方 CLI 或已收录账号中确认的邮箱。应用还会访问 OpenAI 和 Google Cloud 的公开状态页。用户启用 API 主动健康检测后，会使用配置的密钥向指定端点发送模型请求。

- **内置风控与熔断保护**：
  - **403 持久化熔断锁**：遇到服务商限制响应时立即停止自动轮询与定时唤醒，直到问题解除并由用户手动触发 **手动恢复检查**；
  - **429 自动 30 分钟冷却**：菜单栏应用与唤醒助手共享冷却期，避免在限流期间重复请求；
  - **定时唤醒随机抖动**：开启定时唤醒后自动施加有界随机延迟。
- **联网与系统权限边界**：
  - Antigravity 配额统一通过 `agy usage --output-format json` 静默读取（要求 `agy ≥ 1.5.22`，不再回退 `-p /usage` 或触发浏览器 OAuth 弹窗），且默认**仅手动刷新（`⌘R`）**；按需开启 15 分钟后台轮询后，会在系统休眠、息屏与锁屏期间自动暂停，遇到网络/代理瞬态故障按 `15 → 30 → 60 → 120` 分钟指数退避，明确未登录或 CLI 缺失/过旧时暂停并保留缓存直至自动恢复。Codex 通过 `codex` app-server（30 秒）与公开状态页获取摘要。
  - 定时唤醒与 API 主动健康检测默认**关闭**。开启后，Codex 会为该时段每个已启用的账号发送模型请求。Antigravity 使用当前登录和已启用的目标额度池。这些请求可能消耗额度。
  - `pmset` 唤醒同步仅在显式授权或已允许免密 `sudo -n` 时执行；本项目**不会安装 root 守护进程或免密 sudo 规则**。

| 目录 / 文件 | Git 状态 | 用途 |
| :--- | :--- | :--- |
| `src/`、`config/`、`assets/`、`docs/`、`tests/` | 已追踪 | 源码、默认配置样例（`config/defaults.json`）、图标、文档与测试。 |
| `.local/` | 已忽略 | 隔离凭据、API 密钥、SQLite 记录、配额快照、配置备份（保留最近 50 份）、电源证据。 |
| `work/`、`exports/` | 已忽略 | 构建缓存、轮转日志（5 MB）、运行记录（保留最近 200 次）及生成的 `LimitArc.app`。 |
| `config/local.json`、`config/menu-signing.local` | 已忽略 | 本机时段/账号开关配置，以及可选的本地代码签名 SHA-1 指纹。 |

---

## 代码签名与测试验证

菜单栏、悬浮球和桌面卡片使用默认的 ad-hoc 签名即可运行。可选的 **WidgetKit 系统小组件**需要带 Team ID 的 **Apple Development** 或 **Developer ID Application** 证书。安装脚本会自动识别可用证书。如需指定证书，可将 `security find-identity -v -p codesigning` 显示的 SHA-1 指纹写入 Git 忽略的 `config/menu-signing.local`。自签名代码签名证书可用于固定主应用的签名身份。

运行完整回归测试（包含 Python 单元测试、Swift 模块检查、UI 检查及 `--build-only` 构建验证）：

```sh
bash tests/run_all.sh
```

---

## 常见问题

1. **为什么 Antigravity 默认仅手动刷新且只查当前登录账号，不做低额度自动切号？**
   为了确保服务端行为与正常官方单号用户一致、避免触发风控，LimitArc 绝不直接拿 Token 请求 Google 接口、不修改 `state.vscdb`，也不在后台探测未登录账号或自动轮换。未登录账号卡片仅展示切走前最后一次缓存的额度；手动切号后按 `⌘R` 即可通过官方 `agy` 刷新新账号额度。
   如果当前登录单独显示，点 **收录当前登录**。LimitArc 会在本机核实登录身份，并复用匹配的已收录账号。
2. **为什么推荐源码编译而不是直接下载 `.dmg`？**
   发布包提供源码供本地编译。安装脚本会为这台 Mac 构建应用，并记录本机 Python 解释器与源码目录的路径。
3. **后续会支持英文界面吗？**
   当前应用内文案为简体中文，文档提供双语版本；后续规划完善英文界面本地化，也欢迎提交 PR 贡献。

---

## 详细文档

- [贡献与发版指南（英文）](CONTRIBUTING.md)
- [技术与运维详细参考（英文）](docs/REFERENCE.md) — 包含唤醒调度、`agy` 试点与校验语义、API 路由与主动/被动监测、WidgetKit 签名、防休眠与兼容性说明。
- [图标来源与归属说明](assets/brands/README.md) — 内置品牌 SVG 的来源列表。

---

## 开源协议与商标声明

- 本项目源代码、文档及 LimitArc 原创资产采用 [MIT License](LICENSE) 开源。
- 仓库中包含的第三方服务商商标与品牌图标不在 MIT 授权范围内，详见 [TRADEMARKS.md](TRADEMARKS.md)。

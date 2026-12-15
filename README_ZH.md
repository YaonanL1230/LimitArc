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

在 Mac 菜单栏查看 Codex 和 Google Antigravity 还剩多少额度、何时重置。展开桌面卡片，就能对比各账号的读数，手动切换账号或使用已保存的 API 连接。

LimitArc 最多可保存 **8 个 ChatGPT 订阅账号**和 **8 个 Antigravity 账号**。Antigravity 只查询当前登录账号的额度。应用界面为简体中文。

> [!NOTE]
> LimitArc 仅供管理本人的个人与工作账号，不支持多人共享凭据或自动轮换账号以绕过服务限制。定时唤醒和 API 主动检测默认关闭，开启后可能消耗额度或产生 API 费用。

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
- [额度刷新](#额度刷新)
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

脚本会编译、签名并启动 `/Applications/LimitArc.app`。点击菜单栏图标，按 `⌘,` 打开**设置**，进入**账号与连接**。

| 服务 | 首次连接 |
| --- | --- |
| Codex | 选择**添加账号 → ChatGPT 订阅账号…**，在浏览器中完成登录。 |
| Antigravity | 先用官方 CLI 或桌面端登录，再点**收录当前登录**。切到 Antigravity 标签页，按 `⌘R` 查看额度。 |
| 自定义 API | 选择**添加账号 → Codex 自定义 API…**，输入兼容 OpenAI Responses API 的基础地址和密钥。如果提示替换密钥，请先核对地址。 |

### 更新或卸载

**通过 Git 更新**。退出 LimitArc，在原源码目录执行 `git pull --ff-only && ./src/menu.sh --install`。

**通过 ZIP 更新**。退出 LimitArc，下载并解压新版本，在**新解压的目录**中打开终端。将下方目标路径设为**原来安装时的源码目录**。命令会就地更新发布文件，并保留私有账号、设置和运行记录。

```sh
limitarc_dir="$HOME/Developer/LimitArc"
test -f ./src/menu.sh && test -f "$limitarc_dir/src/menu.sh" && \
  rsync -a --exclude='/.git/' --exclude='/.local/' --exclude='/work/' --exclude='/exports/' \
    --exclude='/config/local.json' --exclude='/config/menu-signing.local' ./ "$limitarc_dir/" && \
  (cd "$limitarc_dir" && ./src/menu.sh --install)
```

**迁移源码目录**

1. 若 Codex 当前使用目录中保存的 API 密钥，先切到 ChatGPT 订阅或与该目录无关的连接。退出 LimitArc，在原目录运行 `./src/uninstall.sh` 卸载后台任务。
2. 连同隐藏文件一起移动整个目录。清理旧的 `work/swift-cache/` 和 `work/menu-build/` 构建缓存，在新目录运行 `./src/menu.sh --install`。
3. 恢复原先启用的登录启动和唤醒设置。如果之前安装过每日唤醒任务，在新目录运行 `./src/install.sh`。重新选择原 API 连接以更新密钥路径，核对当前账号和唤醒计划。

**卸载应用**

退出 LimitArc，在源码目录运行 `./src/uninstall.sh`，移除登录启动项、定时唤醒任务和本应用的电源计划，再删除 `/Applications/LimitArc.app`。如果还要删除源码目录，请先让 Codex 切换到其他连接，避免删掉仍在使用的 API 密钥。删除目录也会清除其中的凭据、设置和日志。

如需清除 macOS 偏好设置（含上次选中的 Codex 邮箱），可在该设置存在时运行 `defaults delete com.limitarc.app`。若启用过 WidgetKit，可删除快照 `~/Library/Group Containers/<TeamID>.com.limitarc.shared/widget-snapshot.json`。如需结束 Codex 和 Antigravity 会话，请在对应的官方客户端退出登录。

### 常用命令

| 命令 | 说明 |
| :--- | :--- |
| `./src/menu.sh --build-only` | 仅编译签名 `exports/LimitArc.app`，不覆盖 `/Applications`。 |
| `./src/install.sh` | 安装每日 `launchd` 定时唤醒代理并同步 `pmset` 唤醒计划。 |
| `./src/uninstall.sh` | 卸载每日与登录启动代理并清理本项目的 `pmset` 计划（保留本地数据与日志）。 |
| `python3 src/wake.py power-install` | 当 `sudo` 需要密码时，在终端手动授权 `pmset` 系统唤醒计划同步。 |

---

## 额度刷新

在**设置 → 通用与外观 → 启动与后台刷新**中输入整数，按回车或移开焦点即可保存。

| 服务 | 默认方式 | 可设间隔 | 后台查询范围 |
| --- | --- | --- | --- |
| Codex | 每 30 秒 | 30–86,400 秒 | 当前选中或界面可见的账号 |
| Antigravity | 手动刷新 | 1–1,440 分钟，初始值为 15 分钟 | 开启 **Antigravity 后台轮询**后仅查询当前登录账号 |

修改 Antigravity 间隔不会自动开启轮询。按 `⌘R` 可刷新当前标签页，Antigravity 两次手动刷新至少间隔 30 秒。单纯刷新额度不会发送模型请求。

## 核心特性

- **按套餐查看额度**。Codex 按实际返回的周期展示 5 小时、每周或 30 天额度。Antigravity 分别显示 Gemini 和 Claude / GPT 模型池的额度。只有周额度时，卡片只画一圈。
- **切换账号和连接**。Codex 仅根据近期实测额度建议切换。切换时会核对运行中的账号，若默认登录无法保存会单独提示。部分已打开的客户端需要重开会话才能使用新 API 地址。
- **查看用量**。查看重置卡余额、消耗速度和本地 7 天用量。桌面卡片与菜单采用相同的账号顺序。
- **检查 API 连接**。通过本地 Codex 日志查看连接状态，也可以指定一个连接进行主动检测并查看断连记录。
- **定时唤醒**。每天最多设置两个时段，可选让 Mac 提前 1 分钟唤醒。触发条件和防休眠机制见[技术参考](docs/REFERENCE.md)。

### 快捷键

| 快捷键 | 功能 |
| :--- | :--- |
| `⌘1` / `⌘2` / `⌘3` | 切换 **概览 / Codex / Antigravity** 标签 |
| `⌘R` | 立即刷新当前视图（**概览**同时刷新双服务） |
| `⌘,` | 打开 **设置** 窗口 |
| `⌘Q` | 退出 LimitArc |
| `Esc` | 返回上级页面，再按一次收起弹窗 |

### 配额颜色阈值

- 🔵 / 🟢 **40–100%** — 蓝色（5 小时）/ 青绿色（每周和 30 天）
- 🟡 **20–39%** — 琥珀黄
- 🟠 **6–19%** — 橙色
- 🔴 **0–5%** — 红色（`0%` 或 `–` 时轨道为空）

---

## 隐私、安全与本地数据

- **本地数据**。LimitArc 把已收录的登录凭据、API 密钥、额度快照和备份保存在 Git 忽略的 `.local/` 中，并设置私有文件权限。本机配置保存在 `config/`，运行日志保存在 `work/`，上次选中的 Codex 订阅邮箱保存在 macOS 偏好设置中。启用 WidgetKit 后，账号显示名和额度会写入本机 App Group。对外分享项目副本时，请保管好这些运行数据。
- **Antigravity 登录与额度**。LimitArc 通过系统钥匙串访问当前登录，使用官方 `agy` CLI 向服务商请求额度，只读取当前登录的 Antigravity 账号。收录和切号时，应用通过私有标准输入管道调用 `/usr/bin/security -i`。桌面端的 `state.vscdb` 由 Antigravity 自己管理。卡面悬停提示使用官方 CLI 或已收录账号中确认的邮箱。应用还会访问 OpenAI 和 Google Cloud 的公开状态页。用户启用 API 主动健康检测后，会使用配置的密钥向指定端点发送模型请求。

### 联网与电源设置

- Antigravity 通过 `agy usage --output-format json` 读取额度。休眠、息屏或锁屏时暂停后台轮询。网络异常时延后重试，退出登录或 CLI 版本过旧时暂停自动查询，直到恢复。
- 遇到服务商账号限制时，自动轮询和定时唤醒会暂停。解除限制后请执行**手动恢复检查**。限流时，菜单和唤醒助手共享 30 分钟冷却期。重试间隔和恢复条件见[技术参考](docs/REFERENCE.md)。
- Codex 通过本地应用服务读取额度。开启定时唤醒后，Codex 会向该时段启用的账号发送模型请求，Antigravity 使用当前登录账号及其启用的模型池。公开状态页按独立周期刷新。
- 系统唤醒使用 `pmset`，需要显式授权或已有的非交互式 `sudo` 权限。LimitArc 不会安装 root 守护进程或免密 sudo 规则。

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

**为什么 Codex 显示 100%，旁边却写着「已重置 · 估算」？**

重置时间已过，新读数还没返回。这个估算值不会用于切换建议。「套餐待确认」表示仍需确认当前套餐，「需重新授权」表示服务拒绝了现有登录。

**为什么 Antigravity 单独显示「当前登录」？**

应用还无法确认当前登录对应哪个已保存账号。点**收录当前登录**可在本机核实。其他账号显示上次实测结果，切换后可按 `⌘R` 查看新账号的额度。

**为什么 Codex 已经切换，默认登录却没有更新？**

运行中的服务已接受新账号，但默认登录可能被其他客户端改动，或写入失败。重启 Codex 前先核对当前账号。解决冲突后，如有需要，再选择目标账号。

**为什么需要在本机编译？**

发布包提供源码。安装脚本会记录项目目录和 Python 解释器的路径。迁移时请按[更新或卸载](#更新或卸载)中的步骤重新安装。

---

## 详细文档

- [版本说明](docs/RELEASE_NOTES.md) · [已发布版本](https://github.com/YaonanL1230/LimitArc/releases)
- [贡献与发版指南（英文）](CONTRIBUTING.md)
- [技术与运维详细参考（英文）](docs/REFERENCE.md) — 包含唤醒调度、Antigravity 唤醒与结果核对、API 路由与主动/被动监测、WidgetKit 签名、防休眠与兼容性说明。
- [图标来源与归属说明](assets/brands/README.md) — 内置品牌 SVG 的来源列表。

---

## 开源协议与商标声明

- 本项目源代码、文档及 LimitArc 原创资产采用 [MIT License](LICENSE) 开源。
- 仓库中包含的第三方服务商商标与品牌图标不在 MIT 授权范围内，详见 [TRADEMARKS.md](TRADEMARKS.md)。

# LimitArc v1.3.0

**Independent quota refresh intervals and safer account switching**

**独立设置额度刷新间隔，切换时核对登录身份**

## 简体中文

现在可以分别设置 Codex 和 Antigravity 的刷新频率。切换账号时，LimitArc 会核对运行中的登录，避免把旧账号的额度显示在新账号上。

**首次安装**　从下方 **Assets** 下载 **Source code (zip)**，解压到固定目录并在该目录运行 `./src/menu.sh --install`。安装后请保留源码目录。详见[环境要求与安装步骤](https://github.com/YaonanL1230/LimitArc/blob/v1.3.0/README_ZH.md#快速开始)。

### 额度与显示

- 打开 **设置 → 通用与外观 → 启动与后台刷新**。Codex 可设为 30–86,400 秒，默认 30 秒。Antigravity 可设为 1–1,440 分钟，初始值为 15 分钟。修改间隔不会自动开启后台轮询。
- Codex 按套餐实际返回的周期显示 5 小时、每周或 30 天额度。只有周额度的 Antigravity 模型池只显示一个圆环。
- 额度重置后会重新核对读数。过期、估算或查询失败的读数不再触发切换建议。桌面卡片与菜单使用相同的账号顺序。

### 账号与连接

- Codex 重连时会保留其他客户端选择的默认登录。如果运行中的账号已切换、默认登录却未保存，应用会分别说明两项结果。请在重启 Codex 前核对账号。
- Antigravity 会保留官方客户端刚更新的登录。若唤醒预检期间登录发生变化，本次请求会停止。确认尚未发送请求后，可以重新预检并手动重试。
- 同一 API 地址更换密钥前会提示确认。取消替换会保留原密钥。若新任务在保存后才开始，可选择「仅保存，暂不切换」。

### 从 v1.2.6 升级

退出 LimitArc，在原源码目录更新文件，保留 `.local/`、`config/local.json` 和本机签名设置，再运行 `./src/menu.sh --install`。用量统计首次打开时会根据现有本地日志重建索引，无需手动清理。

**兼容性提醒**　仅有周额度或 30 天额度的 Codex 账号可以查看读数。菜单里的手动唤醒和重试仍要求 5 小时和每周额度都有最新读数，且两者均大于零。

## English

You can now set separate refresh intervals for Codex and Antigravity. LimitArc checks the running login during a switch and discards stale responses from the previous account.

**First install**

Download **Source code (zip)** under **Assets**, extract it to a permanent folder and run `./src/menu.sh --install` there. Keep the folder after installation. See the [requirements and quick start](https://github.com/YaonanL1230/LimitArc/blob/v1.3.0/README.md#quick-start).

### Quota and display

- Open **设置 → 通用与外观 → 启动与后台刷新**. Codex accepts 30–86,400 seconds and defaults to 30. Antigravity accepts 1–1,440 minutes and starts at 15. Changing the interval leaves background polling off if it was disabled.
- Codex shows the 5-hour, weekly and 30-day limits your plan reports. An Antigravity pool with only a weekly limit gets one ring.
- LimitArc rechecks quota after a reset. Stale, estimated and failed readings are excluded from switch suggestions. Desktop cards follow the menu’s account order.

### Accounts and connections

- Reconnecting to Codex preserves the default login chosen in another client. If the running account switches but the default cannot be saved, LimitArc reports both outcomes. Check the login before restarting Codex.
- Antigravity keeps credentials refreshed by the official client. If the login changes during a wake preflight, the request stops. Once LimitArc confirms that no prompt was sent, you can run a fresh preview and retry manually.
- Replacing an API key at an existing address requires confirmation. Canceling keeps the previous key. If a task starts after saving, choose **仅保存，暂不切换** to keep the saved key and defer switching.

### Upgrading from v1.2.6

Quit LimitArc, update the files in your existing source folder and run `./src/menu.sh --install`. Preserve `.local/`, `config/local.json` and your local signing settings. The first usage report rebuilds its index from the remaining local logs automatically.

**Compatibility**

Codex accounts with just a weekly or 30-day limit can display quota. Manual wake and retry from the menu still require fresh, positive readings for both the 5-hour and weekly windows.

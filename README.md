# Codex 额度圆环

**macOS only · Windows 暂不支持 · 不限 Pro 套餐**

macOS 上的独立额度覆盖组件：在 Codex 主会话输入框旁显示当前 CLI 账号的剩余额度和重置时间，支持侧栏、缩放及多屏布局。本项目由社区维护，与 OpenAI 无隶属关系。

当前提供 **beta 源码版**及 **Apple 芯片自签名 Beta 安装包**。它通过辅助功能定位窗口，没有修改 Codex 程序。Codex 界面或协议更新后可能需要适配。

## 安装

### 自签名 Beta 安装包（Apple 芯片）

在 [GitHub Releases](https://github.com/wingsthy/codex-quota-widget/releases) 下载 Apple 芯片自签名 Beta DMG 和同名 `.sha256` 文件。在下载目录用 `shasum -a 256 -c <校验文件名>` 核对安装包。

1. **首次打开安装器。** 打开 DMG 并尝试运行 **Install Codex Quota.app**。如果 macOS 提示无法验证开发者，确认来源和校验值后，在「系统设置 → 隐私与安全性」点击「仍要打开」，然后点击「检查并安装」。组件装到 `~/Applications/Codex Quota Overlay.app`；如果 macOS 单独拦住组件，也从这里打开组件一次，再按系统提示操作。参见 [Apple 的首次打开步骤](https://support.apple.com/zh-cn/102445)。
2. **允许辅助功能并确认显示。** 在「Codex 额度圆环设置」中点击「启用辅助功能…」，允许「Codex 额度圆环」，再点击「打开 Codex」。进入主会话后，在原生圆环左边查看剩余额度百分比。安装器的「打开设置窗口」可以重新打开引导。

- 包内提供私有 CPython。**安装使用无需额外安装 Python、OpenSSL 3 或 Xcode Command Line Tools**。请先在 ChatGPT 桌面版中登录，或用已安装的独立 Codex CLI 登录 ChatGPT。
- 点击“检查并安装”后，安装器先运行 `codex --version` 和 `codex login status`。CLI 缺失、无法启动或登录状态未通过时，按窗口提示处理后重试。
- 安装器会沿用已有 CLI 路径，首次安装时查找 `~/.local/bin/codex`、`/opt/homebrew/bin/codex`、`/usr/local/bin/codex`。找不到独立 CLI 时，1.1.2 起会验证并尝试 ChatGPT 桌面版自带的 CLI。用自定义目录时，可在终端运行 `command -v codex`，再点击「选择 Codex CLI…」指定实际可执行文件。两处都找不到时，点击「CLI 安装帮助」。
- 私有 Python 通过 App 内绝对路径和 `-I -S -B` 启动，与用户的 Python、Conda、venv 和 shell 环境隔离。CLI 路径仅写入组件自己的启动配置。
- 升级默认沿用原 LaunchAgent 的 CLI / CODEX_HOME 路径，移除旧的外部 Python 路径。样式、Signing 与凭据不变。新旧签名身份不一致时会在停止原组件前拒绝更新。
- 设置窗口会显示定位和额度读取状态。也可从 `~/Applications` 打开组件，或右键圆环选择「设置与显示状态…」重新查看。签名身份或系统权限变化可能需要重新授权。
- **这个包使用固定自签名，未使用 Developer ID、未经 Apple 公证，按 Beta 发布。** GitHub 可分发自签名包；macOS 可能阻止首次打开。仅在确认下载来源和校验文件可信后，按 [Apple 针对单个应用的打开说明](https://support.apple.com/en-us/102445) 操作，不关闭全局 Gatekeeper、不导入签名私钥或设置系统根证书信任。当前仅在开发机器验证，另一台 Mac 的完整下载/安装流程仍待实测，不保证无提示双击可用。
- 当前预编译包仅验证 arm64。本机 macOS 27 已验证；macOS 13 是构建最低目标，尚未逐版本实测。Intel 可继续使用源码构建，暂未发布预编译包。

### 从源码构建

构建机器仍需要 macOS、Xcode Command Line Tools、Python **3.9+**、OpenSSL **3.x**。系统 LibreSSL 不满足本机签名依赖：

```sh
xcode-select --install
brew install openssl@3
./check-environment.sh --install
./install.sh       # 原源码安装方式，使用本机 Python
./package.sh       # 构建内置 Python 的自签名 Beta DMG
```

预检不创建签名身份或读取凭据。不要删除 `~/Library/Application Support/Codex Quota Overlay/Signing/` 或更改应用标识，否则更新可能无法复用原授权。

源码模式可在安装前设置 `CODEX_QUOTA_CODEX`、`CODEX_QUOTA_PYTHON`、`CODEX_QUOTA_OPENSSL` 为绝对路径；这些变量不存放令牌。`CODEX_HOME` 设置会保留。打包模式强制使用私有 Python，不接受外部 Python 覆盖。运行时固定版本、校验和与裁剪规则见 [打包说明](packaging/README.md)。

## 使用与样式

- 原生圆环左侧显示主要额度；悬停查看其他周期和重置时间，右键刷新、设置或退出。
- 前台每 **5 秒**、后台每 **60 秒**读取，最多一个请求在途，超时 **4 秒**；布局通知可能触发合并补查。
- 临时超时或已识别的临时接口错误会保留上次成功值；悬停可见更新时间。登录失效、额度重置、账号文件元数据变化或缓存超过 10 分钟时不继续展示旧值。未知额度显示 `额度不可用`。
- 切到其他软件时，如果原位置仍露出，会尝试保留；遮挡、最小化、布局/桌面变化、锚点失效或检查超限时保守隐藏，点回 Codex 后重新定位。
- 样式文件：`~/Library/Application Support/Codex Quota Overlay/appearance.json`。字号范围 8–20pt；有效配置约两秒后应用，无需重编译或重新授权。例如：

```json
{"fontSize":13,"normalColor":"#34C759","warningColor":"systemOrange","criticalColor":"systemRed"}
```

圆环默认在 30% 及以上显示绿色，11–29% 显示橙色，0–10% 显示红色。可用 `normalColor`、`warningColor` 和 `criticalColor` 分别自定义。圆环从 12 点开始逆时针扣减。紧凑布局优先保留重置日期。

从旧版升级后，如果仍显示蓝色，可以将 `appearance.json` 中的 `normalColor` 改为 `#34C759`，或删除这一项以采用新默认值。

## Plus / Pro 与额度周期

本组件没有 Pro 专属限制，也不通过套餐名称决定是否显示。只要本机 Codex CLI 当前登录的 ChatGPT 账号能返回额度数据，就按接口内容解析剩余百分比、周期和重置时间。

- **Plus**：如果返回 5 小时窗口（`windowDurationMins: 300`），会读取并显示该窗口；同时返回周窗口时也会保留。当前横条常驻显示第一个额度窗口，其余周期在悬停中查看。
- **Pro**：使用相同的读取与显示规则，不硬编码额度总量或周期，也不会把所有窗口当成周额度。
- 当前读取顺序为优先 `codex` bucket，再按接口的 primary / secondary 顺序。不同账号/阶段可能返回不同周期；是否提供 5 小时或周窗口，以该账号实际响应为准。
- **兼容声明**：代码已解析多周期数据，Plus 形状的数据可通过模拟响应验证；尚未取得真实 Plus 账号完成端到端实测，不宣称已全面验证所有套餐。CLI 的账号可能与桌面账号不同。

Codex 的套餐资格见 [官方说明](https://help.openai.com/en/articles/11369540-using-codex-with-your-chatgpt-plan)，额度协议见 [App Server 文档](https://learn.chatgpt.com/docs/app-server)。API key 的计费余额不属于这里的 ChatGPT 额度显示。

## 日志与排障

默认 `normal` 模式只输出脱敏状态、错误与低频统计，正常统计最短 **5 分钟**汇总，不记录额度值、重置时间、窗口坐标、PID、绝对路径或任意界面正文。日志由 macOS Unified Logging 管理，不在项目内不断追加日志文件。

可选配置 `~/Library/Application Support/Codex Quota Overlay/diagnostics.json`，保存后重启组件生效：

```json
{"level":"debug","debugMinutes":30,"summarySeconds":300}
```

`debug` 包含详细布局和用量诊断，**可能包含使用信息**，不要直接贴到公开 Issue。每次启动最多启用 60 分钟，到期自动回到 normal；默认未开启。恢复常态可改为 `{"level":"normal"}` 并重启。该配置不会改变额度刷新或定位预算。

分享前导出白名单事件：

```sh
# 源码使用者
python3 export_diagnostics.py --last 1h --output "$HOME/Desktop/codex-quota-diagnostics.json"
# 安装包使用者，无需系统 Python
"$HOME/Applications/Codex Quota Overlay.app/Contents/Resources/Python/bin/python3" -I -S -B \
  "$HOME/Applications/Codex Quota Overlay.app/Contents/Resources/export_diagnostics.py" \
  --last 1h --output "$HOME/Desktop/codex-quota-diagnostics.json"
```

导出器丢弃历史原始日志、debug 正文和所有非白名单字段，不覆盖已有文件；仍请查看内容后再分享。详见 [隐私说明](PRIVACY.md) 和 [安全反馈](SECURITY.md)。

## 测试与兼容范围

```sh
./test.sh --unit   # 构建、签名及非交互 Python/Swift 测试
./test.sh --gui    # 独立测试窗口的排序/曝光检查，需已登录的图形会话
```

测试入口统一管理 Swift 依赖；时序型 Python 夹具在 Swift 编译结束后串行执行。GitHub Actions 配置 macOS 15 的 arm64/Intel 两种 runner，不要求真实 Codex 登录，也不执行真实 AX 页面操作。工作流在远程首次运行前不视为 CI 已通过。

| 范围 | 状态 |
| --- | --- |
| 本机 macOS 27.0.1、arm64，CLI 0.172.0、桌面 26.1123.101703 (33106) | 已完成本机构建、Python/Swift 及独立测试窗口回归；真实侧栏/双屏沿用此前使用记录 |
| macOS 15 arm64/Intel | 已配置 CI；远程结果待首次推送后验证 |
| macOS 13（构建最低目标）及其他版本/账号/语言 | 尚未逐一验证，不承诺完整兼容 |

## 已知限制

额度来源是 **Codex CLI 当前账号**，可能与桌面 App 的账号不同；API 余额与 ChatGPT 额度不是同一种数据。组件不复制 `auth.json` 来同步账号。读取接口或网络可能长期无响应；遇到不可用时查看更新时间及错误摘要，不保证实时刷新成功。

自动定位依赖 Codex 辅助功能结构。空间不足、侧栏覆盖、问答卡片、全屏/桌面切换或系统读取变慢时会隐藏兜底；不通过放宽预算强行保持显示。源码及 Beta 安装包使用固定自签名；后续更新需沿用同一身份。自签名并不阻止 GitHub 发布，但首次打开体验受 macOS 策略影响；Developer ID / 公证是未来改善分发体验的可选路线，切换身份时需规划授权迁移。

## 卸载

安装包用户执行 DMG 内的 `Uninstall.command`；源码用户执行 `./uninstall.sh`，移除 App 与登录启动项（也会移除 App 内的私有 Python）。源码、历史 App 备份、样式/诊断配置和本机 Signing 身份会保留；只有确定不再使用或恢复该签名时，才手动清理 Signing 目录。私钥、钥匙串、密码、原始诊断和 `build/` 不应上传。

## 开源与贡献

采用 [MIT 许可证](LICENSE)。提 Issue 时附组件/系统/CLI 版本、复现步骤和脱敏导出，不上传凭据或完整原始系统日志。发布前核对 [发布清单](docs/RELEASING.md)。变更记录见 [CHANGELOG](CHANGELOG.md)，实现细节和历史排障见 [开发文档](docs/DEVELOPMENT.md)。

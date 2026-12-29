# macOS 安装包

`./package.sh` 生成 `build/distribution/Codex-Quota-<version>-macOS-arm64-self-signed-beta.dmg`。1.6.127 起，首次安装由用户拖入应用，推出 DMG 后再打开副本。根目录的 Applications 链接固定指向共享目录 /Applications，不能包含构建机的个人路径。共享目录仍由用户手动升级。需要应用内更新时可拖到个人目录 ~/Applications。双击镜像内的应用会先检查现有副本，没有安装时默认返回访达。只有明确选择个人目录自动安装才会暂存、验证、原子移入个人目录并请求启动。重复打开会检查两个 Applications 目录，复用同版或新版，个人目录的旧版经用户确认后原位更新。共享目录中的应用仍由用户在访达替换。个人目录自动安装时用短期本地记录关联无启动参数的副本；仅在启动未确认时等待，最长 120 秒，不代替用户确认。构建机器需要 Xcode Command Line Tools、Python 3.9+、OpenSSL 3；收件人使用预编译安装包时不需要这些构建依赖。

本地开发包校验成功后，打包脚本按数字版本保留当前架构的本版和上一份校验通过的自签名 Beta DMG，以及对应的 SHA-256 文件。重新构建较旧版本时跳过清理。缺少校验文件、摘要不匹配或其他命名的文件保留供人工核对。此策略只作用于本工作区的 `build/distribution`。

生成 DMG 前，构建脚本检查圆环、私有 Python 及其原生扩展的 arm64 部署目标。任何组件要求高于 macOS 13 时，打包会停在签名载荷的校验阶段。`./verify-package.sh` 也执行这一检查。

默认使用固定自签名，按未公证 Beta 分发。未公证包首次打开可能被 macOS 阻止。干净 Mac 下载后的首次安装仍待验证。构建产物中不包含签名私钥、钥匙串或密码。

### 自签名 Beta 应用内更新

从 1.6.110 起，个人目录安装支持在「关于」下载新版。构建脚本先签应用，制成 DMG 后再用同一证书签署镜像，最后生成摘要。发布时需要上传原始 DMG 和同名 `.dmg.sha256`，不可更名或修改内容。首次升级到 1.6.110 仍需手动打开 DMG。

下载仅接受本仓库对应架构的自签名 Beta 文件名。校验文件上限 512 字节，镜像上限 64 MiB。下载保留系统隔离信息。1.6.114 起，后台准备阶段只校验，不启动安装器。点击「立即更新」后复查摘要，更新程序按已安装应用的签名身份验证 DMG，再只读挂载，核对应用签名、版本和打包标记。通过后由 macOS 打开。仅当同一安装路径的旧进程持有对应版本的一次性确认锁时复用确认，手动打开仍弹出确认。共享目录、开发构建、Developer ID 包保留手动下载入口。

运行 `./verify-package.sh` 会在临时目录检查正式产物及版本不符、镜像被改动、缺少签名的情况。这个检查不启动日用版。

发布机应保留同一签名身份用于后续更新。CI 使用临时签名目录只做测试，不能把每轮新生成证书的包直接作为可连续升级的 Release。未来自动发布需安全导入固定身份，不能将私钥、钥匙串或密码提交到仓库。

## Developer ID 发行

默认 `./package.sh` 只构建自签名 Beta，不向 Apple 提交。以下命令仅供发行维护者使用。公证包与自签名包分目录保存，签名身份不匹配时停止升级。发行签名发生变化后，原辅助功能授权能否延续需要在隔离设备验证。

1. 在发行机上准备 Apple 的 Developer ID Application 签名身份。若有多个有效身份，用 `CODEX_QUOTA_DEVELOPER_ID_SHA1` 指定所选证书的 SHA-1 指纹。
2. 按 [Apple 公证工作流](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow/) 在本机通过 `xcrun notarytool store-credentials` 配置钥匙串。将已有配置的名称设为 `CODEX_QUOTA_NOTARY_PROFILE`。不要把账号、密码或私钥写入项目。
3. 运行 `./package.sh --check-notary`，只检查工具、签名身份与配置名称，不联机验证凭据。
4. 确认可以将安装包提交到 Apple 后，运行 `./package.sh --notarize`。脚本从内到外签名私有 Python 和 App，启用 Hardened Runtime 与时间戳，验证安装包，再签名 DMG 并提交。不会发布到 GitHub。
5. 若提交编号已保存但等待中断，运行 `./package.sh --resume-notarization` 核对原始摘要、签名和提交编号后继续。若提交状态未知或被拒，先查 Apple 提交记录和日志。不要删除待处理目录后直接重传。

仅当 Apple 返回 Accepted，且票据附加、签名、DMG 和系统评估通过，才会在 `build/distribution/notarized-<版本>-arm64/` 中生成 `*-notarized.dmg` 和对应 SHA-256。请在独立 Mac 从真实下载渠道测试后再分发。当前公证命令流程仅经过模拟验证。

## 访达首装与升级验证

在有图形会话的 macOS 开发机从仓库根目录执行 `python3 tests/verify_image_handoff.py`。脚本用唯一的测试应用标识、临时目录、只读 DMG 和独立签名测试程序，用 ditto 模拟拖入两个目标目录，推出镜像后通过 Launch Services 打开并核对进程数。另测误双击默认按钮、个人目录自动安装回执、无参数启动自动收起帮助窗口、运行中升级、替换失败、启动失败和回执后立即退出的回滚。它直接调用确认后的更新逻辑。仍需另测实际按钮和下载后的首次打开提示。

## 私有运行时

- 来源：[astral-sh/python-build-standalone](https://github.com/astral-sh/python-build-standalone)，固定 CPython 3.12.16 / 20261201 `install_only_stripped`。
- 每个架构的 URL、下载字节数、SHA-256 固定在 `python-runtime.json`。构建前后校验；不使用动态 latest，不允许校验失败继续打包。
- 仅 arm64 包经过本次本机验证。x86_64 元数据已固定，但 package.sh 会拒绝发布尚未验证的 Intel 包。
- 下载缓存位于被忽略的 `build/runtime-cache/`。网络中断时可以续传到 `.download` 文件，完整校验成功后才重命名为正式缓存。
- 内置在 `Contents/Resources/Python`。不安装到系统或 Homebrew，不建全局链接，不运行 pip，不改 shell/PATH。主应用用绝对路径和 `-I -S -B` 启动，清除仅对子进程生效的 Python / Conda / venv / DYLD 注入变量。
- 保留标准库、动态扩展及所需共享库；去除 pip、site-packages、ensurepip、未使用的 Tk 扩展及专属动态库/资源、IDE/演示、根 stdlib test、头文件、静态库与字节码缓存。逐个 Mach-O 检查依赖后，移除未被加载、仅供外部嵌入的重复 libpython；私有解释器自身已包含 Python 核心。不通过激进裁剪业务需要的标准库来压体积。
- 运行时源码仓库固定版本的全部 LICENSE / python-licenses 声明随 App 保留于 THIRD_PARTY_LICENSES；文件来源与 SHA-256 见 packaging/licenses/sources.json。应用源码仍使用 MIT，运行时按自身许可证分发。
- 独立 Python 只运行既有标准库读取器及诊断导出；网络仍由用户现有 Codex CLI 负责。安装器不会下载依赖、复制登录令牌或替用户登录。

## 历史安装器与源码安装

`InstallerCore.swift` 使用系统 Foundation / ditto / codesign / launchctl，无 Python、OpenSSL 或编译器运行依赖。GUI 与 `--install` 使用同一个后端；`--verify` 校验安装内容与原签名，`--check-cli` 检查 CLI 与 ChatGPT 登录状态。首次安装带隔离标记的下载包时，`--install` 会提示改用图形安装器完成 macOS 首次打开确认。`--install` 和 `--check-cli` 均可用 `--codex <绝对路径>` 指定可执行文件。

1. 校验完整签名、应用标识、私有运行时以及新包是否满足原 App designated requirement。
2. 检查已配置的 CLI、独立安装或经过签名验证的桌面内置 CLI，以及它的 ChatGPT 登录状态。每条 CLI 检查命令最多等待 5 秒，原始输出仅在内存中分类。
3. 在用户 Applications 内暂存并再校验。默认保留原 CLI 与 CODEX_HOME，用户可显式选择其他 CLI。所选 CLI 目录加入该组件的 LaunchAgent PATH，以便启动依赖同目录 Node 的 npm CLI。
4. 停止原用户 LaunchAgent，备份原 App，原位置替换，原生写入 plist，启动原 label。
5. 替换或启动失败时尝试回滚原 App / plist / 启动项。配置、Signing、认证、TCC 均不改。

若用户手动运行了不由原 LaunchAgent 管理的旧组件，应先退出；安装器不按名字杀进程。旧 App 备份不自动删除，确认稳定后用户可手动清理。

## 验证

```sh
./test.sh --unit
./test.sh --gui
./package.sh
./verify-package.sh
```

`verify-package.sh` 检查所有内置 Mach-O 签名和依赖、迁移后启动、恶意 Python 环境隔离、原生安装/更新/签名拒绝与配置保留，并使用私有 Python 跑现有读取器假 CLI 测试。测试不会操作用户 Codex UI 或复制真实凭据。

Apple 官方发行流程参考：[打包](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)、[发行签名](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac)、[公证](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)。

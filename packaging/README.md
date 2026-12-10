# macOS 安装包

`./package.sh` 生成 `build/distribution/Codex-Quota-<version>-macOS-arm64-self-signed-beta.dmg`。DMG 包含原生安装器、卸载命令、MIT 许可证和隐私说明。构建机器需要 Xcode Command Line Tools、Python 3.9+、OpenSSL 3；收件人使用预编译安装包时不需要这些构建依赖。

本地开发包校验成功后，打包脚本按数字版本保留当前架构的本版和上一份校验通过的自签名 Beta DMG，以及对应的 SHA-256 文件。重新构建较旧版本时跳过清理。缺少校验文件、摘要不匹配或其他命名的文件保留供人工核对。此策略只作用于本工作区的 `build/distribution`。

生成 DMG 前，构建脚本检查安装器、圆环、私有 Python 及其原生扩展的 arm64 部署目标。任何组件要求高于 macOS 13 时，打包会停在签名载荷的校验阶段。`./verify-package.sh` 也执行这一检查。

采用既有固定自签名，没有 Developer ID、没有 Apple 公证，按 Beta 分发。GitHub 发布不强制要求 Apple 签名；未公证包首次打开可能被 macOS 阻止，不能描述为普通用户免提示的正式下载。当前仅完成开发机器验证，干净 Mac 下载/首次安装仍待验证。构建产物中不包含签名私钥、钥匙串或密码。

发布机应保留同一签名身份用于后续更新。CI 使用临时签名目录只做测试，不能把每轮新生成证书的包直接作为可连续升级的 Release。未来自动发布需安全导入固定身份，不能将私钥、钥匙串或密码提交到仓库。

## 私有运行时

- 来源：[astral-sh/python-build-standalone](https://github.com/astral-sh/python-build-standalone)，固定 CPython 3.12.16 / 20261201 `install_only_stripped`。
- 每个架构的 URL、下载字节数、SHA-256 固定在 `python-runtime.json`。构建前后校验；不使用动态 latest，不允许校验失败继续打包。
- 仅 arm64 包经过本次本机验证。x86_64 元数据已固定，但 package.sh 会拒绝发布尚未验证的 Intel 包。
- 下载缓存位于被忽略的 `build/runtime-cache/`。网络中断时可以续传到 `.download` 文件，完整校验成功后才重命名为正式缓存。
- 内置在 `Contents/Resources/Python`。不安装到系统或 Homebrew，不建全局链接，不运行 pip，不改 shell/PATH。主应用用绝对路径和 `-I -S -B` 启动，清除仅对子进程生效的 Python / Conda / venv / DYLD 注入变量。
- 保留标准库、动态扩展及所需共享库；去除 pip、site-packages、ensurepip、未使用的 Tk 扩展及专属动态库/资源、IDE/演示、根 stdlib test、头文件、静态库与字节码缓存。逐个 Mach-O 检查依赖后，移除未被加载、仅供外部嵌入的重复 libpython；私有解释器自身已包含 Python 核心。不通过激进裁剪业务需要的标准库来压体积。
- 运行时源码仓库固定版本的全部 LICENSE / python-licenses 声明随 App 保留于 THIRD_PARTY_LICENSES；文件来源与 SHA-256 见 packaging/licenses/sources.json。应用源码仍使用 MIT，运行时按自身许可证分发。
- 独立 Python 只运行既有标准库读取器及诊断导出；网络仍由用户现有 Codex CLI 负责。安装器不会下载依赖、复制登录令牌或替用户登录。

## 原生安装器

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

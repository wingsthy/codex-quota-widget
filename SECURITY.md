# 安全反馈

本项目提供 beta 源码和自签名、未公证的 macOS Beta 安装包。安全修复优先针对最新源码；旧版本未承诺长期维护。

不要在公开 Issue 中提交令牌、auth.json、Signing 材料、原始系统日志或含业务内容的截图。使用 export_diagnostics.py 的脱敏结果，并查看后再分享。

请通过 GitHub 的 [Report a vulnerability](https://github.com/wingsthy/codex-quota-widget/security/advisories/new) 私下报告安全问题。

报告可包含受影响版本、影响范围、最小复现和修复建议。请勿通过绕过系统权限、读取他人凭据或干扰他人会话来验证本组件问题。

自签名仅用于保持代码身份和校验完整性，不代表 Apple 已审核或公证。只从可信的仓库 Release 获取安装包并核对校验文件。保留系统安全防护，不要求导入维护者私钥或信任新的系统根证书。固定签名身份由发布者在本地保护，CI 测试身份不作为正式更新身份。1.6.114 起，后台可下载并校验更新，替换应用仍需用户明确点击。内置 Python 和 Codex CLI 协议兼容性需随后续版本维护。

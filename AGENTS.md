# TranslateHUD 项目规则

- 以后每次修改功能后，按 [截图识别回归测试](docs/截图识别回归测试.md) 执行现有样本，并记录实际结果；合并或发布时一并说明回归结果。
- 普通文字的 50 张样本尚未提供时，该部分记为“未完成”，不能宣称整套截图回归已经通过。测试入口、样本或环境不可用时，也必须如实标记并说明。
- 截图识别的历史文字对照是 AI 视觉校对的初稿，不是独立人工标注的标准答案；不得将它当成已经完成独立验收的证据。
- 质量反馈通过独立的 receiver/cleanup 函数部署；不要用仓库旧 `backend/src` 覆盖线上 `trial` 或 `trial-stream`。资源边界与验收见 [质量反馈部署说明](backend/deployment-tests/quality-feedback-20261117.md)。
- 安装到用户电脑的 TranslateHUD 测试版统一使用正式 Developer ID Application 签名（Team `T3G57RCDLQ`、包标识 `com.qi.TranslateHUD`），安装到 `/Applications/TranslateHUD.app`；不得用 `TranslateHUD Local Sign`、ad-hoc 或 Apple Development 签名覆盖或运行同包标识的测试副本。
- 安装前核验新旧应用的签名有效且指定要求相互兼容，备份旧应用并保留配置；正式签名不可用或不兼容时停止，不降级签名、不自动重置隐私权限。测试版默认关闭在线更新；Developer ID 签名不等于已公证或已发布。
- 以后涉及翻译提示词、校验器、模型或发版改动，上线前必须按 [发布前测试基线](docs/发布前测试基线.md) 执行对应门禁并记录实测结果，达标后方可上线。
- 在 macOS 上跑客户端单元测试，推荐使用 `./scripts/test-macos.sh`（或配合 `XCODE_XCCONFIG_FILE=Config/Tests.xcconfig`）。

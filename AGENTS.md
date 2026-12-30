# TranslateHUD 项目规则

## 按影响范围测试

- 开发只测本次改动。合入 `main` 前按相对主线的累计差异选测。只有正式发布候选要求完整回归，用户明确指定其他范围时遵循当次要求。
- 先按[改动与测试对应表](docs/按改动选择测试.md)列出受影响的功能、检查和必要的关联路径。更新页测版本显示与检查状态，朗读测语音，浮窗测交互。无关模块不跑，界面调整不触发 OCR、计费或真模型全量。
- 共享逻辑取受影响模块的并集。截图文字排版测文字组，表格识别测表格组与专项，公共 OCR 或分流改动按[截图识别回归测试](docs/截图识别回归测试.md)检查两类。没有改识别链路时无需跑截图样本。
- 只报告实际执行范围。选中项失败、跳过、缺样本或缺环境须说明并处理，不能记为通过。无关项不计入跳过数。已有失败记录保留，模块通过不能替代发布验收。
- 新版工具使用 `scripts/local-ci.py plan` 预览，提交后用 `quick`，合入前用 `merge`，正式发布用 `full` 并完成发布前基线。提交与推送的隐私检查始终保留。

## 项目边界

- 截图识别的历史文字对照是 AI 视觉校对的初稿，不是独立人工标注的标准答案；不得将它当成已经完成独立验收的证据。
- 质量反馈通过独立的 receiver/cleanup 函数部署；不要用仓库旧 `backend/src` 覆盖线上 `trial` 或 `trial-stream`。资源边界与验收见 [质量反馈部署说明](backend/deployment-tests/quality-feedback-20261117.md)。
- 安装到用户电脑的 TranslateHUD 测试版统一使用正式 Developer ID Application 签名（Team `T3G57RCDLQ`、包标识 `com.qi.TranslateHUD`），安装到 `/Applications/TranslateHUD.app`；不得用 `TranslateHUD Local Sign`、ad-hoc 或 Apple Development 签名覆盖或运行同包标识的测试副本。
- 安装前核验新旧应用的签名有效且指定要求相互兼容，备份旧应用并保留配置；正式签名不可用或不兼容时停止，不降级签名、不自动重置隐私权限。测试版默认关闭在线更新；Developer ID 签名不等于已公证或已发布。
- 以后涉及翻译提示词、校验器、模型或发版改动，上线前必须按 [发布前测试基线](docs/发布前测试基线.md) 执行对应门禁并记录实测结果，达标后方可上线。
- 在 macOS 上跑客户端单元测试，推荐使用 `./scripts/test-macos.sh`（或配合 `XCODE_XCCONFIG_FILE=Config/Tests.xcconfig`）。

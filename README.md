# TranslateHUD

[English](README.en.md) | 简体中文

> by [@jisi71](https://github.com/jisi71)

一款 macOS 菜单栏翻译工具。选中文字或框选屏幕区域，按下快捷键，即可在浮窗中查看译文；支持流式输出、原文与译文朗读，以及按需生成中文术语解释。

[v0.4.15 更新说明](docs/releases/v0.4.15.md) · [官网](https://translatehud.com/) · [英文官网](https://translatehud.com/en/) · [官网源码说明](website/README.md)（静态页面在 `website/`，预览和部署方式见该说明）。普通用户请安装官网提供的 Developer ID 公证包，步骤见下方「安装（普通用户）」

使用指南：[在 Mac 上截图翻译表格并保留行列](https://translatehud.com/guides/table-translation/) · [用自己的 API Key 或本地 Ollama 翻译](https://translatehud.com/guides/byok-ollama/)

登录后可从浮窗提交翻译反馈。点“反馈”先检查原文、译文和诊断信息，截图翻译可以取消附图。只有确认提交才会发送反馈。正式版不会自动保存失败原文和截图。

## 界面预览

<img src="docs/screenshots/translation-panel.png" width="720" alt="TranslateHUD 深色翻译浮窗，包含目标语言、置顶、原文、译文、复制、朗读及底部 API 操作栏" />

新版原生界面截图，使用示例文案。顶部切换目标语言、置顶或关闭窗口；中间查看原文、翻译状态和译文；底部查看当前 API 与模型、打开设置、展开上下文或重新翻译。

<details>
<summary>查看错误提示示例</summary>

以下截图使用模拟错误响应，展示提示排版与处理建议；具体错误含义以实际服务商返回为准。

<img src="docs/screenshots/quota-message.png" width="720" alt="模拟额度错误，完整显示可用额度不足及检查余额和用量上限的建议" />

<img src="docs/screenshots/permission-message.png" width="520" alt="屏幕录制权限说明，完整显示授权路径与重新启动软件的建议" />

</details>

## 登录与额度

- **每日免费额度**。在「设置 → 账户」用手机号或邮箱接收验证码并登录，即可使用每日免费额度。免费额度按原文 token 计量。
- **邀请码体验余额**。手机号或邮箱账号可在同一处输入邀请码，一次性领取 ¥2。邀请码和剩余可兑换次数以官网为准。有体验余额时，成功请求按模型实际消耗的 token 结算。余额用完后，可继续使用当日剩余的免费额度。
- **单次原文上限**。使用每日免费额度或邀请码体验余额时，单次原文最多 1000 字。一个汉字算 1 字，一个英文单词也算 1 字；标点、链接里的网址和单独出现的网址不计。日文、韩文和其他非英文仍按字计算。自备 API Key 不受这个上限约束。查看额度可打开账户设置或翻译浮窗底部菜单。
- **自备 API Key 或本地 Ollama**。应用直接连接你选的服务，费用和限制由所选服务决定。
- **API Key 记在钥匙串里**：没保存过，或已经清空时，启动不去读钥匙串。第一次保存并允许之后，重新打开会直接读出。清空输入框会删掉这条记录。
- 体验服务的地址、密钥和部署步骤见 [backend/README.md](backend/README.md)。仓库里没有真实密钥。

## v0.3.2 更新

- **浮窗跟着内容变高**：选区浮窗和截图浮窗都按内容增高，短原文、短译文不再留出大块空白。原文未展开时按文字本身从 1 行长到 6 行；超过 6 行时在这 6 行里滚动，展开和朗读按钮留在滚动区域外面。译文随内容增高，超出可用高度后在正文里滚动。流式输出时译文停在开头，直到你自己往下滚。
- **选区前后文作为翻译参考**：翻译选中文字时，如果读到了前后文，会把选区嵌在同一段节选里发给模型，用来判断文章类型、领域和歧义词。真正翻译的仍是选中文字。名词解释只用这段节选判断领域。截图翻译不附带这段参考。
- **网页和套壳应用更容易读到前后文**：除了焦点元素里的文本，还会尝试网页文本标记，以及有限范围内的相邻文本。读不到时翻译照常进行。
- **前后文窗口**：选区两侧各保留 120 个字符。某一侧被截断时，外侧的省略号不计入这 120 字。

## v0.3.1 更新

- **统一错误指引**：鉴权、余额、权限、接口参数、模型与服务端错误分别给出原因和处理建议；HTTP 402 明确提示“API 账户余额不足”。
- **区分限流和额度**：根据已知服务商错误码细分 HTTP 429，无法确定原因时保留中性提示；额度错误不会当作译文格式错误反复请求。
- **中文网络与超时提示**：区分断网、DNS、连接中断、TLS 和证书错误；说明请求等待、无新译文或总耗时超限，以及实际时间限制。
- **完整显示与隐私**：长提示完整换行，通知浮窗按内容调整高度与停留时间；名词解释不再显示服务响应正文，截图、OCR 与选区错误补充下一步操作。
- **减少界面等待**：API Key 改为按需从原钥匙串记录读取，普通浮窗渲染和配置校验不再触发凭据读取。

## v0.3.0 更新

- **全新深色翻译浮窗**：选中文字翻译与截图翻译使用统一布局，长文本在内容区滚动，顶部和底部操作栏保持可用。
- **常用操作集中显示**：在浮窗内切换目标语言并重新翻译，支持置顶、复制译文、朗读原文与译文、刷新，以及进入 API 设置。
- **查看原文上下文**：展开选中文字前后的文本并突出选中内容；应用未提供前后文时显示提示。截图翻译可按需展开原始截图。
- **TLS 中断自动恢复**：针对尚未出字时发生的特定 TLS 数据校验中断，自动重连并重试一次。网络恢复与质量重试共用每轮最多两次请求额度，保留系统代理和证书校验。
- **翻译可靠性与隐私改进**：完善空译文、缺失或重复索引、提前断开的流式响应校验；减少网址、路径和带中文释义的专名误报；诊断日志不再记录选中文字原文。

## 功能

- **截图翻译**：触发后拉起系统区域框选 → Vision OCR → LLM 翻译 → 原文与译文浮窗，原始截图可按需展开
- **表格翻译**：框选表格时，译文保留行列、空格子和部分合并单元格；宽表可以横向滚动。这并不表示每一种排版细节或每一个合并单元格都能完整保留。识别有误时，可在浮窗里改原文后重新翻译
- **倾斜文字校正**：框选内容带有可靠的倾斜角度时，先在本机校正再识别；角度不确定时沿用原截图
- **二维码识别**：只框选一个二维码时，在本机识别内容。原文区域保持空白，内容显示在译文区域，可以复制或作为链接打开
- **翻译选中**：取当前选中文字（AX 优先，Cmd+C 兜底） → LLM **流式翻译**（边出字边显示，体感等同 DeepSeek 网页） → 浮窗贴在选区下方
- **原生朗读**：原文与译文可分别朗读/停止，优先使用 macOS 已安装的高级或增强 voice，支持中英文混读与语速调节
- **名词解释**：用户展开后才独立请求，最多用中文解释 5 个专有名词、缩写或领域术语
- **目标语言可配**：默认简体中文；当输入主体也是中文时自动反向翻译为英语
- **置顶与上下文**：置顶后选区浮窗不会因点击其他窗口而关闭；可查看应用读到的选中文字前后文，并把它作为翻译参考
- **完整请求 UI**：触发即出 loading 浮窗，支持取消、一键重试；批量请求最多 45 秒，流式请求连续 45 秒无新译文或总耗时超过 120 秒时超时

两个功能共享同一个全局快捷键（默认 `option+w`），App 自动按上下文路由：

- 当前焦点应用有选中文字 → 走「翻译选中」
- 否则 → 走「截图翻译」

也可以在设置里把两个功能绑定到不同快捷键，互不影响。

## 系统要求

- macOS 14.0+
- 一个 OpenAI 兼容协议的 LLM 服务（OpenAI / DeepSeek / Kimi / 智谱 / 通义 / OpenRouter / 本地 Ollama / 自定义）
- 自己编译额外需要：Xcode 15+

## 安装（普通用户）

推荐安装 **Developer ID 公证包**。当前源码版本是 **0.4.15**（构建号 25）。官网下载按钮指向已发布的公证包。

1. 从官网或 GitHub Release 下载公证后的 `TranslateHUD-0.4.15.dmg`
2. 打开 DMG，把 `TranslateHUD.app` 拖到「应用程序」
3. 在「应用程序」里直接双击打开。Gatekeeper 应接受这个包
4. 「辅助功能」和「屏幕录制」仍需手动授权，然后按 [首次使用](#首次使用) 完成配置
5. 打开后可自动更新。自动更新仍用 zip，软件会自己下载处理。公证版大约每天检查一次，也可以在菜单栏选「检查更新…」。订阅里有新版本后，这一项会变成「更新」，并带一个图标；点开就能看说明并安装，不用自己再拖一次 `.app`。以后在软件里更新，不用重新打开「辅助功能」和「屏幕录制」

已经装过、里面还没有「检查更新…」的版本，需要先下载 DMG，手动安装一次带自动更新的公证包。这一次之后就可以在软件里更新。

首次安装请下载已公证的 [TranslateHUD-0.4.15.dmg](https://github.com/jisi71/TranslateHUD/releases/download/v0.4.15/TranslateHUD-0.4.15.dmg)。打开后拖到「应用程序」，一般不用右键绕过。同一 Release 里的 zip 留给软件自动更新用。

本地预览官网：`cd website && python3 -m http.server 8080`，打开 <http://127.0.0.1:8080>。GitHub Pages 或 Vercel 要把站点根目录指到 `website/`，不要指到 `docs/`。细节见 [website/README.md](website/README.md)。

> 安装到用户电脑的测试版统一使用正式 Developer ID 签名。`scripts/install-local.sh` 会检查签名及与已安装版本的兼容性，关闭在线更新，保留旧应用备份，不重置隐私权限。签名不可用就停止，不改用本地证书。测试安装和正式公证发布的区别见 [docs/updates.md](docs/updates.md)。

## 自己编译

```bash
# 1. 安装 xcodegen（一次性）；宿主钥匙串需有正式 Developer ID 签名身份
brew install xcodegen

# 2. 生成 Xcode 工程
cd /path/to/TranslateHUD
xcodegen generate

# 3. 退出已安装的 TranslateHUD，再构建、签名、安装测试版
DEVELOPER_ID_APP="Developer ID Application: yahao qi (T3G57RCDLQ)" \
bash scripts/install-local.sh
```

`TranslateHUD.xcodeproj` 不入库，由 `xcodegen` 生成。改过 `project.yml` 里的 `CLOUDBASE_ENV_ID` 之后，必须再执行 `xcodegen generate`，或者直接跑 `./scripts/install-local.sh`（它会重新生成工程）。如果 yml 已经是新环境、工程文件还是上一次生成的，编出来的 App 仍会登录到旧环境，体验余额会对不上。

如用 Xcode 运行测试版，也必须配置同一正式 Developer ID 签名；不要用工程默认的本地签名启动与正式应用相同包标识的副本。工程需在修改环境 ID 后重新生成。

打 ad-hoc 包仅用于构建诊断，不可安装到用户电脑或启动同包标识的测试副本：

```bash
bash scripts/build-release.sh
# 产物在 releases/TranslateHUD-<version>.zip
```

## 首次使用

1. **授权权限**
   - 启动后：菜单栏 📖 → 「检查权限…」
   - 系统设置 → 隐私与安全性：把 TranslateHUD 在「辅助功能」和「屏幕录制」里都打开。公证包通过 Gatekeeper 后，这两项仍要手动打开；从旧的 ad-hoc 安装换过来时，可能需要重新授权
   - 测试安装使用 `scripts/install-local.sh` 的正式 Developer ID 签名及兼容性检查，避免混用本地签名导致旧授权不匹配
2. **先试用，或配置自己的 LLM**
   - 还没有 API Key：菜单栏 📖 → 「打开设置…」→ 账户。用手机号或邮箱验证码登录后可使用每日免费额度，也可凭邀请码领取 ¥2 体验余额。详见[登录与额度](#登录与额度)
   - 已经有 API Key：选预设服务商（自动填好 baseURL + 推荐 model），填写 **API Key**（存于 macOS Keychain），再点「发送测试翻译」
3. **可选：自定义快捷键**
   - 设置 → 快捷键 section，点录入框直接按下你想要的组合即可
4. **可选：下载高质量朗读声音**
   - 设置 → 朗读 → 「打开系统声音管理」，点击“系统声音”右侧的 `ⓘ`，下载“高音质”或“优化音质”voice
   - 返回 TranslateHUD 后刷新声音列表并试听

## 使用场景

| 场景 | 操作 |
|---|---|
| 翻译屏幕上某段文字（截图法） | 任意 App 按 `option+w` → 拖框 → 释放 → 译文浮窗居中 |
| 翻译选中文字（备忘录 / TextEdit / Safari 等原生 App） | 选中 → `option+w` → 译文浮窗贴在选区下方（AX 命中） |
| 翻译选中文字（Chrome / 飞书 / Claude / VSCode 等 Electron 类） | 选中 → `option+w` → 译文浮窗贴鼠标下方（AX 漏 → Cmd+C 兜底自动接力） |
| 切换目标语言 | 点击浮窗顶部语言菜单，选择后立即重新翻译 |
| 置顶浮窗 | 点击顶部图钉；选区浮窗置顶后，点击其他窗口仍会保留 |
| 查看上下文或截图 | 点击底部上下文按钮；选区翻译显示可读取的前后文，截图翻译显示原始截图 |
| 关闭浮窗 | 点击右上 X 或按 ESC；未置顶的选区浮窗也可通过点击窗口外关闭 |

同键模式先读取辅助功能选区，再用 Cmd+C 补读选区或富文本（最多约 600ms）。两种方式都没读到文字时，无选区、复制超时或只复制到图片等情况会转为截图。Cmd+C 未改变剪贴板时无需写回。

## 已知限制

- 同键模式在 Electron 类应用里最多会等待约 600ms，以避免选区复制较慢时误开截图。如果需要完全独立的行为，可给截图和翻译选中设置不同快捷键。
- **剪贴板历史**。模拟 Cmd+C 后，TranslateHUD 还原原内容，并在写回时附加 `org.nspasteboard.TransientType`。支持该标记的剪贴板管理器（如默认配置的 Maccy）会跳过还原条目。最初复制的选区仍可能留下一条记录，取决于管理器的版本、设置和读取时机。原剪贴板内容仍可用 Cmd+V 粘贴。
- 高级/增强朗读 voice 由 macOS 单独下载，会占用额外磁盘空间；未下载时自动回退到基础 voice。
- 选中文字的前后文仍取决于辅助功能能读到的文本。网页和部分套壳应用会再尝试读取；读不到时翻译照常进行，浮窗提示无法读取前后文。读到的前后文每侧最多 120 个字符，只作为翻译参考。
- 个别 Electron 套壳应用在普通读取失败后，可能会打开系统的增强辅助功能开关。该开关在这个应用本次运行期间一直有效，有可能影响它的窗口动画或位置。浏览器不会走这一步。
- 使用官方服务时，名词解释是独立请求。同一轮翻译因质量检查自动重试，且服务端确认首轮已结算并接受重试凭证时，不会再次扣体验余额或每日免费额度。手动重新翻译按新请求计量。体验余额账本精确到微元（¥0.000001），界面金额四舍五入显示到分。

## 项目结构

```
TranslateHUD/
├── App/                # @main / AppDelegate / 菜单栏 UI
├── Hotkey/             # KeyboardShortcuts 注册 + ModeRouter 路由判断
├── Features/
│   ├── Screenshot/     # ScreenCaptureService / OCRService / FloatingScreenshotWindow / ScreenshotFlow
│   └── Selection/      # SelectionFetcher (AX + Cmd+C) / FloatingTranslationPopover / SelectionFlow
├── Translation/        # ProviderConfig / OpenAICompatibleTranslator / SettingsStore / KeychainHelper
├── Trial/              # 手机号或邮箱登录、体验额度、走服务端代理还是自己的 Key
├── Speech/             # AVSpeechSynthesizer / voice 选择 / 中英混读
├── Settings/           # SettingsView / SettingsWindowController
├── Updates/            # 检查更新。仅 Developer ID 公证包会访问订阅地址
├── Permissions/        # PermissionManager (AX trust + 跳系统设置)
├── Shared/             # TranslationPanel / AppLog / ToastCenter / WindowRegistry / DiagnosticsRunner
└── Resources/          # Info.plist / Assets.xcassets
backend/                # 体验额度账本和翻译代理，部署说明见 backend/README.md
```

单元测试位于 `TranslateHUDTests/`，覆盖路由、选区抓取与上下文、翻译质量、错误分类与隐私、TLS 恢复与请求额度、取消与超时、名词解释、朗读分段和提示尺寸。

提交、主线同步与正式分发见[本机验证与发布](docs/本机验证与发布.md)。本机运行完整测试，仅对已经同步的提交显式回传检查状态。

从[产品流程与上线测试](docs/产品流程与上线测试.md)查看本次改动需要验证的用户操作和放行条件。日常开发用 `python3 -B scripts/test-groups.py daily`，分开汇报常规自动检查与内置样本。外部截图回归与开发诊断按[测试分类与入口](docs/测试分类与入口.md)单独执行。

在 macOS 上跑客户端全量单元测试，推荐使用 `./scripts/test-macos.sh`（或配合 `XCODE_XCCONFIG_FILE=Config/Tests.xcconfig`）。

## 关键设计决策

- **路由策略**：`HotkeyManager` 注册两个 `KeyboardShortcuts.Name`，共用同一组合时 handler 会双触发；`HotkeyManager` 用 100ms debounce 合并，再交给 `ModeRouter` 按 AX 选区状态判路由。
- **安装签名一致**：用户电脑上的测试版及正式版保持同一 Developer ID 团队、包标识和兼容的指定要求。测试安装脚本不再生成本地自签名证书，也不会重置 TCC 权限。
- **OpenAI 兼容协议**：填了自己的 API Key，或地址指向本机时，直接请求这个接口（含本地 Ollama）。没填 Key 时，体验翻译改走 `backend/` 里的代理，由服务端拿着密钥去请求同一个协议。没单独写 Anthropic / Gemini 协议族。
- **AX 优先 + Cmd+C 补读**。`SelectionFetcher.fetch()` 先尝试 AX，再用 Cmd+C 补读并优先使用剪贴板中的富文本。剪贴板变化时，写回原内容并附加临时标记。

## 排错

- **快捷键没反应**：查 Console.app，过滤 `subsystem == com.qi.TranslateHUD`
- **AX 失效（理论上不应该发生）**：如已授权仍无效，到系统设置里删掉 TranslateHUD 旧条目再重新添加
- **HTTP 错误**：设置 → 「发送测试翻译」可看到 HTTP 错误码和处理建议；不展示服务响应原文，避免泄漏私人内容
- **余额或额度不足**：402 提示检查 API 账户余额；429 会按已知错误码区分限流与额度不足。请按提示检查服务商平台的余额、额度和用量上限
- **网络与超时**：按提示检查网络、DNS 或代理；超时会说明是请求等待、连续无新译文还是总耗时超限。原文较长或模型响应较慢时，可缩短原文或更换模型
- **TLS 错误**：尚未出字时发生特定 TLS 数据校验中断，会显示“重试中”并自动重连一次；连续失败时可检查系统代理与网络后手动刷新。证书错误不会自动重试或绕过校验
- **质量校验失败**：最多请求两次；网址、路径和带中文说明的专名允许保留原样，完整结果仅有漏译软提示时保留译文，并显示灰色提示及可预览确认的反馈按钮；空译文、整段回吐和提前中断等硬失败仍会报错。可缩短原文或更换模型后手动重试
- **想清空所有配置**：

  ```bash
  defaults delete com.qi.TranslateHUD
  security delete-generic-password -s com.qi.TranslateHUD -a translation.apiKey
  ```

## 依赖

- [sindresorhus/KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts) — 全局快捷键 + SwiftUI Recorder（SPM 自动拉取）
- [Sparkle](https://github.com/sparkle-project/Sparkle) — 公证版的检查更新与安装（SPM，2.10.1）。本机签名的包不会启用

## License

[MIT](LICENSE) © 2026 [@jisi71](https://github.com/jisi71)

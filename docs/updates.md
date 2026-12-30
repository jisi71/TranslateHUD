# 在线更新

公证过的 TranslateHUD 可以在软件里更新。`scripts/install-local.sh` 安装的 Developer ID 测试版关闭在线更新，`scripts/build-release.sh` 生成的 ad-hoc 包也关闭在线更新。

普通用户首次安装下载 DMG，打开后把 TranslateHUD 拖到「应用程序」。自动更新仍用 zip，由 Sparkle 2.10.1 负责下载、校验和安装。订阅地址写在工程设置里，以后改到官网不用改更新代码。

## 用户会看到什么

- 打开「设置 → 更新」，立即显示当前版本号和构建号。只读查询完成后，两个编号均一致时显示「已是最新版本」，不一致时列出最新正式版的版本号和构建号。查询失败时保留当前版本并提示重试。
- 正式版可点「检查更新…」手动检查。是否可安装由 Sparkle 判断。
- 公证版打开后大约每天悄悄查一次，不会每秒都查。没新版本时不弹窗。
- 查到更新的版本后，这一项变成「更新」，左边有一个向下的圆圈图标。点它会打开更新说明，可以选择稍后提醒或现在安装。
- 选现在安装：下载公证过的压缩包，核对 EdDSA 签名，装好后重新打开。不用自己把 `.app` 拖进「应用程序」。重新打开后，菜单回到「检查更新…」。跳过这一版也会回到「检查更新…」。
- 网络失败、签名对不上或公证没通过时，会说明原因。正在用的软件不会被换掉。如果已经显示「更新」，一次断网不会把它改回去。
- 使用 Developer ID 签名且显式关闭更新的本机版，仅在打开更新页或点击该页的「检查更新」时读取公开订阅。不会下载或安装应用包。菜单栏的「检查更新…」仍然只说明在线更新已关闭。
- Debug 和非 Developer ID 签名的包不联网查询版本。

## 云端推送就是发一份新订阅

软件没有单独的推送通知，也不会自己收到一条“有更新了”的消息。发布新公证包时，把首次安装用的 DMG、更新用的 zip 和 `appcast.xml` 传到同一个 GitHub Release，就是这次说的推送。

客户端通过订阅了解新版本。设置页只读查询版本信息，Sparkle 负责每天的后台检查和用户发起的手动更新。清单里的构建号比正在用的更大，菜单才变成「更新」。构建号没有更大，菜单保持「检查更新…」。

请把软件放在「应用程序」文件夹里再更新。如果是从下载目录直接打开的，macOS 不让它替换自己。

## 更新后不用重新授权

正常在线更新保留兼容的签名要求时，通常无需重新打开「辅助功能」和「屏幕录制」。

系统认的是这三件事，不是版本号：

- 包标识一直是 `com.qi.TranslateHUD`
- 签名一直是同一支 Developer ID Application（同一个 Team ID）
- Sparkle 原地替换「应用程序」里的 `TranslateHUD.app`，不另外装一个新名字的 App

首次使用时仍需要用户授权。从旧的 ad-hoc 或本地自签名包换成 Developer ID 包，旧授权可能不兼容，需要重新授权；正常更新应保持新旧指定要求相互兼容。

下面几种情况会让系统把它当成新 App，用户必须重新授权。发版脚本会挡住前两种：

- 换了 Apple Team ID
- 改了包标识
- 更新包改用 ad-hoc，或改用 `TranslateHUD Local Sign`
- 用旧的自签名安装脚本或手动重签覆盖正式版；当前 `scripts/install-local.sh` 已改为只接受正式 Developer ID 签名，不再重置权限

Team ID 写在 `Config/DeveloperTeamID`。第一次带更新功能的公证前填上并提交。填的必须是现在公测公证包上的那一个 Team ID，不要新开一支 Developer ID。以后 `scripts/developer-id-release.sh` 发现签名不是这一支、包标识变了，或证书变成 ad-hoc / `TranslateHUD Local Sign`，就停止，不会把那样的包写进订阅。

## 安装到用户电脑的测试版

测试版统一使用正式 Developer ID Application 签名，Team 为 `T3G57RCDLQ`，包标识为 `com.qi.TranslateHUD`。保留 `/Applications/TranslateHUD.app` 这一安装位置，不使用自签名或 ad-hoc 包覆盖它，也不运行相同包标识的旧测试副本。

在已完成测试的源码目录执行（下列命令会构建并安装，不只是检查）：

```bash
DEVELOPER_ID_APP="Developer ID Application: yahao qi (T3G57RCDLQ)" \
bash scripts/install-local.sh
```

脚本使用 Release 配置和硬化运行时，关闭在线更新；安装前核验正式签名及新旧指定要求的双向兼容性。需先退出已安装的应用；替换前保留旧应用 zip 备份，配置及隐私授权不重置。签名不可用或校验失败就停止，不回退到本地证书。该步骤不提交公证、不发布版本；正式发布仍走下方公证流程。

只校验已有候选包的签名及与当前安装版本的兼容性，不构建、不安装：

```bash
bash scripts/install-local.sh --verify-only /path/to/TranslateHUD.app
```

## 第一次必须手动装一次

现在已经装上的版本里没有更新功能，不会自己变成新版本。

先发布一版带这次功能的公证包，用户下载 DMG，打开后把 TranslateHUD 拖进「应用程序」。从这一版起，以后的版本才能在软件里更新。

Sparkle 比较的是构建号（`CURRENT_PROJECT_VERSION`），不是只看 `0.4.0` 这种版本名。每次发版都要把构建号加一。

`project.yml` 的 `MARKETING_VERSION` 对应 App 的 `CFBundleShortVersionString`、发布标签 `v<版本>`、DMG 和 ZIP 文件名，以及订阅里的 `sparkle:shortVersionString`。构建号对应 App 的 `CFBundleVersion` 和订阅里的 `sparkle:version`。

## 一次性：准备签名密钥

在你自己的 Mac 上做，只做一次。不要把私钥发到聊天里。

```bash
bash scripts/sparkle-generate-keys.sh
```

脚本会：

1. 在登录钥匙串里生成 EdDSA 密钥，账户名是 `translatehud`（避免和别的 Sparkle 应用混用）。
2. 把公钥写进 `Config/Sparkle.xcconfig` 的 `SPARKLE_PUBLIC_ED_KEY`。这个文件可以提交。编进 App 的是 Info.plist 的 `SUPublicEDKey`。
3. 把私钥导出到 `~/.config/translatehud/sparkle_eddsa_private_key`，权限 `600`。这个路径在仓库外面。

钥匙串弹窗要选允许。公钥丢了可以再运行脚本，它会打印已有的那一把，不会另起一新的。

若要在 CI 里签名，把私钥文件里的那一行放进 secret，名字用 `SPARKLE_PRIVATE_KEY`。发版脚本从环境变量读入，不会把它放到命令行参数里。不要把私钥提交进仓库。

换电脑时，把 `~/.config/translatehud/sparkle_eddsa_private_key` 拷到新 Mac 的同一路径。发版脚本会直接读这个文件。若还想放进钥匙串，先运行一次 `scripts/sparkle-generate-keys.sh` 让它下载工具，再执行：

```bash
~/Library/Caches/TranslateHUD/sparkle-2.10.1/bin/generate_keys \
  -f ~/.config/translatehud/sparkle_eddsa_private_key \
  --account translatehud
```

## 每次发版要公开的文件

签名公证和分发分开办理。先按[本机验证与发布](本机验证与发布.md)准备候选、四层证据及本次批准。

在 `project.yml` 里递增 `CURRENT_PROJECT_VERSION` 和 `MARKETING_VERSION`。短说明可以写成环境变量 `TRANSLATEHUD_RELEASE_NOTES`，或放在 `docs/releases/v版本号.md` 里用列表。更新窗口只取前面几条。打包脚本需要 `python3`。

在 Mac 上配置公证凭据（密码由系统钥匙串保存，不要写进脚本）：

```bash
xcrun notarytool store-credentials "translatehud-notary" \
  --apple-id "你的 Apple ID" \
  --team-id "TEAMID"
```

然后：

```bash
DEVELOPER_ID_APP="Developer ID Application: 你的名字 (TEAMID)" \
DEVELOPER_ID_TEAM_ID="TEAMID" \
NOTARY_KEYCHAIN_PROFILE="translatehud-notary" \
TRANSLATEHUD_RELEASE_REVIEW="$RUN/review.json" \
TRANSLATEHUD_RELEASE_APPROVAL="$APPROVED_EVIDENCE_ID" \
TRANSLATEHUD_NOTARIZE=1 \
bash scripts/developer-id-release.sh
```

想先看会用哪些地址、密钥在不在，以及会打 DMG 的说明，而不编译或实际打包：

```bash
bash scripts/developer-id-release.sh --dry-run
```

脚本会打出通用二进制、打开硬化运行时、打开在线更新，并确认包是 Developer ID 签名且带有 Sparkle。App 公证、装订后，会再打出带 App 和「应用程序」快捷方式的 DMG。脚本用同一个 Developer ID 签名 DMG，再单独公证、装订并通过 Gatekeeper 核验。ZIP 用于 EdDSA 签名及 appcast 更新。公证成功后才改仓库里的 `appcast.xml`。没设 `TRANSLATEHUD_NOTARIZE=1` 时只在 `releases/` 里留预览，避免把未公证的包写进订阅。

同一个 GitHub Release（标签 `v版本号`，且不能是预发布或草稿）上传三个附件：

| 文件 | 附件名 | 用途 |
|---|---|---|
| `releases/TranslateHUD-<版本>.dmg` | 保持这个文件名 | 首次安装，打开后拖到「应用程序」 |
| `releases/TranslateHUD-<版本>.zip` | 保持这个文件名 | Sparkle 自动更新，appcast 下载地址仍指向它 |
| `appcast.xml` | 必须叫 `appcast.xml` | 更新订阅 |

不要上传私钥。先核对成品、单独提交订阅、重跑完整回归，再执行 `python3 -B scripts/release-gate.py distribution`。确认分发授权后才可将对应提交的三份附件公开。默认后台更新间隔为 86400 秒，手动更新不受此限制。

用户软件里的订阅地址是：

`https://github.com/jisi71/TranslateHUD/releases/latest/download/appcast.xml`

安装包地址写在 appcast 里，默认是：

`https://github.com/jisi71/TranslateHUD/releases/download/v<版本>/TranslateHUD-<版本>.zip`

`releases/latest` 指向最新的正式 Release。所以每个正式 Release 都要带上名为 `appcast.xml` 的附件，并且里面的构建号比用户正在用的更大。仓库根目录的 `appcast.xml` 保留更新历史，客户端读取的是 Release 同名附件。发版脚本签名 ZIP 后，先在 `releases/appcast.xml` 写入该版本的条目。正式公证流程会把结果同步回仓库根目录；发布时上传这份清单，GitHub 不会替项目生成。

先在发版工作树更新 README 和官网里的版本信息。发版脚本生成候选订阅后会自动运行一致性检查，公证通过并核对本机验收记录和三份附件后才同步仓库根目录的订阅。也可单独运行离线检查。默认读取仓库根目录的订阅；核对候选清单时，可指定 `--appcast releases/appcast.xml`。

```bash
python3 scripts/check-release-consistency.py
```

检查通过表示工程版本和构建号、最新订阅条目、README 与官网的安装版本一致，首页和隐私页的下载按钮及 `website/js/download.js` 都指向同一个 DMG。公网可访问性、Developer ID、公证和 Sparkle 签名仍需在发版流程中核验。

## 以后改到官网

改 `project.yml` 里的 `TRANSLATEHUD_UPDATE_FEED_URL`，重新发一版。已经装上的旧包仍会访问原来的 GitHub 地址，所以这一版还是要发到原来的订阅上。用户更新到这一版之后，才会改去新地址。

更新 ZIP 若也改放在官网，发版时设置 `TRANSLATEHUD_DOWNLOAD_BASE_URL`。它只影响 appcast 里的下载链接；运行一致性检查时用 `--download-base` 指定同一前缀。

## 本机包为什么不会自动更新

同时满足下面几条才会启动 Sparkle 更新流程。

- 不是 Debug
- `TranslateHUDUpdatesEnabled` 为 YES（只有公证脚本会打开）
- Info.plist 里有公钥，订阅地址是 https
- 签名是 Apple Developer ID Application，不是 “TranslateHUD Local Sign”，也不是 ad-hoc

`install-local.sh` 和 `build-release.sh` 都会把开关设为 NO。Developer ID 测试版通过关闭该开关留在本机；ad-hoc 包还会被运行时签名检查拦住。

## 和 Sparkle 文档的对应关系

- 接入说明：<https://sparkle-project.org/documentation/>
- 发版和 appcast：<https://sparkle-project.org/documentation/publishing/>
- 工具版本见 `scripts/sparkle-version`，和 `project.yml` 里的 Sparkle 版本一致。

# 体验额度服务

[统一后端回归与发布](../docs/统一后端回归与发布.md)说明两份候选包的准备、构建、兼容测试、真实模型对照和回退。账号函数与翻译函数从同一份源码构建，使用分别锁定的运行依赖。当前线上绑定以实际核对为准。历史部署文件保留作对照。

TranslateHUD 0.4.0 让没有自己 API Key 的人先用手机号试翻译。这一层服务做三件事：

1. 确认是哪一个云开发账号（每个手机号对应一个用户 ID）。
2. 登录本身不送钱。用户在 App 里输入邀请码，校验通过才送 **¥2.00**。同一个账号只能成功领一次。
3. 用服务端保存的翻译密钥去请求模型，按上游实际 token 费用扣体验额度，再把结果交回 App。App 已经会边出字边显示，所以这里把模型的流式结果转回去，并在末尾带上结算结果，用来更新体验余额。App 不显示这一次扣了多少。同一个账号同时最多跑 3 条翻译。

短信登录走腾讯云开发，不经过这层服务。云开发环境：

- envId：`translatehud-d4gl951eo8bef4702`。这是 TranslateHUD 自己的云开发个人版，不要再用语音记录那个环境。
- 地域：上海 `ap-shanghai`（短信验证码登录只支持上海）
- 控制台里的「短信验证码登录」需要在这个新环境里打开，渠道用云开发短信资源包。
- 账本用云数据库（文档型），集合名 `trial_accounts`。不要改成 PostgreSQL。新环境不用先在控制台手工建这个集合：服务第一次读余额时会自己创建。创建失败时，App 会显示「读取失败」，点设置里余额旁边的刷新图标可以再读一次。

本节记述手机号试用服务的历史设计；邮箱登录及后续改动以代码和当前验收结果为准。

## 规则

- 用户 ID 用云开发登录返回的 `sub`。手机号是否重复，交给云开发的短信登录。
- 登录、查询余额都**不会**再自动送 ¥2.00。要送体验额度，用户登录后在设置里输入邀请码，服务校验通过才入账 2,000,000 微元。手机号登录和邮箱登录都可以兑换。不再要求中国大陆手机号。客户端请求里自带的手机号不算资格。
- 默认邀请码是 `translatehud-200`。这是给用户看的，不是密钥。要用别的公开码，设置环境变量 `TRIAL_INVITE_CODE`（几个码用英文逗号隔开，会替换默认码，并出现在官网剩余次数接口里）。不公开的额外码写在云数据库集合 `trial_invite`、文档 `config` 的 `codes` 里，不要写进 `TRIAL_INVITE_CODE`。额外码和公开码一起有效，共用同一个 `redeemedCount` 和同一份 `maxRedeems`，不会各自再得一份名额。官网接口只公布公开码。比对时只去掉首尾空白，大小写必须一致。
- 同一个账号只能成功领一次。账本里已经有 `giftGranted`，或者是早期自动送过 ¥2、文档里没有这个字段的老账号，都算已经领过。再输码会提示「这个账号已经领过体验额度。」，余额不加。
- 邀请码一共能成功领多少次，默认 **200** 次（大约 ¥400）。环境变量 `TRIAL_INVITE_MAX_REDEEMS` 和文档 `config.maxRedeems` 里更大的那个生效。把其中任意一个改大就能加名额，不用改代码、不用发新版本。已领次数存在 `config.redeemedCount`，成功领一次加 1。
- 次数用尽时，兑换接口返回 `trial_invite_exhausted`，文案是「邀请码次数用尽」。这个账号不会得到赠送额度。
- 同一个登录账号，同一时刻最多 **3** 条翻译在跑（流式没结束也算）。第 4 条直接拒绝，文案是「同时进行的翻译太多了（同一账号最多 3 个）。请等当前翻译结束后再试。」服务重启后，卡住的名额最多再占 3 分钟。
- 账本用「微元」记账。1 元 = 1,000,000 微元，1 分 = 10,000 微元。赠送 ¥2.00 = 2,000,000 微元。以前只存了 `balanceFen`（单位是分）的旧账号，读出来时按 1 分 = 10,000 微元换算，不会把 200 分当成 200 微元。
- 单次原文按「字」计数，规则在 `src/sourceUnits.js`，和 Mac 端 `TrialSourceUnits.swift` 相同。一个汉字算 1。一个英文单词算 1：连续的拉丁字母或数字是一个单词，中间的撇号或连字符（如 don't、well-known、COVID-19）仍算一个。标点、空白不算。日文假名、韩文音节和其他非拉丁字母仍按字算，一个算 1。表情算 1。
- 链接里的网址不算进这 1000 字，单独出现的 `http://`、`https://` 网址和 `www.` 网址也不算。链路上看得见的文字照算。只剩网址或标点时，当作没有可翻译的文字。
- 单次原文最多 **1000** 字。超过时接口返回：`超出单次翻译上限（体验额度单次最多 1000 字，英文一个单词算一个字）`。不会去调用翻译接口，也不会扣费。这个上限不决定扣多少钱。线上要等试用服务重新部署后才按新规则生效。
- 计费：一次调用成功，并且上游返回了 `usage.prompt_tokens` 和 `usage.completion_tokens` 之后，按配置的单价扣微元。单价是**每 100 万 token 多少元**，输入和输出分开，先换成「每 100 万 token 多少微元」（元 × 1,000,000）。扣费是 `floor(token 数 × 这个单价 / 1,000,000)`。除不尽时丢掉的零头小于 1 微元（¥0.000001），不会向上进到分，也没有「至少扣 1 分」。很短的一次可以只扣几微元，甚至在单价极低时扣 0 微元。余额不会扣成负数：最后一笔如果比剩余额度贵，扣到 0 为止，多出来的部分这次由服务承担，下一笔会被拒绝。
- 默认单价是 2026-10 的 DeepSeek Flash **高峰**价（比空闲贵，避免工作日下午少扣）：输入未命中缓存 ¥2 / 百万 token，输入命中缓存 ¥0.04 / 百万 token，输出 ¥8 / 百万 token。空闲大约是一半。模型或官方价格变了，要改下面的环境变量，改完才跟账单一致。
- 只有响应里明确带了 `prompt_cache_hit_tokens`（或 OpenAI 的 `prompt_tokens_details.cached_tokens`）时，命中的部分才按缓存价。没有这个字段时，全部输入按未命中价计，避免少扣。`total_tokens` 比输入加输出还多出来的部分，按三者里更高的单价计。
- 界面只显示体验余额，金额显示到分（¥0.01），**只用于显示**。分按四舍五入，满 0.5 分进 1 分。不显示本次花费。账本和「余额是不是 0」仍用微元。一次只花几微元时，体验余额在扣满半分之前仍显示 ¥2.00，但微元余额已经变了。余额显示成 ¥0.00 时，只要微元还大于 0，仍可以再翻译；余额为零时使用剩余的每日免费额度。响应里的 `costFen`、`chargedFen`、`balanceFen` 以及 `X-Trial-*-Fen` 都是这个显示值。精确数字是 `costMicroYuan`、`chargedMicroYuan`、`balanceMicroYuan` 和 `X-Trial-*-Micro-Yuan`。App 只用余额更新界面。
- 流式请求会带上 `stream_options.include_usage = true`，这样兼容接口才会在最后一个分片里给出 usage。用量出现后才扣费，并在 `[DONE]` 之前追加一条 `translatehud_trial`（`choices` 为空，旧版 App 会跳过）。非流式把同样的数字放进响应头，以及 JSON 里的 `translatehud_trial`。
- 账号有余额时按模型用量结算，最多扣至余额为零。零余额请求使用每日 3,000 个原文 Token 的免费额度，北京时间零点重置。单次长度检查与每日免费额度分开计算。登录与使用免费翻译不要求先领取邀请码。
- 同一账号最多 3 个在途请求。数据库在同一事务里检查当日用量和预占，单个已获准请求可以正常完成并超过剩余额度。中途失败释放预占。跨日请求不会扣减新一天额度。
- 上游失败、没有有效 usage 或在 usage 到达前断开，不扣费。首轮正常结算后，符合条件的同账号质量重试在三分钟内可免扣一次。原文、目标语言、模式和上下文须匹配。并发重试只核销一张凭证，已核销的凭证不会因上游失败而恢复。
- 已用完免费额度且没有余额时，服务返回 429 和 `trial_daily_limit`。
- 没有用量：`这次翻译没有返回用量，没有扣体验额度。请稍后再试。`
- 翻译接口报错：`体验翻译暂时没有完成，这次没有扣体验额度。请稍后再试。`
- 原文放在请求头 `X-TranslateHUD-Source`（UTF-8 的 Base64）。服务端只把这份原文（加上 App 附带的一小段前后文）发给模型，不转发客户端自己写的长提示。请求里如果还有别的、对不上的长文本，直接拒绝，不扣额度，也不会去调用模型。提示词里的前后文不计入这 1000 字。扣费看的是上游 token，不是这 1000 字。App 如果因为译文不合格再请求一次，成功的那次会再扣一次。
- 名词解释走同一个接口，同样扣费，同样有 1000 字上限。划词、截图、浮窗里改原文后重译，都用同一条计数规则。朗读不走网络。自备 API Key 不走这个上限。

## 你要填的秘密

复制 `backend/.env.example` 为 `backend/.env`。不要把 `.env` 提交到 git。

| 名字 | 放哪 | 说明 |
|---|---|---|
| `TRANSLATION_API_KEY` | 只在服务端 | 翻译接口的密钥。App 里看不到 |
| `TRANSLATION_BASE_URL` | 服务端 | 例如 `https://api.deepseek.com/v1` |
| `TRANSLATION_MODEL` | 服务端 | 例如 `deepseek-v4-flash`。换模型时把下面三个单价一起改成该模型的账单价格 |
| `TRIAL_PRICE_INPUT_YUAN_PER_MILLION` | 服务端 | 输入（缓存未命中）每 100 万 token 多少元。默认 `2` |
| `TRIAL_PRICE_CACHE_HIT_YUAN_PER_MILLION` | 服务端 | 输入缓存命中每 100 万 token 多少元。默认 `0.04`。不想区分缓存时，设成和输入价一样 |
| `TRIAL_PRICE_OUTPUT_YUAN_PER_MILLION` | 服务端 | 输出每 100 万 token 多少元。默认 `8` |
| `TENCENT_SECRET_ID` / `TENCENT_SECRET_KEY` | 服务端，用云数据库时 | 腾讯云 API 密钥。云函数里可以不填，函数自带环境身份 |
| `CLOUDBASE_ENV_ID` | 可以公开 | 已经是 `translatehud-d4gl951eo8bef4702` |
| `TRIAL_INVITE_CODE` | 可以公开 | 不填就是 `translatehud-200`。填写后改用你写的码，并出现在官网的剩余次数接口里。不公开的额外码不要写在这里，写在 `trial_invite` 文档 `config` 的 `codes` |
| `TRIAL_INVITE_MAX_REDEEMS` | 可以公开 | 邀请码成功领取的次数上限。不填是 200。和数据库里的 `maxRedeems` 比，取更大的那个 |
| `TRIAL_PROXY_BASE_URL` | App 编译配置 | 体验服务地址，以 `/v1` 结尾。写在 `project.yml`，编进 App。设置里没有这一栏 |

App 的编译默认值在 `project.yml`。临时改到别的服务时，按 `Config/Secrets.xcconfig.example` 改 `TRIAL_PROXY_BASE_URL`，再重新生成工程。

## 本地先跑起来

开发使用 Node.js 20 以上，先按[双包说明](../docs/统一后端回归与发布.md)安装锁定依赖。

```bash
cd backend
cp .env.example .env
# 编辑 .env，至少填上 TRANSLATION_API_KEY
npm test
node --env-file=.env server.js
```

`npm test` 只用假的翻译接口，不会产生费用。

本地默认把账本写在 `backend/data/accounts.json`，邀请码已领次数也在这个文件里。这个文件只适合你自己试。正式环境必须用下面的云数据库，否则服务一重启，已领次数会丢，邀请码可能再送出一批 ¥2.00。

健康检查：`GET http://127.0.0.1:8787/healthz`

要对着本机服务试 App，把 `project.yml` 里的 `TRIAL_PROXY_BASE_URL` 改成 `http://127.0.0.1:8787/v1`，再重新生成工程。

## 生产候选包

在干净提交上运行 `npm run stage` 只构建本机候选。正式核验使用 `local-ci.py full` 生成并验证过的两个包。按[双包流程](../docs/统一后端回归与发布.md)检查线上基线和实际回包，禁止从开发目录、旧补丁或 Dockerfile 直接覆盖云函数。两个函数的参数、密钥和服务权限由环境独立提供。测试通过不会触发发布。

## 独立翻译质量反馈

`POST /v1/trial/quality-feedback` 和 `GET /v1/trial/quality-feedback/capability` 指向独立的 `quality-feedback-receiver`，不依赖重新部署原翻译函数。只在登录用户预览确认后接收原译文快照，事务去重、每账号每小时最多10条，30天后由私有 `quality-feedback-cleanup` 小时任务清理。两张集合禁止普通用户直接读写。

源文件、开关、timer、权限、实际提交/去重和定时清理验收见[质量反馈部署说明](deployment-tests/quality-feedback-20261117.md)。这不是原来的图文问题反馈接口，也不调用翻译模型或计入翻译账本。

## 线上云函数

当前登记的服务角色为账户 `trial` 与翻译 `trial-stream-shared`。以下为接口说明，实际版本、网关路径、账本和限额以发布前只读核对为准。

- `POST /v1/trial/account`：查询余额。不送钱
- `POST /v1/trial/redeem`：登录后提交邀请码，领 ¥2.00。请求头带云开发 access token
- `GET /v1/trial/invite-status`：不用登录。给官网看邀请码和剩余次数
- `POST /v1/trial/errors`：只在失败时记一条短记录。见下面「失败记录」
- `POST /v1/chat/completions`：翻译。请求头带用户的云开发 access token，以及 `X-TranslateHUD-Source`
- `POST /v1/trial/feedback`：问题反馈。见下面一节。

如果 CLI 报事务写法不对，对照当前 `@cloudbase/node-sdk` 的 `startTransaction` / `doc().set()`。逻辑在 `src/cloudBaseStore.js`。失败记录的写入在 `src/errorLogStore.js`，用的是普通 `add`，不走账本事务。

## 失败记录（公测）

翻译、截图识别、朗读、名词解释、体验登录、邀请码领取失败时，App 会额外打一条很短的记录，方便看公测里为什么失败。成功的翻译不记。记不上、或者服务还没升级，用户看到的提示和现在一样，不会多一个报错。

只记失败，不记原文、译文、截图、剪贴板、提示词、API Key、登录 token、手机号。技术摘要最多是一个模块名，例如 `TranslationError.parse`，没有堆栈。

### 谁可以写

- 请求头带了云开发 access token：和查余额一样先校验。通过后，`userId` 用云开发的 `sub`（账本文档 ID），不是手机号。短号 `displayId`（例如 `00001`）只有格式像短号时才留下。
- 没带 token：可以记。`userId` 和 `displayId` 都是 null。必须带 `deviceHash`，这是 App 里随机设备号的 SHA-256，不是硬件序列号，也不是手机号。未登录时用自己的 API Key，以及登录失败、登录已经失效，走这一条。
- 带了 token 但校验失败：直接 401，不改记成匿名，也不把这条请求的正文存下来。
- 认证类失败（登录失效、没有权限）App 不附带 token，避免凭证已经坏了导致这条记录也被 401 丢掉。

同一账号（没有账号就用 deviceHash）、同一种 bug、同一个功能，每个 UTC 日最多留下 3 条。App 自己也会在同一台 Mac 上对同一种 bug 每天最多发送 3 次。业务失败（额度、限流、超时、网络等）App 不截流，服务端同一种最多留下 12 条，避免重试把库打满。单个进程每小时最多收 300 条。超出的请求返回 `{ "ok": true, "dropped": true }`，不再写入。

### 集合 `trial_error_events`

一条文档一个字段，没有嵌套原文：

| 字段 | 说明 |
|---|---|
| `occurredAt` | 客户端发生时间，ISO8601。离现在超过 7 天会改成服务端时间 |
| `receivedAt` | 服务端收到的时间，毫秒 |
| `surface` | 哪个功能失败，见下表 |
| `appVersion` | 例如 `0.4.0` |
| `appBuild` | 例如 `10` |
| `osVersion` | 例如 `15.1.0`。没有就 null |
| `path` | `trial` 体验额度，或 `own_key` 自己的 API Key。朗读没有自己的网络，记的是当时的翻译路径 |
| `userId` | 登录校验通过时的云开发 `sub`。匿名是 null。不是手机号 |
| `displayId` | 设置里的短号，例如 `00001`。匿名、或长得不像短号，就是 null |
| `deviceHash` | 64 位十六进制。匿名时用来把同一台 Mac 的记录放在一起 |
| `kind` | `business` 预期内（额度、限流、超时、权限、网络），或 `bug` 意外（解析、空数据、未知异常） |
| `category` | 分类，见下表。和 App 里 `ServiceErrorMessage` 的试错码、HTTP 状态对齐 |
| `httpStatus` | 有 HTTP 状态码时写下，否则 null |
| `summary` | 仅 `bug`。模块标签，几十个字符以内。业务失败这里是 null |

`surface`：`selection_translate` 划词翻译，`screenshot_ocr_translate` 截图和 OCR 翻译，`tts` 朗读，`term_explanation` 名词解释，`login` 登录和余额读取，`invite_redeem` 邀请码。

`category`：`network`，`timeout`，`quota`，`rate_limit`，`permission`，`config`，`length`，`unavailable`，`invite`，`quality`，`empty_input`，`selection`，`auth`，`ocr`，`parse`，`empty_output`，`invariant`，`unknown`。

用户取消截图、取消请求、没有选中文字，不记。

本地 `TRIAL_STORE=file` 时，记录追加在账本旁边的 `backend/data/error-events.jsonl`，这个文件不入库。`TRIAL_STORE=memory` 只留在内存里。正式环境 `TRIAL_STORE=cloudbase` 写入上面的集合。不需要新的环境变量，也不要把密钥写进仓库。

### 查看线上失败记录

在云开发控制台的文档型数据库中查看 `trial_error_events`。要更新线上服务，先按 [候选包构建说明](../bold-prototype/README.md) 核对现有基线与实际路由；不要部署历史 `backend/` 容器，也不要用历史 `stage` 覆盖线上函数。

## 体验扣费流水

体验翻译成功结算后，服务会往 `trial_usage_events` 写一条流水。流式和非流式都记，拿不到 usage 或结算失败就不记。这个集合只用来看每次实际扣了多少，App 不展示，也不存原文、译文或完整请求响应。

写流水失败会在服务日志里记一条 `trial usage event failed`，不影响翻译成功，也不影响已经完成的扣费。流水是尽力记录，不能拿它当作余额账本；余额还是看 `trial_accounts`。

| 字段 | 说明 |
|---|---|
| `userId` | 登录校验通过的腾讯云 uid，和账本文档 ID 一样，不是手机号 |
| `displayNo` | 账本里的用户序号，有才写 |
| `displayId` | 根据序号生成的短号，例如 `00001`，有序号才写 |
| `promptTokens` | 上游 usage 的输入 token 数 |
| `completionTokens` | 上游 usage 的输出 token 数 |
| `cacheHitTokens` | 输入里命中缓存的 token 数，上游没给就是 null |
| `extraTokens` | total_tokens 超出输入加输出的部分，没有就是 0 |
| `costMicroYuan` | 本次计算出的费用，微元（1 元 = 1,000,000 微元） |
| `chargedMicroYuan` | 实际扣费，余额不够时可能小于计算费用 |
| `costFen` / `chargedFen` | 对应的分展示值，实际扣费仍按微元 |
| `durationMs` | 从进入翻译处理到结算成功后准备写流水的耗时，毫秒，最小为 0 |
| `createdAt` | 服务端准备写流水的时间，Unix 毫秒 |

看记录：云开发控制台 → 数据库 → 文档型数据库 → 集合 `trial_usage_events`。按 `userId` 或短号 `displayId` 筛选某个用户，再按 `createdAt` 倒序看最近的扣费。对账时看 `chargedMicroYuan`；`costMicroYuan` 是计算费用，余额不够时两者不一样。

`npm run ensure-collection` 会一并准备这个集合。没提前跑也行，服务第一次写流水时会自己建；集合缺失时会重试一次。不要为了查流水改余额或手工补扣费。

本地 `TRIAL_STORE=file` 时，在 accounts 文件旁边追加 `usage-events.jsonl`，默认是 `backend/data/usage-events.jsonl`，不入库。需要换位置可以设置 `TRIAL_USAGE_EVENTS_FILE`。`TRIAL_STORE=memory` 只留内存，`TRIAL_STORE=cloudbase` 写云数据库。

## Yahao 怎么改邀请码和加名额

不用改代码，也不用发 App。

加名额（二选一，数字更大的那个生效）：

1. 云托管或云函数的环境变量 `TRIAL_INVITE_MAX_REDEEMS` 改成更大的整数，例如 `400`。改环境变量后让实例读到新值（云托管一般是更新服务配置）。这不是发一版代码。
2. 或者打开云开发控制台 → 数据库 → 集合 `trial_invite` → 文档 `config`，把 `maxRedeems` 改大，例如 `400`。这条马上生效，服务不用重启。不要把 `redeemedCount` 改小，否则会把已经领过的次数忘掉，又能多送钱。

换公开邀请码：设置 `TRIAL_INVITE_CODE`。不设置时就是 `translatehud-200`。这会替换官网公布的那条码。

加一条不公开的额外码：云开发控制台 → 数据库 → 文档型数据库 → 集合 `trial_invite` → 文档 `config` → 字段 `codes`（字符串数组）追加该码，大小写按批准的原文。不要把它写进 `TRIAL_INVITE_CODE`，不要写进官网、README 或仓库。不要改 `maxRedeems`，不要把 `redeemedCount` 改小。额外码和公开码共用这一份名额：任一码成功一次，`redeemedCount` 加 1，官网剩余次数就少 1；名额用尽后两条码都失败。

这条数据库改动和去掉「仅中国大陆手机号可兑换」不是一回事。本地 `src/trialService.js` 已允许邮箱和手机号兑换，同一账号仍只能成功一次，赠送仍是 ¥2。每日免费额度没有改。不要用本目录覆盖线上 `trial` 或 `trial-stream`。线上要去掉手机号限制时，先重新下载当前处理 `POST /v1/trial/redeem` 和 `POST /v1/trial/account` 的函数包，核对后再做最小修改：删掉 `trial_invite_phone_required` 拒绝，并让已登录账号的 `canRedeemInvite` 为 true。只改 `codes` 不会放开邮箱兑换。若线上包的邀请码逻辑与这里的 `src/invite.js` 不一致，先审查差异，不能假设 `codes` 已经生效。

## 官网怎么显示邀请码和剩余次数

官网下载页不用登录，页面打开后请求（把域名换成实际上线的体验服务，末尾不要重复 `/v1`）：

```text
GET https://你的服务域名/v1/trial/invite-status
```

这个地址允许网页跨域读取。返回例如：

```json
{
  "code": "translatehud-200",
  "remaining": 180,
  "maxRedeems": 200,
  "redeemedCount": 20,
  "exhausted": false
}
```

下载完成后展示：

- `输入邀请码：` + `code` + ` 新用户得2元使用额度`
- `剩余可兑换次数：` + `remaining`

默认就是「输入邀请码：translatehud-200 新用户得2元使用额度」。`remaining` 用接口里的数，不要写死。`exhausted` 为 true 时，次数已经用尽。响应里没有翻译密钥，也没有额外的内部邀请码。

## 登录状态与续期

账户、兑换和翻译使用同一认证规则。没有凭据返回 401。访问凭据被认证服务拒绝时返回 401 与 `trial_access_rejected`。身份查询超时、服务错误、限流和缺失用户标识都返回 503 与 `trial_auth_unavailable`。这些请求均不创建账号、不调用翻译、不扣款。

客户端把旧服务的 `trial_auth` 和新的访问拒绝当作续期信号。账户查询最多续期重读一次，兑换和付费翻译不自动重放。同一会话同时收到多次续期请求时共用一次刷新。只有用户主动退出或刷新接口明确拒绝本次刷新凭据才清除登录记录。不同环境或不同账号的响应不得覆盖已保存的会话。

## 问题反馈

设置 → 帮助 → 问题反馈。用户填写标题、描述，可以附上最多 4 张图片。不填写邮箱，服务也不会发邮件。必须先登录。未登录时 App 不让提交，服务返回 `feedback_login`，文案是「请先登录后再提交反馈。」反馈接口无法确认权限时返回 `feedback_auth`，客户端提示稍后重试并保留登录状态。

请求带上云开发 access token。服务校验通过后，在文档里写下云开发用户 ID（`accountId`，登录凭证里的 sub），`anonymous` 为 false。设置里「账号」显示的是短号 `displayId`，不是这串 ID。文档还会记下应用版本和本机生成的 `deviceId`。请求里如果出现邮箱字段，服务直接丢掉，不写入文档。

每个账号每个北京时间自然日（UTC+8）默认最多提交 10 次。环境变量 `FEEDBACK_DAILY_LIMIT` 可以改这个数（1 到 1000，空或无效则用 10）。次数记在账本文档上：`feedbackDay`（`YYYY-MM-DD`）和 `feedbackCount`。余额结算不会把这两个字段清掉。当天次数用尽返回 `feedback_daily_limit`，文案是「今日反馈次数已达上限。」反馈正文写失败时，这次占用的次数会退回。

接口是 `POST /v1/trial/feedback`，和体验额度用同一个服务地址。正式环境仍然是 `TRIAL_STORE=cloudbase`。本地 `TRIAL_STORE=file` 时，反馈写在账本旁边的 `feedback.json`，图片在同目录的 `feedback-files/`，次数写在账本 json 里。可选 `FEEDBACK_DATA_FILE` 单独指定反馈 json 的路径。

云数据库（文档型）集合名是 `trial_feedback`。和 `trial_accounts` 一样，第一次提交时服务会自己 `createCollection`。集合已经存在就跳过。不需要另外建索引。也可以提前执行：

```bash
cd backend
npm install
npm run ensure-collection
```

这行命令会同时准备 `trial_accounts`、`trial_invite`、`trial_feedback` 和 `trial_error_events`。

Yahao 在云开发控制台查看（环境 `translatehud-d4gl951eo8bef4702`，上海）：

1. 打开「文档型数据库」，进入集合 `trial_feedback`。
2. 每条文档有 `title`、`body`、`images`、`createdAt`、`appVersion`、`accountId`、`anonymous`、`deviceId`。
3. `images` 里每一项有 `fileId`（`cloud://` 开头的文件 ID）、`cloudPath` 和 `contentType`。
4. 打开「云存储」，按 `cloudPath` 找图片。路径都以 `feedback/` 开头。图片由服务端用管理端 SDK 上传，App 不直连存储。这个环境的云存储需要是开着的。

文档写失败时，已经传上去的图片会尽量删掉。数据库报错不会把驱动原文交给 App。App 显示：`提交没有成功，请稍后再试。`

## App 怎么连

1. 设置 → 体验登录。体验服务地址已经编进 App，不用填写。
2. 输入手机号 → 获取验证码 → 登录。登录后余额是 ¥0.00，不会自动送钱。
3. 还没领过的账号，登录状态下面有「邀请码」输入框和「领取 ¥2 体验额度」。输入邀请码并领取成功后，余额变成 ¥2.00。已经领过会提示已经领过。次数用尽会显示「邀请码次数用尽」。
4. 没填自己的 API Key 时，划词和截图翻译走这个服务。填了 Key，或者 Base URL 指向本机，就走原来的直接接口，不扣体验额度。

短信接口（App 直接调用，不需要密钥）：

- `POST https://{envId}.api.tcloudbasegateway.com/auth/v1/verification`
- `POST /auth/v1/verification/verify`
- 新用户 `POST /auth/v1/signup`，老用户 `POST /auth/v1/signin`
- 过期后续期 `POST /auth/v1/token`，`grant_type=refresh_token`

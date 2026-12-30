# 翻译质量反馈：独立生产接口

以下生产资源与验收记录的日期为 2026-11-17，环境为 `translatehud-d4gl951eo8bef4702`，上海。历史验收没有覆盖新版附图反馈。

## 快捷反馈的登录验证与放行范围

独立 receiver 新增可选的第二版请求，默认关闭。部署前核对实际线上函数版本、环境变量、网关原始请求体、私有集合权限、到期索引和清理定时器。保留前一份函数包和配置。只对照独立 receiver 的差异，不能覆盖线上翻译服务。

1. 保留第一版协议和总开关。新版手动反馈要求 `QUALITY_FEEDBACK_QUICK_ENABLED=true`。正式配置再明确设置 `QUALITY_FEEDBACK_QUICK_AUDIENCE=authenticated`，适用于所有通过 CloudBase 登录校验的账号。未登录用户可在本机预览，不能提交。
   - 能力查询与提交分别核验登录身份。每条记录和每个限额都按核验后的 UID 隔离。请求中的账号必须一致。任何人都不能依赖此前的权限查询替另一个用户提交。
   - 需要回到单账号验证时，移除 `QUALITY_FEEDBACK_QUICK_AUDIENCE` 并指定 `QUALITY_FEEDBACK_QUICK_OWNER_SHA256`。空值、星号、多个摘要或无效值均不授予全员权限。正式分发包不包含个人自动失败留样，手动反馈不读取该留样库。
   - 客户端仅在 capability 确认同一账号和快捷反馈可用后允许新版提交。能力核对不发送正文或图片。所有账号仍可使用第一版反馈，旧版漏译反馈在不附图也无说明时沿用原请求。
2. 第二版允许当次原文、译文或已有片段、账号与结果标识、入口、语言、版本、错误类别及状态码。漏译提醒沿用原模型候选和检查信息。补充说明最多 500 字。仅截图翻译允许一张压缩 JPEG，最长边 1600 像素、最多 150 KiB，含编码的完整请求仍限 256 KiB。图片与文字同一记录，沿用 30 天保留期。生产配置须与隐私说明和客户端预览一致。
3. 本机验收走 `release-gate.py native`，对照 6 份由客户端构造的合成反馈。获准部署后，另用受控账号和合成输入核实未确认无提交、取消附图后无图片、切换账号失效、旧协议兼容、完整回执、查重与限额。核对两集合权限、定时清理和无内容日志。用户的本机失败存档不能代替受控输入。
4. 先更新独立接收器并在原配置下复核单账号和旧协议，再切换为已登录账号模式。配置更新前核对全部环境变量，防止替换时遗漏原值。有异常先关闭新版开关，验证原请求可用、新请求被拒绝、旧客户端正常。必要时只恢复独立接收函数。保留清理函数和原有定时器，核实已有附图随反馈过期删除。

## 已启用的资源

| 资源 | 用途与当前配置 |
| --- | --- |
| `quality-feedback-receiver` | 独立 Event 函数，Nodejs18.15，256 MB，10 秒；`QUALITY_FEEDBACK_ENABLED=true`。源码保存于 `backend/functions/quality-feedback-receiver/`。 |
| `/v1/trial/quality-feedback` | POST，函数内部校验 CloudBase Bearer 身份；完整请求最多 256 KiB。 |
| `/v1/trial/quality-feedback/capability` | GET，须登录；返回账号绑定、大小限制、每小时 10 条和保留 30 天的配置。 |
| `trial_quality_feedback` | 管理员专用集合，保存当次原文、候选译文及诊断字段。 |
| `trial_quality_feedback_quota` | 管理员专用集合，事务中维护每账号滚动一小时提交次数。重复的同一快照不计次数。 |
| `quality-feedback-cleanup` | 独立私有 Event 函数，Nodejs18.15，256 MB，10 秒；`QUALITY_FEEDBACK_CLEANUP_ENABLED=true`，批量上限 100。源码保存于 `backend/functions/quality-feedback-cleanup/`。 |
| `quality-feedback-expiry-hourly-v1` | timer，`0 15 * * * * *`，每小时第 15 分钟执行。 |

两个集合均为 `ADMINONLY`，并有 `expiresAt` 索引。清理按服务器当前时间筛选，到事务内再次确认到期后删除整条记录，每次每集合最多 100 条。保留期限为 30 天，实际删除可受小时调度及积压影响。

`quality-feedback-sdk-check` 是 Grok 创建的临时验证函数，保持 `VERIFY_ENABLED=false`，且普通用户不可调用；不参与正式功能。

## 与原翻译后端的边界

本次没有部署、修改 `trial`、`trial-stream` 或原有三条翻译路由。仓库 `backend/src/cloudEntry.js`、`httpApp.js` 的新增入口仅供本机开发与离线测试；生产两条反馈路由指向独立 receiver。

不要通过旧 `backend/src` 打包覆盖线上翻译函数。原有 `backend/scripts/stage-blocked.js` 仍保留拦截，因为仓库旧翻译源码与线上每日免费额度实现不同。

独立函数目录保存的是本次从云端下载、核对并实际验收的源文件，不包含依赖目录或凭据。SDK 固定为 `@cloudbase/node-sdk` 3.10.0。重新部署时只选择这两个函数，先核对现有环境变量、路由、权限和 timer，部署后重新读回；不要把未列出的函数一起部署。

## 实际验收

- 用户自己的测试邮箱完成真实验证码登录，凭据仅在临时窗口内存中；没有写入仓库或证据文件。
- 普通用户对两个集合的 GET、POST、PATCH、DELETE 共 8 项操作全部返回 `DATABASE_PERMISSION_DENIED`。
- 未登录和无效令牌均被拒绝；真实 capability 返回保留 30 天、每小时 10 条。
- 合成原译文首次提交成功；重复提交回执完全一致。管理端复核数据库仅 1 条反馈、quota 仅 1 个事件，保留期恰为 30 天。
- 同结果标识改正文被拒绝（409），冒用账号被拒绝（403），非法结构被拒绝（400），超 256 KiB 被网关拒绝（413）。
- 每小时 10 条边界及并发争用由离线事务测试覆盖；未用真实账号提交 11 条验证生产限流边界。
- 实际 timer 在 18:31 执行，RequestId `c5e2494e-8d67-4e5b-8a95-9529c78a1378`：删除两条已到期合成记录，保留两条未到期记录。复核发现小时 timer 缺失后，19:06 补回并读回确认；不以一次触发替代持续任务配置。19:15 的小时 timer 也实际执行成功，RequestId `61272f33-423b-432d-83c5-a11198c9fabf`，未删除任何未到期记录。
- 两条未到期合成记录的手动删除因 MCP 确认超时未执行，保留为到期测试记录；没有改写到期时间或换工具绕过确认。合成反馈按正常 30 天期限保留，quota 按一小时过期。20:15 的持续 timer 已删除这条 quota 及真实提交验收产生的到期 quota（共 2 条），管理端查询确认均已不存在；30 天反馈记录继续保留。

以上真实反馈测试没有调用模型、扣减翻译余额或每日免费额度。

本机完整证据：`build/feedback-release-20261117/cloud-evidence/`；认证成功与接口断言为 `live-feedback.json`，timer 为 `cleanup-timer-verdict.json`。目录包含测试账号标识，不对外发布。

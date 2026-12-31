# MOSS 本机朗读接口

这个入口单独运行。它不挂载到翻译路由，不读写翻译账本、每日额度、兑换记录或反馈，不会预热、自动重试、缓存或记录待朗读内容。本次不部署。

## 本机联调

使用 Node.js 20 或更高版本。下列示例在项目根目录执行。

1. 用 `openssl rand -hex 32` 生成一次性的随机令牌。通过进程环境给本机服务和 Debug 客户端提供同一个 `TRANSLATEHUD_LOCAL_SPEECH_TOKEN`。限定 32–128 位字母、数字、下划线和连字符。不要写进源码、工程配置或共享的启动方案。
2. 只给朗读服务提供 `MOSS_API_KEY`。不要把它给客户端或复用作本机令牌。将密钥和本机令牌分别配置到相应进程后，独立启动 `node backend/speech/server.js`。它只监听 `127.0.0.1:18786`，缺少任一值就拒绝启动。不要向此地址发送真实用户登录凭据。
3. 打开设置或切换音色不发请求。用户点击试听后只发送固定示例。点击原文或译文旁的播放按钮只发送对应文字。配置真实上游密钥后，这些点击会触发 MOSS 计费。只做离线测试时使用下一节的模拟接口，不启动真实上游。
4. 结束时停止本地服务，清除进程环境中的令牌和密钥。本机令牌只供本机联调使用。常规服务工厂 `createSpeechServer()` 使用项目现有的 CloudBase 身份校验，不接受这种本机令牌。它不会自动启动或替换现有服务。

## 本地验证

```sh
node --test backend/test/mossSpeech.test.js
```

单元测试使用本机随机环回端口、合成音频和注入的身份校验及上游函数，无需任何真实密钥，不访问 MOSS 或 CloudBase。Swift 联调可在单独的 Node 进程中调用 `startLocalSpeechServer({ localToken, apiKey: 'fixture', fetchImpl })`，其中 `fetchImpl` 仅返回已知 PCM 测试数据构造的 `Response`，保留本机令牌校验。

## 接口约定

- 只接受 `POST /v1/audio/speech`、`Authorization: Bearer <token>` 和 `Content-Type: application/json`。请求只允许 `input`、`voice_id`、`model` 三项。单次最多 1,500 个 Unicode 码点，音色来自客户端的 `TranslateHUD/Resources/MOSSSpeechVoices.json`，仅支持 MOSS TTS 2.0 Flash 和 Pro 的 Preview 模型标识。客户端按语言自动选择。
- 服务按 [MOSS 单人语音生成接口](https://platform.moss.cn/docs/reference/speech) 固定请求原始 PCM 流并禁止重定向。只转发合成参数，不向 MOSS 转发用户认证、其他请求头、截图或上下文。返回 `audio/pcm`，`X-PCM-Sample-Rate: 48000`、`X-PCM-Channels: 2`、`X-PCM-Format: s16le`。采样率、声道和格式必须一致。字段缺失、冲突或不受支持时拒绝播放。官网说明从响应头读取音频参数，未列出头字段名。当前适配明确标注参数的 X-PCM、X-Audio 头及媒体类型参数，仍需用真实响应核对，不能用 Playground 导出的 WAV 文件代替接口验收。
- 60 秒内单用户最多提交 30 次，进程合计 60 次，单用户同时最多 2 次合成，进程最多 6 个在途请求。限流仅在当前进程生效。客户端断开就取消对应上游流。上游异常只给出简短错误码。已开始播放的流发生异常时中断连接，不在音频中写入错误文本。

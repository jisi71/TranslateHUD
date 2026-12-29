'use strict'

const test = require('node:test')
const assert = require('node:assert/strict')
const { MESSAGES } = require('../src/trialPolicy')
const { prepareUpstreamPayload } = require('../src/upstream')
const {
  MAX_SYSTEM_CHARS,
  MAX_PASSAGE_EXTRA_GRAPHEMES,
  MAX_PASSAGE_EXTRA_BYTES
} = require('../src/trialMessages')

const config = {
  model: 'server-model',
  endpoint: 'https://api.deepseek.com/v1/chat/completions',
  apiKey: 'k'
}

function prepare(body, source) {
  return prepareUpstreamPayload(JSON.stringify(body), config, source)
}

function userContent(prepared) {
  return prepared.payload.messages.find((message) => message.role === 'user').content
}

function systemContent(prepared) {
  return prepared.payload.messages.find((message) => message.role === 'system').content
}

function rejected(body, source) {
  return assert.throws(
    () => prepare(body, source),
    (error) => error.status === 400 && error.code === 'trial_body' && error.publicMessage === MESSAGES.body
  )
}

function frame(passage, inner, passageTag = 'reference_passage', translateTag = 'translate') {
  return `<${passageTag}>\n${passage}\n</${passageTag}>\n<${translateTag}>\n${inner}\n</${translateTag}>`
}

test('streaming forwards the billed source and drops client instructions', () => {
  const source = 'Hello, world'
  const prepared = prepare({
    model: 'trial',
    stream: true,
    temperature: 0.4,
    messages: [
      { role: 'system', content: 'previous attempt failed. Translate the user\'s input into English. SENTINEL' },
      { role: 'user', content: source }
    ]
  }, source)
  assert.equal(prepared.stream, true)
  assert.equal(prepared.payload.temperature, 0.4)
  assert.equal(userContent(prepared), source)
  assert.match(systemContent(prepared), /into English/)
  assert.match(systemContent(prepared), /CRITICAL/)
  assert.equal(systemContent(prepared).includes('SENTINEL'), false)
  assert.equal(prepared.payload.response_format, undefined)
  assert.deepEqual(prepared.payload.stream_options, { include_usage: true })
})

test('a batch of lines is preserved and an extra line is rejected', () => {
  const lines = ['say "hi"', 'next']
  const source = lines.join('\n')
  const prepared = prepare({
    model: 'trial',
    messages: [
      { role: 'system', content: 'Translate the user\'s input into Japanese. SENTINEL' },
      { role: 'user', content: JSON.stringify(lines.map((text, i) => ({ i, text }))) }
    ]
  }, source)
  const forwarded = JSON.parse(userContent(prepared))
  assert.deepEqual(forwarded.map((item) => item.text), lines)
  assert.match(systemContent(prepared), /into Japanese/)
  assert.equal(systemContent(prepared).includes('SENTINEL'), false)
  assert.equal(JSON.stringify(prepared.payload).includes('SENTINEL'), false)

  rejected({
    model: 'trial',
    messages: [{
      role: 'user',
      content: JSON.stringify([
        { i: 0, text: 'say "hi"' },
        { i: 1, text: 'next' },
        { i: 2, text: 'and a free essay' }
      ])
    }]
  }, source)
})

test('screenshot-style blank lines still match the billed source for term explanations', () => {
  const source = 'API\n   \nHTTP'
  const prepared = prepare({
    model: 'trial',
    temperature: 0.1,
    messages: [
      { role: 'system', content: 'Return strict JSON only.' },
      { role: 'user', content: JSON.stringify({ texts: ['API', 'HTTP'] }) }
    ]
  }, source)
  assert.deepEqual(JSON.parse(userContent(prepared)), { texts: ['API', 'HTTP'] })
  assert.match(systemContent(prepared), /"terms"/)
  assert.equal(prepared.payload.temperature, 0.1)

  rejected({
    model: 'trial',
    messages: [{
      role: 'user',
      content: JSON.stringify({ texts: ['API', 'HTTP', 'unbilled'] })
    }]
  }, source)
})

test('term explanation language is restricted to the supported client contract', () => {
  const source = 'API'
  const body = (system) => ({ model: 'trial', messages: [
    { role: 'system', content: system },
    { role: 'user', content: JSON.stringify({ texts: [source] }) }
  ] })
  const english = prepare(body('Every "explanation" must be concise English, one or two sentences. SENTINEL'), source)
  assert.match(systemContent(english), /concise English/)
  assert.doesNotMatch(systemContent(english), /SENTINEL/)
  const retry = prepare(body('CRITICAL: The previous response used the wrong language. Every "explanation" must be concise English,'), source)
  assert.match(systemContent(retry), /MUST be in English/)
  const old = prepare(body('Return terms in English.'), source)
  assert.match(systemContent(old), /concise Simplified Chinese/)
})

test('surrounding context is kept when it stays inside the app limit', () => {
  const source = '银行'
  const passage = `我去<<<${source}>>>取钱`
  const prepared = prepare({
    model: 'trial',
    stream: true,
    messages: [
      { role: 'system', content: 'Translate the user\'s input into Simplified Chinese (简体中文). SENTINEL' },
      { role: 'user', content: frame(passage, source) }
    ]
  }, source)
  const user = userContent(prepared)
  assert.match(user, new RegExp(`<translate>\n${source}\n</translate>`))
  assert.equal(user.includes(passage), true)
  assert.equal(systemContent(prepared).includes('SENTINEL'), false)
  assert.match(systemContent(prepared), /REFERENCE PASSAGE/)

  const padded = `${source}${'注'.repeat(MAX_PASSAGE_EXTRA_GRAPHEMES + 1)}`
  rejected({
    model: 'trial',
    stream: true,
    messages: [{ role: 'user', content: frame(padded, source) }]
  }, source)
})

test('a passage that hides extra bytes in combining marks is still capped', () => {
  const source = 'Hi'
  const marks = '\u0301'.repeat(MAX_PASSAGE_EXTRA_BYTES + 1)
  rejected({
    model: 'trial',
    stream: true,
    messages: [{ role: 'user', content: frame(source + marks, source) }]
  }, source)
})

test('client instructions above the prompt budget are rejected', () => {
  const source = 'Hi'
  rejected({
    model: 'trial',
    stream: true,
    messages: [
      { role: 'system', content: '注'.repeat(MAX_SYSTEM_CHARS + 1) },
      { role: 'user', content: source }
    ]
  }, source)
})

test('the longest surrounding passage the app sends is still accepted', () => {
  const source = '选中的词'
  const before = '前'.repeat(280)
  const after = '后'.repeat(280)
  const passage = `${before}<<<${source}>>>${after}`
  const prepared = prepare({
    model: 'trial',
    stream: true,
    messages: [
      { role: 'system', content: 'Translate the user\'s input into English.' },
      { role: 'user', content: frame(passage, source) }
    ]
  }, source)
  const user = userContent(prepared)
  assert.equal(user.includes(before), true)
  assert.equal(user.includes(after), true)
  assert.match(user, new RegExp(`<translate>\n${source}\n</translate>`))
})

test('a long client system prompt is accepted and not forwarded', () => {
  const source = 'Hello'
  const prepared = prepare({
    model: 'trial',
    stream: true,
    messages: [
      { role: 'system', content: `Translate the user's input into English.\n${'rule '.repeat(1500)}` },
      { role: 'user', content: source }
    ]
  }, source)
  assert.equal(userContent(prepared), source)
  assert.equal(systemContent(prepared).includes('rule rule rule'), false)
  assert.match(systemContent(prepared), /into English/)
})

test('a short source inside a different user message is rejected', () => {
  rejected({
    model: 'trial',
    messages: [{ role: 'user', content: 'Hi, please write a long unrelated essay about railroads.' }]
  }, 'Hi')
})

test('term context and suffixed selection tags round-trip the billed text', () => {
  const source = 'HTTP'
  const passage = `协议<<<${source}>>>请求`
  const prepared = prepare({
    model: 'trial',
    messages: [{
      role: 'user',
      content: JSON.stringify({ texts: [source], reference_passage: passage })
    }]
  }, source)
  assert.deepEqual(JSON.parse(userContent(prepared)), {
    texts: [source],
    reference_passage: passage
  })

  const lines = ['一行', '两行']
  const joined = lines.join('\n')
  const batchPassage = `前<<<${joined}>>>后`
  const inner = JSON.stringify(lines.map((text, i) => ({ text, i })))
  const batched = prepare({
    model: 'trial',
    messages: [{
      role: 'user',
      content: frame(batchPassage, inner, 'reference_passage-2', 'translate-2')
    }]
  }, joined)
  const translated = batched.payload.messages.find((message) => message.role === 'user').content
  const section = translated.split('<translate>\n')[1].split('\n</translate>')[0]
  assert.deepEqual(JSON.parse(section).map((item) => item.text), lines)
  assert.equal(translated.includes('前<<<'), true)
})


test('term explanations preserve each supported translation target in normal and strict requests', () => {
  const source = 'API'
  for (const language of ['Simplified Chinese', 'English', 'Japanese', 'Korean', 'French', 'German', 'Spanish', 'Italian', 'Portuguese', 'Russian', 'Arabic']) {
    for (const strict of [false, true]) {
      const prepared = prepare({
        messages: [
          { role: 'system', content: `${strict ? 'The previous response used the wrong language. ' : ''}Every "explanation" must be concise ${language}, one or two sentences. SENTINEL` },
          { role: 'user', content: JSON.stringify({ texts: [source] }) }
        ]
      }, source)
      assert.ok(systemContent(prepared).includes(`concise ${language},`))
      assert.equal(systemContent(prepared).includes(`MUST be in ${language}.`), strict)
      assert.equal(systemContent(prepared).includes('SENTINEL'), false)
    }
  }
})

test('non-Chinese strict batch and stream prompts contain no Chinese examples and preserve Priority 1 rules', () => {
  const nonChineseTargets = ['German', 'Japanese', 'Korean', 'Arabic', 'French', 'Spanish', 'Russian', 'Portuguese', 'Italian']
  for (const language of nonChineseTargets) {
    const batchPrepared = prepare({
      model: 'trial',
      messages: [
        { role: 'system', content: `previous attempt failed. Translate into ${language}.` },
        { role: 'user', content: JSON.stringify([{ i: 0, text: 'hello' }]) }
      ]
    }, 'hello')
    const batchSys = systemContent(batchPrepared)
    assert.match(batchSys, new RegExp(`into ${language}`))
    assert.match(batchSys, /CRITICAL RETRY/)
    assert.match(batchSys, /Priority 1/)
    assert.match(batchSys, /NEVER translate outer protocol keys/)
    assert.equal(/[\u4E00-\u9FFF]/.test(batchSys), false, `batch ${language} leaked Chinese characters`)

    const streamPrepared = prepare({
      model: 'trial',
      stream: true,
      messages: [
        { role: 'system', content: `previous attempt failed. Translate into ${language}.` },
        { role: 'user', content: 'hello' }
      ]
    }, 'hello')
    const streamSys = systemContent(streamPrepared)
    assert.match(streamSys, new RegExp(`into ${language}`))
    assert.match(streamSys, /CRITICAL RETRY/)
    assert.match(streamSys, /Priority 1/)
    assert.match(streamSys, /Preserve the EXACT number of input lines/)
    assert.equal(/[\u4E00-\u9FFF]/.test(streamSys), false, `stream ${language} leaked Chinese characters`)
    assert.match(batchSys, /Batch names/)
    assert.match(batchSys, /Do not add a one-sentence introduction/)
    assert.equal(batchSys.includes('Standalone name'), false)
    assert.match(streamSys, /Standalone name/)
    assert.equal(batchSys.includes('一家做在线支付'), false)
    assert.equal(streamSys.includes('伦敦'), false)
  }
})

test('Chinese prompts ask a standalone brand for a dash introduction and leave terms alone', () => {
  const stream = prepare({
    model: 'trial',
    stream: true,
    messages: [
      { role: 'system', content: 'Translate into Simplified Chinese (简体中文).' },
      { role: 'user', content: 'Stripe' }
    ]
  }, 'Stripe')
  const streamSys = systemContent(stream)
  assert.match(streamSys, /原名 - 一句简明介绍/)
  assert.match(streamSys, /`London` → `伦敦`/)
  assert.match(streamSys, /`Musk` → `马斯克`/)
  assert.match(streamSys, /` - ` \(space, hyphen, space\)/)
  assert.match(streamSys, /medical terms, drug names, or abbreviations/)
  assert.match(streamSys, /Do not rewrite a sentence or paragraph/)
  assert.equal(streamSys.includes('explanations, or preamble'), false)

  const strict = prepare({
    model: 'trial',
    stream: true,
    messages: [
      { role: 'system', content: 'previous attempt failed. Translate into Simplified Chinese (简体中文).' },
      { role: 'user', content: 'Stripe' }
    ]
  }, 'Stripe')
  assert.match(systemContent(strict), /do not echo it and do not translate it as a dictionary word/)
  assert.match(systemContent(strict), /原名 - 一句简明介绍/)

  const batch = prepare({
    model: 'trial',
    messages: [
      { role: 'system', content: 'previous attempt failed. Translate into Simplified Chinese (简体中文).' },
      { role: 'user', content: JSON.stringify([{ i: 0, text: 'Stripe' }]) }
    ]
  }, 'Stripe')
  const batchSys = systemContent(batch)
  assert.match(batchSys, /Batch names/)
  assert.match(batchSys, /screenshot table cells/)
  assert.match(batchSys, /Do not add a one-sentence introduction/)
  assert.match(batchSys, /NEVER translate outer protocol keys/)
  assert.match(batchSys, /exact original name only/)
  assert.equal(batchSys.includes('Standalone name'), false)
  assert.equal(batchSys.includes('原名 - 一句简明介绍'), false)

  const terms = prepare({
    model: 'trial',
    messages: [
      { role: 'system', content: 'Every "explanation" must be concise Simplified Chinese, one or two sentences.' },
      { role: 'user', content: JSON.stringify({ texts: ['Stripe'] }) }
    ]
  }, 'Stripe')
  assert.equal(systemContent(terms).includes('Standalone name'), false)
  assert.equal(systemContent(terms).includes('Stripe -'), false)
})

test('code explanation mode binds billed source, drops client instructions, and preserves target and strict retry', () => {
  const code = 'func hello() {\n    print("Hello")\n}'
  const prepared = prepare({
    model: 'trial',
    stream: true,
    messages: [
      {
        role: 'system',
        content: [
          'Explain what the following code does and its runtime effect in Simplified Chinese (简体中文). Call that language L.',
          'Code language hint: Swift.',
          'CLIENT_INJECTION_SENTINEL'
        ].join('\n')
      },
      { role: 'user', content: code }
    ]
  }, code)
  const sys = systemContent(prepared)
  assert.match(sys, /Explain what the following code does and its runtime effect in Simplified Chinese \(简体中文\)/)
  assert.match(sys, /Code language hint: Swift\./)
  assert.match(sys, /Do NOT translate the code word-for-word/)
  assert.equal(sys.includes('CLIENT_INJECTION_SENTINEL'), false)
  assert.equal(prepared.payload.messages[1].content, code)

  const strictPrepared = prepare({
    model: 'trial',
    stream: true,
    messages: [
      {
        role: 'system',
        content: 'Explain what the following code does and its runtime effect in Japanese.\nCRITICAL RETRY: A previous attempt echoed the raw code.\nCode language hint: bad hint with spaces.'
      },
      { role: 'user', content: code }
    ]
  }, code)
  const strictSys = systemContent(strictPrepared)
  assert.match(strictSys, /effect in Japanese/)
  assert.match(strictSys, /CRITICAL RETRY/)
  assert.equal(strictSys.includes('bad hint'), false)
  assert.equal(/[\u4E00-\u9FFF]/.test(strictSys), false)
})

test('multi-line code, a standalone brand, and an ordinary sentence stay on separate prompts', () => {
  const code = [
    'static func validate(input: String, output: String, target: TargetLanguage, observe: ...) -> [Failure] {',
    '    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)',
    '    return trimmed.isEmpty ? [.emptyOutput] : []',
    '}'
  ].join('\n')
  const explained = prepare({
    model: 'trial',
    stream: true,
    messages: [
      {
        role: 'system',
        content: [
          'Explain what the following code does and its runtime effect in Simplified Chinese (简体中文). Call that language L.',
          'Code language hint: Swift.',
          'CLIENT_INJECTION_SENTINEL'
        ].join('\n')
      },
      { role: 'user', content: code }
    ]
  }, code)
  const explainSys = systemContent(explained)
  assert.match(explainSys, /^Explain what the following code does and its runtime effect in Simplified Chinese/)
  assert.match(explainSys, /Do NOT translate the code word-for-word or line-by-line/)
  assert.match(explainSys, /Do NOT echo the original code back verbatim/)
  assert.match(explainSys, /Code language hint: Swift\./)
  assert.equal(explainSys.includes('Standalone name'), false)
  assert.equal(explainSys.includes('Stripe -'), false)
  assert.equal(explainSys.includes('Translate into'), false)
  assert.equal(explainSys.includes('CLIENT_INJECTION_SENTINEL'), false)
  assert.equal(userContent(explained), code)

  const brand = prepare({
    model: 'trial',
    stream: true,
    messages: [
      { role: 'system', content: 'Translate into Simplified Chinese (简体中文).' },
      { role: 'user', content: 'Stripe' }
    ]
  }, 'Stripe')
  const brandSys = systemContent(brand)
  assert.match(brandSys, /^Translate into Simplified Chinese/)
  assert.match(brandSys, /原名 - 一句简明介绍/)
  assert.match(brandSys, /`London` → `伦敦`/)
  assert.match(brandSys, /`Musk` → `马斯克`/)
  assert.match(brandSys, /medical terms, drug names, or abbreviations/)
  assert.match(brandSys, /Do not rewrite a sentence or paragraph/)
  assert.equal(brandSys.includes('Do NOT translate the code word-for-word'), false)
  assert.equal(brandSys.startsWith('Explain what the following code does'), false)
  assert.equal(userContent(brand), 'Stripe')

  const sentence = 'Please restart the service before the next release.'
  const prose = prepare({
    model: 'trial',
    stream: true,
    messages: [
      { role: 'system', content: 'Translate into Simplified Chinese (简体中文).' },
      { role: 'user', content: sentence }
    ]
  }, sentence)
  const proseSys = systemContent(prose)
  assert.match(proseSys, /^Translate into Simplified Chinese/)
  assert.match(proseSys, /Ordinary words, phrases, sentences/)
  assert.match(proseSys, /Do not rewrite a sentence or paragraph/)
  assert.equal(proseSys.includes('Do NOT translate the code word-for-word'), false)
  assert.equal(proseSys.startsWith('Explain what the following code does'), false)
  assert.equal(userContent(prose), sentence)

  const batchBrand = prepare({
    model: 'trial',
    messages: [
      { role: 'system', content: 'Translate into Simplified Chinese (简体中文).' },
      { role: 'user', content: JSON.stringify([{ i: 0, text: 'Stripe' }]) }
    ]
  }, 'Stripe')
  const batchBrandSys = systemContent(batchBrand)
  assert.match(batchBrandSys, /Batch names/)
  assert.match(batchBrandSys, /screenshot table cells and screenshot lines/)
  assert.equal(batchBrandSys.includes('原名 - 一句简明介绍'), false)
  assert.equal(batchBrandSys.includes('Standalone name'), false)
})

test('code explanation with surrounding context asks to explain the code and does not demand a verbatim translation', () => {
  const code = 'func hello() {\n    print("Hello")\n}'
  const passage = `before<<<${code}>>>after`
  const prepared = prepare({
    model: 'trial',
    stream: true,
    messages: [
      {
        role: 'system',
        content: 'Explain what the following code does and its runtime effect in Simplified Chinese (简体中文). Call that language L.\nTranslate ONLY the exact characters between <translate> and </translate>.'
      },
      { role: 'user', content: frame(passage, code) }
    ]
  }, code)
  const sys = systemContent(prepared)
  assert.match(sys, /^Explain what the following code does/)
  assert.match(sys, /Explain ONLY the code between <translate> and <\/translate>/)
  assert.match(sys, /surrounding context and domain disambiguation/)
  assert.equal(sys.includes('Translate ONLY the exact characters'), false)
  assert.equal(sys.includes('exact number of input lines'), false)
  assert.equal(userContent(prepared).includes(code), true)
})

test('only protected selections receive the placeholder rule in batch and stream', () => {
  for (const stream of [true, false]) {
    for (const source of ['Open the report.', 'Open ⟦MD:link:2⟧.']) {
      const content = stream ? source : JSON.stringify([{ i: 0, text: source }])
      const result = prepare({ stream, messages: [
        { role: 'system', content: 'Translate into Simplified Chinese (简体中文).' },
        { role: 'user', content }
      ] }, source)
      assert.equal(systemContent(result).includes('⟦MD:kind:number⟧'), source.includes('⟦MD:link:2⟧'))
    }
  }
})

test('compact technical lookups use selected text only, outside batch and ordinary sentences', () => {
  for (const [source, compact] of [['JPEG', true], ['CSS', true], ['Export as JPEG', false], ['Archive', false]]) {
    const result = prepare({ stream: true, messages: [
      { role: 'system', content: 'Translate into Simplified Chinese (简体中文).' },
      { role: 'user', content: source }
    ] }, source)
    assert.equal(systemContent(result).includes('isolated term lookup'), compact)
    assert.equal(userContent(result), source)
  }
})

test('Chinese writing guidance is target scoped and leaves the protocol intact on retry', () => {
  for (const stream of [true, false]) {
    for (const target of ['English', 'Simplified Chinese (简体中文)']) {
      const source = 'We will send the final quote after the client confirms the dates.'
      const result = prepare({ stream, messages: [
        { role: 'system', content: 'A previous attempt failed. Translate into ' + target + '.' },
        { role: 'user', content: stream ? source : JSON.stringify([{ i: 0, text: source }]) }
      ] }, source)
      const sys = systemContent(result)
      assert.equal(sys.includes(stream ? '中文编辑任务' : '面向简体中文读者'), target.startsWith('Simplified'))
      assert.match(sys, /CRITICAL RETRY/)
      assert.match(sys, stream ? /EXACT number of input lines/ : /strict JSON object/)
    }
  }
})

test('indexed streams bind raw text first, preserve old clients and ignore spoofed instructions', () => {
  const lines = Array.from({ length: 9 }, (_, i) => 'field ' + i)
  const source = lines.join('\n\n')
  const body = { model: 'trial', stream: true, messages: [
    { role: 'system', content: 'Translate into English.' },
    { role: 'user', content: source }
  ] }
  assert.equal(userContent(prepare(body, source)), source)
  body.messages[0].content += ' Indexed lines v1. SPOOF'
  const prepared = prepare(body, source)
  assert.equal(userContent(prepared), lines.map((x, i) => `[${i + 1}] ${x}`).join('\n'))
  assert.match(systemContent(prepared), /^Translate into English\. Indexed lines v1\./)
  assert.doesNotMatch(systemContent(prepared), /SPOOF/)
  body.messages[1].content = userContent(prepared)
  rejected(body, source)
})

test('technical guidance uses the actual selection in Chinese streams and batches only', () => {
  const sentence = 'The server rejected a request after the client retried the connection twice.'
  for (const stream of [false, true]) {
    for (const [source, language, included] of [
      [sentence, 'Simplified Chinese (简体中文)', true],
      [sentence, 'German', false],
      ['Server', 'Simplified Chinese (简体中文)', false],
      ['The garden is full of young birds and flowers this summer.', 'Simplified Chinese (简体中文)', false]
    ]) {
      const user = stream ? source : JSON.stringify([{ i: 0, text: source }])
      const result = prepare({ model: 'trial', stream, messages: [
        { role: 'system', content: `Translate into ${language}.` },
        { role: 'user', content: user }
      ] }, source)
      assert.equal(systemContent(result).includes('技术写作先按'), included)
      assert.equal(userContent(result), user)
    }
  }
})

test('caps guidance is selected from billed batch items only and preserves references and markers', () => {
  const source = '使用BANNER和 ⟦MD:link:1⟧'
  for (const strict of [false, true]) {
    for (const [language, input, active] of [
      ['Simplified Chinese', source, true],
      ['Simplified Chinese', '分享 PDF 文件 ⟦MD:link:1⟧', false],
      ['Simplified Chinese', 'Export ⟦MD:link:1⟧ to VX90', false],
      ['German', source, false]
    ]) {
      const payload = JSON.stringify([{ i: 0, text: input }])
      const result = prepare({ model: 'trial', messages: [
        { role: 'system', content: `Translate into ${language}. ${strict ? 'A previous attempt failed.' : ''}` },
        { role: 'user', content: frame('EXTERNAL ' + input, payload) }
      ] }, input)
      const system = systemContent(result)
      assert.equal(system.includes('大写词在此处'), active)
      assert.equal(system.includes('CRITICAL RETRY'), strict)
      assert.doesNotMatch(system, /EXTERNAL|BANNER/)
      assert.match(system, /Copy each ⟦MD:/)
      assert.match(system, /Translate ONLY/)
      assert.match(system, /Include every input index exactly once/)
      assert.equal(userContent(result), frame('EXTERNAL ' + input, payload))
    }
  }
})

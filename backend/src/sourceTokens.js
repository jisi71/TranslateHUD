'use strict'

let tokenizer

// The quota measures the source alone; chat wrappers and special framing are excluded.
function countSourceTokens(text, timing) {
  if (!tokenizer) {
    const start = timing?.now()
    try {
      const { Tokenizer } = require('@huggingface/tokenizers')
      const definition = require('./tokenizers/deepseek-v4/tokenizer.json')
      tokenizer = new Tokenizer(definition, {})
    } finally {
      timing?.addQuota('quota_tokenizer_init_ms', start)
    }
  }
  const start = timing?.now()
  try {
    return tokenizer.encode(String(text), { add_special_tokens: false }).ids.length
  } finally {
    timing?.addQuota('quota_token_encode_ms', start)
  }
}

module.exports = { countSourceTokens }

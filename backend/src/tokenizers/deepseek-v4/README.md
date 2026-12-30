# Source quota tokenizer

The quota uses the DeepSeek V4 tokenizer, applied to the source text alone with `add_special_tokens: false`. Prompt wrappers, surrounding context and generated output are excluded. This is a fixed product quota unit and does not change when provider prices or prompts change.

Official source: https://github.com/deepseek-ai/deepseek-recipe/tree/935817c66f5d6e64838f419692545f06787e485f/static/tokenizers/v4

- Repository revision: `935817c66f5d6e64838f419692545f06787e485f`
- tokenizer.json SHA-256: `97d2f31b020d18b5aee5c9b3d5b4efb10ea210f3fe3f7dffe3f1cd90542d6b19`
- Upstream provenance: UPSTREAM.md
- License: MIT, retained in LICENSE
- JavaScript runtime: @huggingface/tokenizers 0.2.0

Quota regression checks in backend/test/freeAllowance.test.js cover English, Chinese, mixed text, newlines, combining marks, emoji and long selections. The package parity tests also compare token counts against the previously deployed tokenizer. Any change to this file's model hash or dependency version requires a separate quota migration review.

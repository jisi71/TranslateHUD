'use strict'

// Single-request trial limit. Keep this identical to
// TranslateHUD/Trial/TrialSourceUnits.swift.
//
// The cap is 1000 units. A unit is:
// - one English word, or
// - one Chinese character, or
// - one Japanese kana, one Korean syllable, one other non-Latin letter, or one emoji.
//
// English word: one maximal run of Latin letters and decimal digits. An
// apostrophe or hyphen joins the run only when it sits between two of those
// characters. So "don't", "well-known", "COVID-19", "café", and "2024" are
// each 1. "3.14" and "1,000" are 2, because "." and "," are not joiners.
// "foo_bar" is 2. A leading or trailing hyphen is not part of the word.
// Internal joiners are U+0027 ', U+2019 ’, U+02BC ʼ, U+002D -, U+2010 ‐,
// U+2011 ‑, and U+00AD soft hyphen.
//
// Chinese: one Han character (Unicode Script=Han), including extensions, is 1.
// Japanese hiragana and katakana are 1 each (they are not English words).
// The prolonged-sound mark ー is a letter and counts as 1. Korean Hangul
// syllables and jamo are 1 each. Other letters (Cyrillic, Greek, Arabic,
// Hebrew, Thai, and so on) stay 1 per grapheme, the same as the old limit.
//
// Punctuation, whitespace, and symbols that are not emoji count as 0.
// An emoji grapheme (including a ZWJ sequence or a flag) counts as 1.
// A base letter plus a combining mark is one grapheme.
//
// Not counted:
// - the destination and title of a Markdown link or image, `[label](url)`
//   or `![alt](url)`. The visible label or alt text still counts.
// - bare http:// and https:// URLs, www. hostnames that contain another dot,
//   and angle-bracket autolinks such as <https://example.com>.
// - Markdown structure placeholders ⟦MD:kind:n⟧. Selection translation replaces
//   a whole link with one of these before the request, so the billed header
//   must not gain units from the placeholder.
//
// A URL glued directly onto a Latin word or digit (seehttps://…) is not
// treated as a URL. A URL after a Chinese character is. Only a URL, or only
// punctuation, has 0 units and is rejected as empty text.
//
// Grapheme breaks use Intl.Segmenter, the same breaks as Swift String
// characters. Script and letter classes use Unicode properties.

const OPEN = 0x27E6 // ⟦
const CLOSE = 0x27E7 // ⟧
const CONNECTORS = new Set([0x27, 0x2019, 0x02BC, 0x2D, 0x2010, 0x2011, 0xAD])
const PLACEHOLDER_KINDS = ['fence', 'icode', 'link', 'table', 'bound', 'pipe']

function codePoints(text) {
  const codes = []
  for (const ch of String(text ?? '')) codes.push(ch.codePointAt(0))
  return codes
}

function fromCodes(codes) {
  let out = ''
  for (let i = 0; i < codes.length; i += 8000) {
    out += String.fromCodePoint(...codes.slice(i, i + 8000))
  }
  return out
}

function isWhitespace(cp) {
  if (cp === 0x09 || cp === 0x0A || cp === 0x0B || cp === 0x0C || cp === 0x0D
    || cp === 0x20 || cp === 0x85 || cp === 0x2028 || cp === 0x2029) return true
  return /\p{Zs}/u.test(String.fromCodePoint(cp))
}

function isMarkOrFormat(cp) {
  return /\p{M}|\p{Cf}/u.test(String.fromCodePoint(cp))
}

function isDecimal(cp) {
  return /\p{Nd}/u.test(String.fromCodePoint(cp))
}

function isLatinLetter(cp) {
  const s = String.fromCodePoint(cp)
  return /\p{Script=Latin}/u.test(s) && /\p{L}/u.test(s)
}

function isCJKLetter(cp) {
  const s = String.fromCodePoint(cp)
  return /\p{Script=Han}|\p{Script=Hiragana}|\p{Script=Katakana}|\p{Script=Hangul}/u.test(s)
}

function isOtherLetter(cp) {
  const s = String.fromCodePoint(cp)
  return /\p{L}/u.test(s) && !/\p{Script=Latin}/u.test(s)
}

function startsWithIgnoreCase(codes, index, ascii) {
  if (index + ascii.length > codes.length) return false
  for (let i = 0; i < ascii.length; i += 1) {
    let cp = codes[index + i]
    if (cp >= 65 && cp <= 90) cp += 32
    if (cp !== ascii.charCodeAt(i)) return false
  }
  return true
}

function hasScheme(codes, index) {
  return startsWithIgnoreCase(codes, index, 'https://')
    || startsWithIgnoreCase(codes, index, 'http://')
}

function matchPlaceholder(codes, index) {
  if (codes[index] !== OPEN) return 0
  let j = index + 1
  if (!startsWithIgnoreCase(codes, j, 'md:')) return 0
  j += 3
  let kindLength = 0
  for (const kind of PLACEHOLDER_KINDS) {
    if (startsWithIgnoreCase(codes, j, kind) && codes[j + kind.length] === 0x3A) {
      kindLength = kind.length
      break
    }
  }
  if (!kindLength) return 0
  j += kindLength + 1
  if (j >= codes.length || codes[j] < 48 || codes[j] > 57) return 0
  while (j < codes.length && codes[j] >= 48 && codes[j] <= 57) j += 1
  if (codes[j] !== CLOSE) return 0
  return j + 1
}

function matchAutolink(codes, index) {
  if (codes[index] !== 0x3C || !hasScheme(codes, index + 1)) return 0
  let j = index + 1
  while (j < codes.length && codes[j] !== 0x3E && !isWhitespace(codes[j])) j += 1
  if (codes[j] !== 0x3E) return 0
  return j + 1
}

function matchLink(codes, index) {
  let j = index
  if (codes[j] === 0x21 && codes[j + 1] === 0x5B) j += 2
  else if (codes[j] === 0x5B) j += 1
  else return null
  const labelStart = j
  while (j < codes.length) {
    if (codes[j] === 0x5C && j + 1 < codes.length) {
      j += 2
      continue
    }
    if (codes[j] === 0x5D) break
    if (codes[j] === 0x0A || codes[j] === 0x0D) return null
    j += 1
  }
  if (j >= codes.length || codes[j] !== 0x5D) return null
  const label = codes.slice(labelStart, j)
  j += 1
  if (codes[j] !== 0x28) return null
  j += 1
  while (j < codes.length && codes[j] !== 0x29 && codes[j] !== 0x0A && codes[j] !== 0x0D) j += 1
  if (j >= codes.length || codes[j] !== 0x29) return null
  return { label, next: j + 1 }
}

function isURLStop(cp) {
  return isWhitespace(cp) || cp === 0x3C || cp === 0x3E || isCJKLetter(cp)
}

function matchBareURL(codes, index) {
  const scheme = hasScheme(codes, index)
  const www = startsWithIgnoreCase(codes, index, 'www.')
  if (!scheme && !www) return 0
  if (index > 0 && (isLatinLetter(codes[index - 1]) || isDecimal(codes[index - 1]))) return 0
  let j = index
  while (j < codes.length && !isURLStop(codes[j])) j += 1
  if (www) {
    let dot = false
    let letter = false
    for (let k = index + 4; k < j; k += 1) {
      if (codes[k] === 0x2E) dot = true
      if (isLatinLetter(codes[k])) letter = true
    }
    if (!dot || !letter) return 0
  }
  return j > index ? j : 0
}

function stripUncounted(text) {
  const codes = codePoints(text)
  const kept = []
  let i = 0
  while (i < codes.length) {
    const placeholder = matchPlaceholder(codes, i)
    if (placeholder) {
      i = placeholder
      continue
    }
    if (codes[i] === 0x5C && (codes[i + 1] === 0x5B || codes[i + 1] === 0x21)) {
      kept.push(codes[i], codes[i + 1])
      i += 2
      continue
    }
    const autolink = matchAutolink(codes, i)
    if (autolink) {
      i = autolink
      continue
    }
    const link = matchLink(codes, i)
    if (link) {
      kept.push(...link.label)
      i = link.next
      continue
    }
    kept.push(codes[i])
    i += 1
  }
  const out = []
  i = 0
  while (i < kept.length) {
    const url = matchBareURL(kept, i)
    if (url) {
      i = url
      continue
    }
    out.push(kept[i])
    i += 1
  }
  return fromCodes(out)
}

function graphemes(text) {
  if (typeof Intl !== 'undefined' && typeof Intl.Segmenter === 'function') {
    const parts = []
    for (const part of new Intl.Segmenter(undefined, { granularity: 'grapheme' }).segment(text)) {
      parts.push(part.segment)
    }
    return parts
  }
  return [...text]
}

function significantCodes(grapheme) {
  const codes = codePoints(grapheme)
  const significant = codes.filter((cp) => !isMarkOrFormat(cp))
  return significant.length ? significant : codes
}

function isWordCharGrapheme(grapheme) {
  const cp = significantCodes(grapheme)[0]
  return isDecimal(cp) || isLatinLetter(cp)
}

function isConnector(grapheme) {
  const codes = codePoints(grapheme)
  return codes.length === 1 && CONNECTORS.has(codes[0])
}

function isEmojiGrapheme(grapheme) {
  const codes = codePoints(grapheme)
  let emoji = false
  let presentation = false
  let variation = false
  let joiner = false
  let regional = false
  for (const cp of codes) {
    const s = String.fromCodePoint(cp)
    if (/\p{Emoji_Presentation}/u.test(s)) presentation = true
    if (/\p{Emoji}/u.test(s)) emoji = true
    if (cp === 0xFE0F) variation = true
    if (cp === 0x200D) joiner = true
    if (cp >= 0x1F1E6 && cp <= 0x1F1FF) regional = true
  }
  if (presentation || regional) return true
  return emoji && (variation || joiner)
}

function isStandalone(grapheme) {
  if (isConnector(grapheme)) return false
  for (const cp of significantCodes(grapheme)) {
    if (isCJKLetter(cp) || isOtherLetter(cp)) return true
  }
  return isEmojiGrapheme(grapheme)
}

function countUnits(text) {
  const parts = graphemes(text)
  let count = 0
  let i = 0
  while (i < parts.length) {
    if (isWordCharGrapheme(parts[i])) {
      i += 1
      while (i < parts.length) {
        if (isWordCharGrapheme(parts[i])) {
          i += 1
          continue
        }
        if (isConnector(parts[i]) && i + 1 < parts.length && isWordCharGrapheme(parts[i + 1])) {
          i += 2
          continue
        }
        break
      }
      count += 1
      continue
    }
    if (isStandalone(parts[i])) count += 1
    i += 1
  }
  return count
}

function sourceUnitCount(text) {
  return countUnits(stripUncounted(text))
}

module.exports = {
  sourceUnitCount,
  stripUncounted
}

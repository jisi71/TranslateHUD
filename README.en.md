# TranslateHUD

English | [简体中文](README.md)

> by [@jisi71](https://github.com/jisi71)

A macOS menu bar translation app. Select text, or capture a region of the screen, then press a shortcut to see the translation in a floating panel. TranslateHUD can stream the translation as it arrives, read the source or the translation aloud, and look up names and abbreviations on request.

[What's new in v0.4.15](docs/releases/v0.4.15.md) · [Website](https://translatehud.com/en/) · [中文官网](https://translatehud.com/) · [English walkthrough](https://translatehud.com/assets/intro-walkthrough-en.mp4) · [Website files](website/README.md)

For everyday use, install the Developer ID notarized build from the website or GitHub Releases, and follow [Install](#install) below.

Guides: [Translate a table on Mac and keep its rows and columns](https://translatehud.com/en/guides/table-translation/) · [Translate with your own API key or local Ollama](https://translatehud.com/en/guides/byok-ollama/)

## Preview

<img src="docs/screenshots/translation-panel.png" width="720" alt="TranslateHUD dark translation panel, with target language, pin, source, translation, copy, speak, and the API toolbar at the bottom" />

A current native-interface screenshot with sample text. At the top you can change the target language, pin the panel, or close it. The middle shows the source, translation status, and translation. The bottom shows the current API and model, opens Settings, expands context, or translates again.

<details>
<summary>Example error messages</summary>

These screenshots use simulated error responses to show how the prompts are laid out and what they suggest next. The meaning of a real error depends on what the provider returns.

<img src="docs/screenshots/quota-message.png" width="720" alt="Simulated allowance error, showing that the available allowance is insufficient and suggesting a check of balance and usage limits" />

<img src="docs/screenshots/permission-message.png" width="520" alt="Screen Recording permission prompt, showing the authorization path and the suggestion to reopen the app" />

</details>

## What's new in v0.4.15

The current notarized release is **v0.4.15** (build 25). Highlights from the [release notes](docs/releases/v0.4.15.md):

- Two-column captures follow reading order more closely. Table recognition handles faint rules, vertically merged cells and full-width footers more reliably.
- With your own DeepSeek API key, supported tables and multi-paragraph selections can show results as they arrive.
- Line breaks are preserved when paragraphs and numbered lists appear together. Inline code, ordinary words, brands and abbreviations are handled more accurately in context. Some long, multiline translations using the included service appear together after a completeness check.
- Feedback uses the text shown in the panel and preserves backslashes in paths and code. Anyone can open the preview. Sign in to submit and choose whether to include the screenshot.

## Features

- **Translate a selection.** Select text and press the shortcut. A panel appears with the source and a streamed translation. If nearby context is available (up to 120 characters on each side of the selection), it is sent as a reference to help with genre, domain, and ambiguous words. Only the selected text is translated. Screenshot translation does not attach this reference. If no context can be read, translation still runs as usual.
- **Translate a screen region.** Press the shortcut with nothing selected, or choose Translate Screen Area from the menu bar, then drag to capture the area you want to read. Your Mac recognizes the text, and only that text is sent to the translation service you are using. The screenshot stays on your Mac during translation. If you submit feedback, you can exclude the screenshot before sending. You can expand the original capture when you need it.
- **Tables.** Capture a table to keep its rows, columns, empty cells, and some merged cells. This does not mean every typographic detail or every merged cell is preserved. Wide tables can be scrolled sideways. If a word was recognized incorrectly, edit the source in the panel and translate again. You can also edit the translation directly.
- **Straighten text in a capture.** When TranslateHUD can determine a reliable angle, it straightens the captured region on your Mac before recognition. If the angle is uncertain, it uses the original capture.
- **QR codes.** If you capture just a QR code, recognition happens on your Mac. The source area stays empty, and the contents appear in the translation area. You can open a link or copy the result from the toolbar.
- **Term notes.** After a translation, you can open term notes to look up names, abbreviations, or domain terms next to the original sentence. Notes are requested only when you expand them. The current app explains up to five terms in Chinese.
- **Target languages.** The language menu at the top of the panel offers Simplified Chinese, English, Japanese, Korean, French, German, Spanish, Italian, Portuguese, Russian, and Arabic. The default is Simplified Chinese. When the source is primarily Chinese, TranslateHUD automatically translates into English.
- **Pin, copy, speak, and retry.** You can pin the panel, copy the translation, speak the source or the translation, translate again, or open Settings. A pinned selection panel stays open if you click another window.
- **One shortcut, or two.** Selection translation and screenshot translation share one global shortcut by default (Option + W). If text is selected in the frontmost app, TranslateHUD translates the selection; otherwise it starts a screen capture. You can assign each action its own shortcut in Settings.

## System requirements

- macOS 14.0 or later, on Apple silicon or Intel
- For your own key: an OpenAI-compatible LLM service (OpenAI, DeepSeek, Kimi, Zhipu, Tongyi, OpenRouter, local Ollama, or a custom endpoint)
- To build from source: Xcode 15 or later

## Install

Install the **Developer ID notarized** package. The current source and notarized version is **0.4.15** (build 25). The website download button points to the published notarized disk image.

1. Download the notarized [`TranslateHUD-0.4.15.dmg`](https://github.com/jisi71/TranslateHUD/releases/download/v0.4.15/TranslateHUD-0.4.15.dmg) from the website or GitHub Releases, open it, and drag `TranslateHUD.app` into Applications. Then open it from Applications. Gatekeeper should accept this package.
2. Open **System Settings → Privacy & Security → Accessibility** and allow TranslateHUD. This is required to read selected text in other apps. Without it, selection translation cannot run, and the shortcut asks you to turn it on.
3. Open **System Settings → Privacy & Security → Screen & System Audio Recording** and allow TranslateHUD to capture the region you select. If you still cannot take a screenshot after granting access, quit and reopen TranslateHUD.
4. Choose a translation service, as described in [Sign-in and allowance](#sign-in-and-allowance).

The zip in the same Release is for in-app updates, not for a first install.

After installation, notarized builds can update themselves. Choose **Check for Updates…** from the TranslateHUD menu bar icon. Notarized builds also check about once a day. Updates still use the zip; the app downloads and applies it for you. When a new version is available, that menu item becomes **Update** and shows an icon. Installing an update from the app does not require you to grant Accessibility or Screen Recording again.

If you already have a copy whose menu has no **Check for Updates…** item, install the current notarized DMG once by hand. After that, you can update from the app.

The same Release's zip should be left for automatic updates. Building with a local or ad-hoc signature is for developers only; see [Build from source](#build-from-source). Those signatures are not the same as the notarized build. Replacing a notarized copy in Applications with one of them may require you to grant Accessibility and Screen Recording again.

## Sign-in and allowance

- **Daily free allowance.** In **Settings → Account**, sign in with a phone or email verification code to use the daily free allowance. The allowance is measured in source tokens: up to 1,000 units per request and 3,000 source tokens per day, reset at midnight Beijing time. Term explanations also count toward the allowance. One Chinese character is one unit, and one English word is one unit. Punctuation and URLs, including the address inside a link, are not counted. Japanese, Korean, and other non-English text still count by character. You can check your remaining allowance in Account settings or in the menu at the bottom of the translation panel.
- **Invitation trial credit.** In the same place, a phone or email account can enter an invitation code and receive a one-time ¥2 credit. Each account can redeem successfully only once. Invitation codes and the number of remaining redemptions are listed on the [official website](https://translatehud.com). When trial credit is available, it is used first, and successful requests are billed against the credit according to the model's actual token usage. After the credit runs out, you can keep using any remaining daily free allowance for that day. The 1,000-unit per-request limit still applies. A saved API key is not subject to it.
- **Your own API key.** Choose a preset provider (the app fills in the base URL and a recommended model) or a custom OpenAI-compatible endpoint, enter your API key (stored in the macOS Keychain), and send a test translation. Limits and charges then follow the provider you chose. This does not use your TranslateHUD allowance. If no key has been saved, or you have cleared it, TranslateHUD does not read the Keychain at launch. After you save a key and allow access, later launches can read it back. Clearing the field deletes that Keychain item.
- **Local Ollama.** Connect to a model running on your Mac. Per-request limits depend on the local model and setup. Translations and term explanations run locally, and TranslateHUD does not charge for them.

When you translate with the current official client, TranslateHUD does not write source or translated text to usage ledgers or automatic failure diagnostic logs.

When the hosted service accepts an automatic quality retry for the same translation, only the first attempt counts toward usage. Manual retranslations count as new requests. See the [hosted service terms](https://translatehud.com/privacy/#hosted-terms).

Deployment details for the trial service are in [backend/README.md](backend/README.md). This repository does not contain real secrets.

## First use

1. **Grant permissions.** After launch, open the menu bar icon and choose **Check Permissions…**. In System Settings → Privacy & Security, allow TranslateHUD under Accessibility and Screen & System Audio Recording. These two items still need to be turned on by hand after Gatekeeper accepts the notarized package. If you are switching from an older ad-hoc install, you may need to grant them again.
2. **Try the app, or configure your own LLM.** If you do not have an API key yet, open **Settings → Account**, sign in with a phone or email code, and use the daily free allowance, or redeem invitation trial credit. If you already have an API key, choose a provider, enter the key, and send a test translation. See [Sign-in and allowance](#sign-in-and-allowance).
3. **Optional: change the shortcut.** In Settings, click the shortcut field and press the combination you want.
4. **Optional: download higher-quality system voices.** In Settings → Speech, open the system voice manager, click the `ⓘ` next to System Voices, and download an Enhanced or Premium voice. Return to TranslateHUD, refresh the voice list, and preview.

TranslateHUD only processes content when you trigger a translation.

## Typical use

| Task | What to do |
|---|---|
| Translate text on screen (capture) | Press Option + W in any app, drag a rectangle, and release. The panel appears in the center. |
| Translate selected text | Select the text, then press Option + W. The panel appears under the selection when it can. |
| Change the target language | Use the language menu at the top of the panel. The text is translated again immediately. |
| Pin the panel | Click the pin at the top. A pinned selection panel stays open if you click another window. |
| View context or the original capture | Use the context control at the bottom. Selection translation shows nearby text when it can be read; screenshot translation shows the original capture. |
| Close the panel | Click the close button or press Esc. An unpinned selection panel can also close when you click outside it. |

If the shortcut does nothing, choose **Check Permissions…** from the menu bar. Selection translation needs Accessibility; screenshots need Screen Recording. If another app uses the same shortcut, change it in Settings, or start a capture from **Translate Screen Area** in the menu.

## Build from source

```bash
# 1. One-time setup: create a local code-signing certificate
#    (so later rebuilds are not treated as a new app, which would drop granted permissions)
bash scripts/setup-signing.sh

# 2. Install xcodegen (one time)
brew install xcodegen

# 3. Generate the Xcode project
cd /path/to/TranslateHUD
xcodegen generate

# 4. Build, install a stable signed copy, and launch
./scripts/install-local.sh
```

`TranslateHUD.xcodeproj` is not checked in; it is generated by `xcodegen`. After you change `CLOUDBASE_ENV_ID` in `project.yml`, run `xcodegen generate` again, or just run `./scripts/install-local.sh` (it regenerates the project). If the YAML already points at a new environment but the project file is from an earlier generate, the built app still signs in to the old environment, and trial credit will not match.

You can also `open TranslateHUD.xcodeproj` and press ⌘R in Xcode. Make sure the project was regenerated after the environment ID was changed.

To make a local ad-hoc package (for your own development only):

```bash
bash scripts/build-release.sh
# Output: releases/TranslateHUD-<version>.zip
```

These local and ad-hoc signed builds are for development on your Mac. In-app updates stay off, and the install is left as it is. Their signatures are not the same as the notarized release. If you replace a notarized copy in Applications with one of them, you may need to grant Accessibility and Screen Recording again. The steps for shipping a notarized build are in [docs/updates.md](docs/updates.md).

Local preview of the website: `cd website && python3 -m http.server 8080`, then open <http://127.0.0.1:8080>. For GitHub Pages or Vercel, point the site root at `website/`, not `docs/`. Details are in [website/README.md](website/README.md).

## Project layout

```
TranslateHUD/
├── App/                # @main / AppDelegate / menu bar UI
├── Hotkey/             # KeyboardShortcuts registration + ModeRouter
├── Features/
│   ├── Screenshot/     # Screen capture, OCR, screenshot panel and flow
│   └── Selection/      # Selection reading, translation popover and flow
├── Translation/        # Provider config, OpenAI-compatible translator, settings, Keychain
├── Trial/              # Phone or email sign-in, trial allowance, hosted proxy vs your own key
├── Speech/             # Speech synthesis, voice choice, mixed Chinese and English
├── Settings/           # Settings view and window
├── Updates/            # Update checks. Only the Developer ID notarized build contacts the feed
├── Permissions/        # Permission prompts and links into System Settings
├── Shared/             # Shared panel, logging, toasts, window registry, diagnostics
└── Resources/          # Info.plist / Assets.xcassets
backend/                # Trial ledger and translation proxy; see backend/README.md
```

See the [workflow and release checklist](docs/产品流程与上线测试.md). Run `python3 -B scripts/test-groups.py daily` for product checks and bundled regressions. See the [test catalog](docs/测试分类与入口.md) for external screenshot suites and opt-in diagnostics.

Unit tests live in `TranslateHUDTests/` and cover routing, selection and context, translation quality, error classification and privacy, recovery and request limits, cancellation and timeouts, term notes, speech segmentation, and prompt sizing.

## Troubleshooting

- **The shortcut does nothing.** Choose **Check Permissions…** from the menu bar, or check Console.app with `subsystem == com.qi.TranslateHUD`.
- **Permissions are on but still fail.** In System Settings, remove the old TranslateHUD entry and add it again.
- **HTTP errors.** Settings → **Send Test Translation** shows the HTTP status and a suggested next step. The app does not display the raw provider response body, so private content is not shown there.
- **Insufficient balance or allowance.** A 402 prompt asks you to check the API account balance. A 429 is classified as rate limiting or insufficient quota when the provider's error code is known. Follow the prompt and check the provider's balance, quota, and usage limits.
- **Network and timeouts.** Follow the prompt to check the network, DNS, or proxy. Timeouts say whether the app was waiting for the request, received no new translated text for a stretch, or hit the overall time limit. For long source text or a slow model, shorten the source or switch models.
- **Want to clear all settings:**

  ```bash
  defaults delete com.qi.TranslateHUD
  security delete-generic-password -s com.qi.TranslateHUD -a translation.apiKey
  ```

## Dependencies

- [sindresorhus/KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts) — global shortcuts and a SwiftUI recorder (pulled in via SPM)
- [Sparkle](https://github.com/sparkle-project/Sparkle) 2.10.1 — update checks and installation for the notarized build (SPM). Locally signed builds do not enable this.

## License

[MIT](LICENSE) © 2026 [@jisi71](https://github.com/jisi71)

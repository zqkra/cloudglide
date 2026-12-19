<p align="left">
  <img src="assets/icon.svg" width="64" height="64" alt="Cloudglide">
</p>

# Cloudglide

A native macOS assistant for Apple Silicon that lets you control your Mac by voice or text using the AI subscriptions you already pay for. Built in Swift 6 and Metal with on-device speech recognition.

<p align="center">
  <img src="assets/screenshots/macbook-demo-overview.png" width="100%" alt="Cloudglide running on macOS">
</p>

## Installation

1. Download the Apple Silicon DMG from [the latest release](https://github.com/zqkra/cloudglide/releases/latest).
2. Open the disk image and drag **Cloudglide.app** into **Applications**. Starting with 0.6.0, you can also open the app on the disk image and choose **Install and Open**. To replace an older copy, quit it first, then drag the new app to Applications.
3. Launch Cloudglide from Applications and complete setup.
   - **Agent:** Use a detected subscription or choose **Configure manually** to connect an API key or local ACP agent.
   - **Permissions:** Grant Screen Recording, Accessibility, and Microphone access in System Settings.
   - **Voice:** Download **Cohere Transcribe 2 Nano** (default) or pick another supported local model. Voice models are downloaded on first run rather than bundled inside the DMG.

<p align="center">
  <img src="assets/screenshots/welcome-onboarding.png" width="49%" alt="Cloudglide Welcome Assistant">
  <img src="assets/screenshots/voice-models-menu.png" width="49%" alt="Cloudglide local voice models">
</p>

## Dock and updates

Cloudglide appears in the Dock while running. Click its icon to bring back the island. To leave only the menu bar icon, open **Settings → General → Hide Dock icon**. The menu bar also lets you restore it.

Starting with 0.6.0, Cloudglide checks GitHub Releases at launch and every six hours. Choose **Check for Updates…** in the Cloudglide menu or **Settings → General** for an immediate check. Turn on **Install updates automatically** in General to opt in. It waits for two idle minutes, a closed editor and no active session. Updates must match the release checksum, signing team, bundle identifier and version. A read-only installation may require a manual update.

## Connect an agent

Open **Settings → Agent** or choose **Configure manually** during setup.

### Subscriptions

Cloudglide uses your signed-in CLI. Credentials stay with that tool.

- **Claude** via Claude Code
- **ChatGPT** via Codex
- **OpenCode**, **Antigravity**, **Cursor** and **Devin** via ACP
- **Custom ACP** for another signed-in local agent

### API keys

- **OpenRouter**
- **OpenCode Go** with a subscription key
- **OpenAI API**
- **Claude API** from Anthropic
- **Gemini API** from Google

#### OpenRouter, Anthropic and Gemini

Open **Settings → Agent**, find your provider, paste its API key and choose **Connect**. After the access check, Cloudglide saves the key in macOS Keychain. Choose a model from that row to switch agents. **Remove** deletes that provider's saved key. Each connection uses its own Keychain entry.

These APIs can charge for use separately from a chat subscription. A successful key check does not guarantee access to every model. For a visual task, the selected provider receives a screenshot and context. OpenRouter may route the request to another model host.

#### OpenCode Go

Open **Settings → Agent → OpenCode Go** or **Configure manually** in setup. Paste the API key from the workspace with your [Go subscription](https://opencode.ai/docs/console/go/) and choose **Connect**. Cloudglide verifies access using the Go usage endpoint before saving the key in macOS Keychain. The check sends no screenshot. Choose a vision model from the menu or leave Kimi K3 selected. **Remove** deletes the saved key. Access and quotas depend on the workspace. Check its **Use balance** setting if you want to avoid charges beyond the included allowance.

The integration uses the Go chat endpoint, identifies Cloudglide and keeps a session identifier for each task. Screen-based requests send the selected display and context to the provider. Local commands can run without a model request.

### Custom OpenAI-compatible endpoint

In **Settings → Agent** or **Configure manually**, enter the server's API base URL and the ID of an installed vision model. For Ollama, use `http://localhost:11434/v1`; for LM Studio, the usual base URL is `http://localhost:1234/v1`. Leave the key empty for a server that does not require one. Choose **Use** to save and select the connection. Choose **Remove** before changing servers or replacing a key.

Cloudglide appends `/chat/completions`. The model must accept inline JPEG images and return JSON decisions. Saving does not contact the server or verify model support. Visual tasks send screenshots and context to the selected server, which may charge for use. Use HTTPS except on `localhost`, `127.0.0.1` or `::1`. Keep secrets out of the URL. The optional key is stored separately in Keychain and the saved connection never reads `OPENAI_API_KEY`. Speech recognition is unchanged.

For the CLI, `--provider custom-openai` uses the saved connection. The separate `--provider local-openai-compatible` uses `CLOUDGLIDE_OPENAI_BASE_URL`, `CLOUDGLIDE_MODEL` (default `llava`) and `OPENAI_API_KEY` if set. Unset that key for a keyless server. With either provider, `--model` overrides the model for that invocation.

Open the composer with `Command + Shift + J`, or right-click the floating island to open **Settings** (`Agent`, `General`, `Permissions`, `Memory`). The island can be dragged freely anywhere on screen and snaps magnetically to center.

<p align="center">
  <img src="assets/screenshots/island-settings-morph.png" width="100%" alt="Cloudglide floating island and settings">
</p>

## Controls & Shortcuts

| Action | Shortcut or Command |
|---|---|
| Talk | `Control + Space` or click the mic button |
| Type | `Command + Shift + J` or click the island |
| Stop or interrupt | Press `Escape`, move the mouse deliberately, or speak again |
| Turn off voice mode | `"stop listening"`, `"turn off"`, `"apágate"`, `"deja de escuchar"` |
| Find on page | `"find X on this page"`, `"busca la palabra X en esta página"` (native `⌘F`) |
| Smooth zoom | `"zoom in"`, `"zoom out"`, `"acerca"`, `"aleja"` (smooth scroll zoom at cursor) |
| Tabs & navigation | `"new tab"`, `"close tab"`, `"reload"`, `"go back"`, `"save"`, `"undo"`, `"copy"` |

Routine prompts sent to the active chat execute directly. Sensitive or destructive actions (such as deleting files, sending external mail, broadcasts, or payments) ask for confirmation first (`"yes"`, `"sí, dale"` to allow; `"no"`, `"cancel"` to stop).

## On-Device Speech Recognition

Speech recognition runs locally on Apple Silicon Metal through [CTranscribe 0.6.0](https://github.com/handy-computer/transcribe.cpp/releases/tag/v0.6.0). Audio is never uploaded to the cloud. Models are saved in `~/Library/Application Support/Cloudglide/Models/` and verified by SHA-256 on download.

| Model | Notes | Size | Languages |
|---|---|---|---|
| **Cohere Transcribe 2 Nano (Q8_0)** | Default | ~503 MB | 14 (auto-detect) |
| **NVIDIA Parakeet TDT v3 (Q5_K_M)** | Fastest | ~524 MB | 25 |
| **Whisper Large v3 Turbo (Q5_K_M)** | Broadest coverage | ~591 MB | 99+ |
| **Moonshine Streaming Small (Q8_0)** | Lightest | ~189 MB | English |

## Building From Source

Requires macOS 14+ on Apple Silicon and Swift 6.4 (Xcode 27 or its command line tools). SwiftPM fetches `CTranscribe 0.6.0` automatically.

```sh
./scripts/build-app.sh release
./scripts/build-dmg.sh 0.7.0
codesign --verify --deep --strict dist/Cloudglide.app
codesign --verify dist/Cloudglide-0.7.0-macos-arm64.dmg
```

For official distribution, set `CLOUDGLIDE_NOTARY_PROFILE` to an existing notarytool profile when building the DMG. Then run `./scripts/verify-release.sh 0.7.0`. This checks the checksum, bundle, Apple Silicon binary, Developer ID, secure timestamps, stapled ticket and Gatekeeper assessment. A local development build may fail these distribution checks.

Run the test suite and environment check with

```sh
swift run cloudglide-tests
.build/release/cloudglide doctor
```

CLI commands that send screen context (`run`, `demo`, `benchmark`) require `--share-screen`.

## Documentation

- [Architecture & Measurements](docs/ARCHITECTURE.md)
- [Changelog](CHANGELOG.md) lists published changes and work queued for the next release.
- [Release policy](docs/RELEASING.md) explains when to ship and how to [check a candidate](.github/ISSUE_TEMPLATE/release.md).

## License

MIT. See [LICENSE](LICENSE).

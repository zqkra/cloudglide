# Changelog

See the [release policy](docs/RELEASING.md) for the criteria for publishing a stable build.

## Unreleased

### Added

- Choose a custom OpenAI-compatible vision model in Settings → Agent or during setup. Enter a base URL and model ID, with an optional separate Keychain key. HTTP is limited to loopback addresses; use HTTPS for other servers.

### Fixed

- Keep the configured endpoint when using `--provider local-openai-compatible` with `--model`. An unavailable custom connection no longer falls back to a different provider.

## [0.7.0](https://github.com/zqkra/cloudglide/releases/tag/v0.7.0) · 2026-12-16

### Added

- Prepare the likely app or website while you are still speaking and start the final transcription after 200 ms of silence. Every action is still decided on the final transcript, so nothing is clicked, typed or opened on a guess. [#7](https://github.com/zqkra/cloudglide/pull/7)

### Fixed

- Download voice models in the background without slowing the app, and resume an interrupted download when the server supports it. [#5](https://github.com/zqkra/cloudglide/pull/5)
- Keep waiting on exports, renders, uploads and other long operations for up to five minutes per turn instead of ending with "Could not verify the task in this turn." If the operation is still running, say "continue" to keep checking. [#6](https://github.com/zqkra/cloudglide/pull/6)
- Glide the pointer all the way to its target and press only after it arrives. If the pointer cannot reach the target, the action fails instead of reporting success. [#9](https://github.com/zqkra/cloudglide/pull/9)
- Improve dragging files into web upload areas. Cloudglide holds the drag long enough for the page to accept it, can drop a file by its path without a Finder window and asks for confirmation when it recognizes a sensitive path or filename. [#8](https://github.com/zqkra/cloudglide/pull/8)
- Show "You’re up to date" instead of an error when checking for updates on a test build, and skip update feed entries Cloudglide does not recognize. [#10](https://github.com/zqkra/cloudglide/pull/10)
- Wait for the previous copy to finish shutting down before the next one takes over shortcuts and storage after a restart or update. [#2](https://github.com/zqkra/cloudglide/pull/2) [#3](https://github.com/zqkra/cloudglide/pull/3)
- Keep setup on the Permissions step when opening macOS settings. [#3](https://github.com/zqkra/cloudglide/pull/3)
- Stop the active OpenAI task when its saved API key is removed and distinguish API key, access and billing problems from rate limits. [#3](https://github.com/zqkra/cloudglide/pull/3)
- Cancel pending Codex and ACP connections on interruption and handle an agent disconnecting during startup. [#3](https://github.com/zqkra/cloudglide/pull/3)
- Switch a saved OpenCode Go selection of the retired `kimi-k2.6` or `kimi-k2.7-code` models to the default `kimi-k3`. [#3](https://github.com/zqkra/cloudglide/pull/3)

## [0.6.0](https://github.com/zqkra/cloudglide/releases/tag/v0.6.0) · 2026-12-15

### Added

- Install Cloudglide from the disk image and bring the island back from the Dock. The Dock icon can be hidden in General.
- Check GitHub for updates manually or enable automatic installation while the Mac is idle.
- Connect OpenRouter, OpenCode Go, Anthropic and Gemini with API keys. Agent settings group subscriptions above API connections.

### Known issue

- The old process can remain open after a restart or update. If two copies appear, quit Cloudglide, close any unresponsive Cloudglide process in Activity Monitor and reopen the copy in Applications.

## [0.4.0](https://github.com/zqkra/cloudglide/releases/tag/v0.4.0) · 2026-12-15

- Added guided setup, a choice of local speech models and native commands for search, zoom and tab navigation.

## [0.3.0](https://github.com/zqkra/cloudglide/releases/tag/v0.3.0) · 2026-12-15

- Added incremental desktop actions and annotations, subscription CLI detection and English and Spanish voice controls.

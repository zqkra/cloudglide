# Voice-to-action latency benchmark

Measures how long Cloudglide takes from the end (and the start) of a spoken command to the first
visible action, stage by stage, by replaying recorded utterances through the real pipeline instead
of the microphone.

## What is measured

The app records one trace per voice command when tracing is on. Each stage keeps its first
monotonic timestamp (`MonotonicClock`, milliseconds):

| Stage | Where |
| --- | --- |
| `audioSpeechStart`, `audioSpeechEnd` | Benchmark only: first and last voiced 10 ms frame of the recording (-20 dB of its loudest frame), timed as the replay delivers it |
| `speechOnset`, `speechDetected` | Voice detector: first frame of the utterance, and confirmation after about 120 ms of voiced frames |
| `firstPartial`, `prewarmStarted` | First preview transcript; first speculative preparation (app index or DNS lookup) |
| `voiceEnd`, `endpointCandidate`, `endpointDetected` | Last voiced frame; 200 ms silence (early transcription starts); 420/560 ms silence (utterance closed) |
| `transcriptFinal`, `routed` | Final transcript ready; local fast path or model chosen |
| `turnStarted`, `frameAcquired` | Turn engine accepted the instruction; decision frame in hand (after task bookkeeping) |
| `modelCallStarted`, `modelRequestSent`, `firstToken` | Engine called the provider; provider wrote the request; first streamed text (Codex app-server, Claude Code and ACP) |
| `actionDecided`, `modelResponseComplete` | First executable action parsed (streamed or from the full reply); complete decision |
| `actionStarted`, `inputDispatched` | Engine handed the action to the executor; first OS-visible effect (posted event, pointer glide start, app activation or URL open) |
| `pointerArrived`, `actionConfirmed`, `finished` | Pointer on target; first action reported success; command ended |

Attributes: `route` (`local`, `model`, `local-then-model`), `prewarm` (speculation verdict),
`earlyTranscript` (whether the 200 ms candidate was reused), `captureChunkMs` (input buffer size)
and `transcript`.

"First visible action" means `inputDispatched`, falling back to `actionStarted` for executors that
do not report it.

### Turning tracing on in the app

```sh
defaults write dev.cloudglide.desktop latencyTrace -bool true   # or launch with CLOUDGLIDE_LATENCY_TRACE=1
# relaunch Cloudglide, speak some commands, then:
tail -n 5 ~/Library/Logs/Cloudglide/latency-trace.jsonl
defaults delete dev.cloudglide.desktop latencyTrace
```

The file holds one JSON object per voice command, including the transcript. Tracing is off by
default. When it is off no trace object exists and every instrumentation point is a nil check.
When it is on, a mark costs a lock and a dictionary write. Records are written on a background
queue after the command ends.

## Corpus

`corpus.json` holds 20 commands, 10 Spanish and 10 English. Seven run on the no-model fast path
(new tab, reload, zoom, find in page). Thirteen need the model: open an app, open a site, click in
Calculator, type in TextEdit, drag a file into the drop fixture, and scroll. Each item can prepare
its scene first:

- `activate`: open and focus an app.
- `openURL`: open a URL, or a file path relative to the manifest, in the default browser.
- `openNewFile`: open an empty temporary text file in an app.
- `stageFile`: create a small file if it does not exist. It is removed afterwards.

Recordings live in `audio/<id>.wav` (gitignored). Any WAV works: 8/16/24/32-bit PCM or float, any
sample rate, mono or stereo.

```sh
swift build -c release
# Synthesize missing recordings with `say` (Paulina for Spanish, Samantha for English when installed):
.build/release/cloudglide latency-bench prepare-audio --corpus scripts/latency/corpus.json
# Or record your own voice (Terminal needs microphone access). It also prints the input buffer size:
.build/release/cloudglide latency-bench record --corpus scripts/latency/corpus.json --force
```

## Modes

`pipeline` is headless. It replays each recording in real time through the production
`AudioCaptureService`, voice detector, local recognizer (with the early endpoint transcription),
speculation controller and router. It stops at the route: there is no provider call and no input.
It runs on any Apple Silicon Mac with the voice model, including CI (see
`.github/workflows/latency-bench.yml`).

```sh
.build/release/cloudglide latency-bench pipeline --corpus scripts/latency/corpus.json --runs 3 --out /tmp/latency
```

`run` launches the full app with the replay in place of the microphone: the real view model,
detector, recognizer, speculation, router, turn engine, provider, screen capture and input
controller. It **performs every command** on the desktop. It uses a throwaway memory store and
skips onboarding and the updater.

```sh
.build/release/cloudglide latency-bench run --corpus scripts/latency/corpus.json --runs 3 --out /tmp/latency \
  [--chunk-ms 21.3] [--warmups 1] [--settle-ms 1500] [--timeout 45] [--only id,id] [--provider codex-subscription --model gpt-6.2-sol]
```

Both modes write `latency-<mode>-<time>.json` (every trace and attribute) and `.md` (p50/p95 per
stage and end to end, overall and split by route, plus a per-utterance table). Percentiles use the
nearest rank.

`--chunk-ms` sets the replay buffer size. Match the Mac's microphone tap (`record` prints it),
because audio waits up to one buffer before the detector sees it.

## Real-Mac run

1. Use a scratch clone in a directory named `cloudglide` (`build-app.sh` relies on that name), for
   example `~/capy-work/latency/cloudglide`, and build it: `swift build -c release`.
2. Make sure the process that launches the benchmark has Screen Recording and Accessibility
   access, the Cohere voice model is installed (`~/Library/Application Support/Cloudglide/Models`),
   and the provider is signed in (`codex login status`).
3. Prepare the audio (`prepare-audio`, or `record` for real voices).
4. Start the drop fixture is not needed: the drag items open `scripts/drag-drop/fixture.html` from
   disk.
5. Leave the desktop alone. The run opens Calculator, TextEdit, Chess, browser tabs and the drop
   fixture, clicks, types and scrolls. Run the `pipeline` mode first; it does not touch the desktop.
6. Run `run --runs 3`, then delete the scratch clone. Close the TextEdit documents and browser tabs
   the run opened; the staged files and temporary documents are deleted automatically.

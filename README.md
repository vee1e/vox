<div align="center">

# vox

**Fast, offline dictation for macOS.** Hold `Fn`, talk, and let go. Your words appear right where you were typing in a fraction of a second, with no internet connection, no account, and no cloud fees.

![vox overview](assets/hero.png)

</div>

## What it does

Most Mac dictation apps either send your voice to a server or pause noticeably after you stop talking. `vox` runs completely on your Mac and pastes your words almost the moment you release the key.

- **Pastes right away.** On an Apple Silicon Mac, typical speech turns into text in 24 milliseconds and pastes in 39 milliseconds total (faster than a human blink).
- **Private and offline.** Audio never leaves your Mac. Your dictation history is saved locally in a private file that only your user account can read.
- **Stays out of your way.** There is no settings window or dashboard. `vox` lives in your menu bar using 0% CPU while idle and shows a small black-and-white waveform pill only while you talk.
- **Smart clipboard handling.** Inside a text box, `vox` pastes the text and restores whatever was on your clipboard before. Outside a text box, it copies the transcript to your clipboard and flashes a quick checkmark instead of playing an error beep.
- **Automatic cleanup.** Toggle lowercase output, light punctuation, filler removal (`uh`, `um`), custom words for names and acronyms, and text replacements straight from the menu bar.

## Install

Requires an Apple Silicon Mac (M1 through M4) on macOS 14 or newer.

```bash
curl -fsSL https://raw.githubusercontent.com/vee1e/vox/main/scripts/install.sh | bash
```

The installer downloads `Vox.app` (`3.5 MB`) into `~/Applications/Vox.app`, pulls the offline speech models from Hugging Face into `~/.local/share/vox/models/` (`1.7 GB` total), creates `~/.config/vox/config.json` if missing, and starts `vox` at login. Approve Microphone when prompted and toggle **Vox** on when Accessibility opens.

## Controls

| Shortcut | Action |
| --- | --- |
| Hold `Fn` | Dictate, then release to transcribe and paste |
| Double-tap `Fn` | Lock hands-free recording; tap `Fn` again to finish |
| `Esc` | Cancel the current recording |
| `Option + Shift + V` | Paste the last dictation again |
| Menu bar icon | Copy any of the last 5 dictations, toggle cleanup options, check last speed, or reload config |

## Benchmarks

Measured on an Apple M4 Pro Mac across 429 real head-to-head dictations (319 with stock [Hex](https://github.com/anomalyco/hex) and 110 with `vox`, with custom vocabulary and live transcript enabled).

![vox benchmarks](assets/benchmarks.png)

### Live dictations (key release to paste)

| Workload | Stock Hex (Metal) `n=319` | Hex + Patched ANE `n=30` | `vox` `n=110` | vs Stock Hex |
| --- | ---: | ---: | ---: | ---: |
| All clips, speech-to-text median (p90) | 114 ms (260 ms) | 54 ms (120 ms) | **24 ms (59 ms)** | **4.8x faster** |
| All clips, total release to paste (p90) | 141 ms (322 ms) | 72 ms (138 ms) | **39 ms (91 ms)** | **3.6x faster** |
| Short clips (up to 4.4 s), infer / total | 96 ms / 118 ms | 33 ms / 53 ms | **21 ms / 36 ms** | **4.6x / 3.3x faster** |
| Fastest recorded live clip, infer / total | 37 ms / 58 ms | 19 ms / 32 ms | **0 ms (reused) / 23 ms** | **2.5x faster** |

### Offline benchmarks and footprint

| Metric | Stock Hex | Hex + Patched ANE | `vox` |
| --- | --- | --- | --- |
| 3.6 s audio clip (`turn-complete-en.wav`) | ~96 ms (live median) | 28 ms (over local HTTP) | **8 ms** (1.0 ms decoder) |
| 11.0 s audio clip (`jfk.wav`) | ~143 ms (live median) | 39 ms (over local HTTP) | **19.5 ms** (2.9 ms decoder) |
| 35 s audio clip (chunked ANE) | N/A | N/A | **64 ms** (8.1 ms decoder) |
| Mic start delay (AirPods default fallback) | ~90 ms | 0 ms (pinned built-in mic) | **0 ms** (pinned built-in mic) |
| Memory usage (footprint / RSS) | ~450+ MB | 378 MB (2 processes) | **8–17 MB footprint / ~75–104 MB RSS** (1 process) |
| Source size | 2,055 files | Hex + C++ server | **1 file (1,799 lines)** |

## How it works under the hood

`vox` is a single Objective-C++ file (`vox.mm`) that links Apple system frameworks and [`transcribe.cpp`](https://github.com/vee1e/transcribe.cpp/tree/vox-ane) directly, with no local web server, no Electron shell, and no third-party runtime dependencies. It runs quantized [Parakeet](https://huggingface.co/nvidia/parakeet-unified-en-0.6b) (`parakeet-unified-en-0.6b-Q8_0.gguf`) on the Apple Neural Engine (the dedicated AI chip on Apple Silicon Macs) via CoreML (using chunked ANE windows past 11.1 s so Metal is never initialized), paired with a `10.8 MiB` clean read-only `mmap` packed decoder cache (`fp16` embedding LUT + `int8` NEON LSTM/joint).

- **Active keepalive for the Neural Engine.** macOS puts the Neural Engine to sleep after 3 to 6 seconds of inactivity. Pressing `Fn` runs a 7 ms warmup on the short `T60` bucket (clips up to 4.4 s) and refreshes it every 1.8 seconds only while you keep speaking, switching to the `T144` bucket (up to 11.1 s) past 3.8 seconds. By the time you let go, the chip is already warm, and idle periods let it sleep normally.
- **Background audio cleanup.** On key release, `AudioQueueStop` flushes the final audio samples in about 4 ms and hands them straight to the recognizer. `AudioQueueDispose` runs afterward on a background queue, serialized against the next key press so rapid back-to-back dictations do not collide.
- **Single process at high priority.** Audio capture, `CGEventTap` (macOS keyboard event hook), and inference all run inside one process at `QOS_CLASS_USER_INTERACTIVE` (macOS highest user-facing priority). Removing local HTTP, JSON parsing, and base64 encoding saved roughly 30 ms per dictation.
- **macOS edge cases handled.** Filters out arrow and function keys that set the `SecondaryFn` flag, resets the keyboard hook on wake from sleep (`NSWorkspaceDidWakeNotification`), caps accidental locked recordings at 5 minutes, places the floating pill on whichever display holds your cursor, and puts a 15 ms timeout on macOS Accessibility lookups so a hung app cannot stall pasting.

## CLI flags

| Flag | Meaning |
| --- | --- |
| `vox --history [N]` | Print the last `N` dictations from `~/.local/share/vox/history.ndjson` |
| `vox --bench <16k-wav>` | Run 3 warm inference benchmarks with your active config |
| `vox --bench-cold <16k-wav>` | Run 3 cold-idle inference benchmarks (3 s sleep + ANE wake) |

## Files and configuration

- Config: `~/.config/vox/config.json` (see [`config.example.json`](config.example.json) for pinned microphone UID, custom vocabulary, replacements, sounds, and cleanup toggles)
- Models: `~/.local/share/vox/models/` (`parakeet-unified-en-0.6b-Q8_0.gguf` and `parakeet-unified-en-0.6b.ane/{T60,T144}.mlmodelc`)
- History: `~/.local/share/vox/history.ndjson` (owner-only mode `0600`, appended after paste)
- Logs: `~/Library/Logs/vox.log` (line-buffered per-dictation timing)

## Build from source

Requires an Apple Silicon Mac on macOS 14 or newer, Xcode Command Line Tools (`clang++`, `swift`), and `cmake`.

```bash
git clone https://github.com/vee1e/vox.git
cd vox
make deps     # clones vee1e/transcribe.cpp (vox-ane) and builds lib/*.a
make          # builds ~/Applications/Vox.app and ~/.local/bin/vox
make models   # downloads the GGUF and ANE bundles from Hugging Face
```

Hosted model files:
- GGUF weights (`698 MB`): [`handy-computer/parakeet-unified-en-0.6b-gguf`](https://huggingface.co/handy-computer/parakeet-unified-en-0.6b-gguf)
- CoreML Apple Neural Engine buckets (`1.0 GB`): [`veele/parakeet-unified-en-0.6b-ane`](https://huggingface.co/veele/parakeet-unified-en-0.6b-ane)

To rebuild the CoreML ANE buckets yourself from the GGUF instead of downloading them, run `scripts/build_parakeet_ane.py` from [`vee1e/transcribe.cpp`](https://github.com/vee1e/transcribe.cpp/tree/vox-ane).

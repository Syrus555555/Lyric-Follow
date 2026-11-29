# LyricFollow

A macOS app that listens to your worship audio, works out which lyric is being sung, and advances ProPresenter 7 slides automatically.

- Reads the active presentation's slide text from ProPresenter's network API
- **AI lyric recognition.** OpenAI's **Whisper** model runs locally on the Mac through [WhisperKit](https://github.com/argmaxinc/WhisperKit) on Core ML and the Neural Engine. Whisper handles sung vocals far better than ordinary dictation. Apple's built-in speech recognizer is available as a lighter fallback.
- Fuzzy-matches what it hears against the current slide and the next few slides, then triggers the right one
- Handles repeated slides (chorus twice in a row), follows you when the operator clicks a slide manually, and has a big **AUTO / PAUSED** switch so a human can take over at any moment

## Requirements

- macOS 13 Ventura or later. **Apple Silicon (M1 or newer) is strongly recommended for Whisper.** Intel Macs should use Base or Apple Speech.
- Xcode 15.3 or later (Swift 5.10+)
- Internet access for the first build (fetches WhisperKit) and the first Listen (downloads the Whisper model)
- ProPresenter 7.9 or later with networking turned on

## 1. Turn on ProPresenter's API

ProPresenter → **Settings → Network** → tick **Enable Network**. Note the **Port** it shows (ProPresenter picks it; don't assume 1025). If LyricFollow runs on the same Mac, the host is `127.0.0.1`. Otherwise use the IP address shown in that panel.

## 2. Build the app

```bash
cd LyricFollow
./build_app.sh
open build/LyricFollow.app
```

Drag `build/LyricFollow.app` into Applications if you like. The first time you press **Listen**, macOS asks for Microphone access (and Speech Recognition access if you use the Apple engine). The first Whisper start downloads the model you picked (150–630 MB), and the button shows "Loading AI…" while it does. Do this once before Sunday. After that it starts in a few seconds and works offline.

Prefer Xcode? Open `Package.swift` in Xcode to edit and debug. To test the microphone, run the bundled `.app` from the build script. A bare `swift run` binary has no Info.plist, so macOS won't grant it speech access.

## 3. Use it

1. Enter the ProPresenter host and port, then click **Connect**.
2. Choose the audio input. The best source is a **vocal-heavy feed from the sound desk** (a USB interface or an aux send). Pick the device, and the channel too if it has several. A room mic works, but recognition will be worse.
3. In ProPresenter, click the first slide of the song. LyricFollow loads that presentation's lyrics.
4. Press **Listen** (⌘L). The bottom panel shows what it's hearing, and each upcoming slide shows a match %.

### Choosing the AI engine

| Engine / model | Use when |
|---|---|
| **Whisper Small · English** (default) | Best balance for most churches on an M1 or newer |
| **Whisper Large v3 Turbo** | Best accuracy (fast songs, choirs, dense mixes). Needs an M1 Pro, M2 or newer for comfortable speed |
| **Whisper Base · English** | Older or base-model Macs, or when the Mac is also running ProPresenter outputs |
| **Whisper Small · multilingual** | Non-English worship. Set the Language picker |
| **Apple Speech** | Lightest option. OK for clearly sung, slower songs |

**Prime Whisper with upcoming lyrics** feeds the current and next slide to Whisper as a hint. It usually improves accuracy, but it can occasionally make Whisper "hear" a line before it's sung. It's off by default. Try it in rehearsal.

### Playlists and the next song

If the song is live from a ProPresenter **playlist**, LyricFollow reads the playlist and preloads the next song's lyrics. They appear under **Up next** at the bottom of the slide list. When you're on the last lyric slide and the band starts the next song, it brings that song up on the matching slide. Turn this off with **Start the next song in the playlist when it's sung**.

Slides reload by themselves every few seconds, so edits in ProPresenter show up without restarting. You can also press **Reload Slides** (⌘R). Song **arrangements** are followed exactly, including repeated choruses.

### Updates

LyricFollow checks for a new version every time it opens. When there is one, a blue bar appears. Click **Install & Restart**. You can also use **LyricFollow → Check for Updates…**.

### Recognition tips for a worship team

- **Large v3 Turbo** is now the default and is the most accurate. The **AI 0.6 s** readout under "Hearing" shows its speed. If it goes orange on your Mac, switch to **Small**.
- **Hint the AI** (on by default) gives Whisper the song title and the next few lines. This helps a lot with harmonies and four-part vocals.
- **Vocal focus filter** cuts bass and kick drum before the AI listens.
- Ad-libs like "come on church", "yeah" and "sing it" are ignored when matching, unless they're actually on the slide.

### Modes

- **Lead:** advances when the singer reaches the last few words of the current slide, so the next line is already up when they need it, like a good human operator. Set how many words early with the stepper.
- **Follow** (now the default): switches only once it hears several words *in a row* from the next slide (**Words in a row to switch**, default 3). Repeating a line or ad-libbing won't move it on.
- **Jump to a chorus/verse anywhere** (on by default): if the band goes to a part that isn't next, it jumps there. When the same chorus appears several times, it picks the nearest one ahead.

### Controls

| | |
|---|---|
| ⌘L | Start / stop listening |
| ⇧⌘A | Pause / resume auto-advance |
| ⌘→ / ⌘← | Next / previous slide |
| ⌘R | Reload slides from ProPresenter |
| Double-click a slide | Trigger it |

**Rehearse without singing:** type or paste lyrics into the box at the bottom and press Return. This drives the same matcher, so you can check a song's slides before Sunday.

## Tuning tips

- **Strictness** around 55–65% works well. If it skips ahead early, raise it. If it misses changes, lower it or switch to Lead mode.
- **Look ahead** is how many slides forward it searches. Keep it at 2–3 so a chorus that recurs later in the song can't pull it too far ahead.
- Build the song's **arrangement** in ProPresenter (verse, chorus, chorus, bridge…) so the slide order matches what's sung. LyricFollow searches forward from the live slide.
- If the band goes off-arrangement, click the right slide in ProPresenter (or double-click it here). LyricFollow picks up from there.
- Instrumental sections and talking won't advance anything, because nothing matches strongly enough.
- Apple's recognizer is built for speech, not singing. Fast songs, heavy reverb, or a loud band in the feed reduce accuracy. **Keep an operator watching** and use the AUTO/PAUSED switch.

## How it works

`ProPresenterClient.swift` polls `GET /v1/presentation/slide_index` and loads `GET /v1/presentation/active` when the live presentation changes. It triggers slides with `GET /v1/presentation/active/{index}/trigger`.

`WhisperListener.swift` keeps a rolling 16 kHz buffer. About once a second it transcribes the last 5 seconds with Whisper and stitches the overlapping windows into one word stream. It skips silent audio, so Whisper can't hallucinate lyrics during prayer or instrumentals.

`SpeechListener.swift` (Apple engine) captures audio with `AVAudioEngine`, selecting the input device and down-mixing to mono. It runs `SFSpeechRecognizer` in rolling ~35-second segments so it can keep going for a whole set. The current song's lines are passed as `contextualStrings` to bias recognition.

`LyricMatcher.swift` normalizes words and aligns the last ~6 heard words against each candidate slide using a fuzzy longest-common-subsequence. Fuzzy here means "sing"/"singing" match and one-letter misses are allowed. It then decides whether to advance.

## Files

```
Package.swift
build_app.sh                 # builds build/LyricFollow.app
Resources/Info.plist         # mic, speech and local-network permission strings
Sources/LyricFollow/
  LyricFollowApp.swift       # SwiftUI window, menus, shortcuts
  AppModel.swift             # state, polling, decision → trigger
  ProPresenterClient.swift   # ProPresenter REST API
  WhisperListener.swift      # Whisper AI engine (WhisperKit)
  SpeechListener.swift       # audio devices + Apple Speech engine
  LyricMatcher.swift         # text normalization + matching
```

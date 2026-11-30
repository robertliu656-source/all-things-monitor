# All Things Monitor (macOS)

A lightweight, open-source suite of native macOS menu bar speech monitors designed for blind and visually impaired users.

**Co-authors:** Robert Liu & Neon (Gemini Neon)  
**Contact:** robert.liu656@gmail.com  
**License:** MIT License  
**Platform:** macOS (Apple Silicon / Intel, native Swift, zero third-party dependencies)

Chinese documentation is available in [README_ZH.md](README_ZH.md).  
For the story behind this project, read [Introducing All Things Monitor](docs/ARTICLE.md).

---

## Why This Exists

Many blind and visually impaired people rely heavily on AI assistants (Antigravity / Gemini, ChatGPT, Grok) and YouTube every single day for work, coding, writing, and learning.

However, screen reader users face two constant frustrations:

1. **AI replies are not truly hands-free.** When you send a prompt to ChatGPT, Gemini/Antigravity, or Grok, you cannot tell the exact moment the model finishes or streams a new reply. You have to keep navigating back to the chat window, hunting for the latest message, and checking whether generation is still in progress. That breaks focus and wastes hours every week.
2. **Foreign-language YouTube captions are hard to follow in real time.** When listening to a video or podcast in a non-native language, you may understand most of the audio but want to hear the translated subtitle at a specific moment—or have rolling auto-captions spoken cleanly without constantly moving VoiceOver focus into the player DOM.

**All Things Monitor** solves both problems with four tiny, zero-dependency native macOS menu bar utilities. Each monitor runs quietly in the background, speaks new content using macOS built-in speech synthesis (`NSSpeechSynthesizer`), and stays completely out of the way of VoiceOver (`Control + Option` is never used).

---

## Included Monitors

### 1. Antigravity Monitor (`antigravity-monitor`)
- Watches your active Google Antigravity / Gemini conversation transcript locally on disk.
- Speaks new assistant replies automatically the moment they arrive, stripping Markdown syntax so speech sounds natural.
- Requires **no** macOS Accessibility permission.

### 2. ChatGPT Monitor (`chatgpt-monitor`)
- Monitors the currently open ChatGPT desktop app window via macOS Accessibility.
- Automatically speaks new assistant replies as soon as the text settles, handles new-chat title renames cleanly, ignores code-block Copy buttons so replies are not truncated, and prevents duplicate reading on replay.

### 3. Grok Monitor (`grok-monitor`)
- Monitors the currently open Grok Bot desktop app window via macOS Accessibility.
- Speaks the latest bot reply automatically once stable, skipping older history when you launch or switch conversations.

### 4. YouTube Monitor (`youtube-monitor`)
- Reads live YouTube captions directly from Chrome or the YouTube Chrome PWA via macOS Accessibility (`ytp-caption-window-container`).
- **Default mode (On-Demand Standby):** Silently caches recent captions without interrupting the video's original audio. Press the hotkey once to hear the current subtitle immediately, or double-press to hear the last few captions merged together for context.
- **Live-Follow Mode:** Toggle live-follow with one hotkey to stream rolling auto-captions or translated subtitles in real time with low latency.

---

## Unified Conflict-Free Hotkey Design

All four monitors share a consistent 2-modifier hotkey architecture designed specifically to avoid VoiceOver (`Control + Option`) and standard macOS shortcuts:

### Antigravity Monitor (`Control + Command`)
- `Control + Command + /`: Single press to pause or resume; double press within 0.45s to replay the latest reply.
- `Control + Command + M`: Mute or unmute.
- `Control + Command + C`: Copy the latest reply to the clipboard.
- `Control + Command + K`: Skip the current speech segment.

### YouTube Monitor (`Control + Command`)
- `Control + Command + .` (Period): Single press to read the current caption; double press to read recent context (2 to 3 merged captions).
- `Control + Command + ,` (Comma): Toggle Live-Follow mode on or off.
- `Control + Command + ;` (Semicolon): Copy the latest caption to the clipboard.
- `Control + Command + '` (Apostrophe): Stop current speech immediately.

### ChatGPT Monitor (`Control + Shift`)
- `Control + Shift + /`: Single press to pause or resume; double press to replay the latest reply.
- `Control + Shift + M`: Mute or unmute.
- `Control + Shift + C`: Copy the latest reply to the clipboard.
- `Control + Shift + K`: Skip the current speech segment.

### Grok Monitor (`Option + Command`)
- `Option + Command + /`: Single press to pause or resume; double press to replay the latest reply.
- `Option + Command + K`: Skip the current speech segment.

---

## Installation (macOS)

### Recommended: Build & Install Locally (No Gatekeeper Warnings)

Because these apps are open-source and do not carry a paid Apple Developer notarization certificate, compiling them locally on your Mac is the cleanest experience—it takes about 5 seconds and avoids macOS Gatekeeper quarantine prompts.

1. Make sure Xcode Command Line Tools are installed:
   ```bash
   xcode-select --install
   ```
2. Clone this repository and run the installer:
   ```bash
   git clone https://github.com/robertliu656-source/all-things-monitor.git
   cd all-things-monitor
   chmod +x install.sh
   ./install.sh all
   ```
   You can also install only the monitors you need, for example:
   ```bash
   ./install.sh chatgpt youtube
   ```
   To also configure automatic launch at login (macOS LaunchAgents), add `--autostart`:
   ```bash
   ./install.sh --autostart all
   ```
3. Launch the installed apps from `~/Applications/`.

### Alternative: Prebuilt Zip from GitHub Releases

Prebuilt `.app` bundles are attached to GitHub Releases. If macOS blocks an unsigned downloaded app, remove the quarantine attribute in Terminal before opening:

```bash
xattr -cr ~/Applications/"ChatGPT Monitor.app"
```
(Repeat for any other monitor app you downloaded.)

### Granting Accessibility Permission

- **Antigravity Monitor** needs no special permissions.
- **ChatGPT Monitor**, **Grok Monitor**, and **YouTube Monitor** read UI text via macOS Accessibility. On first launch, macOS will prompt you—enable the app in **System Settings -> Privacy & Security -> Accessibility**.

---

## Customizing Voice, Speed, and Behavior

On first launch, each monitor creates a plain-text configuration file at:

`~/Library/Application Support/OpenClose/<App Name>/config.txt`

Example `config.txt`:

```text
voice=system
wpm=260
volume=1.0
poll_seconds=0.4
settle_seconds=0.6
```

- `voice`: Use `system` to follow your macOS default speech voice, or set any installed macOS voice name (case-insensitive substring match), such as `Samantha`, `Alex`, `Daniel`, `Tingting`, or `Meijia`.
- `wpm`: Speech rate in words per minute. Default is `260`. Experienced screen reader users often prefer `450` to `750`.
- `volume`: `0.0` to `1.0`.
- After editing `config.txt`, quit and reopen the monitor from the menu bar for changes to take effect.

---

## Privacy and Security

- **100% local:** No network requests, no telemetry, no API keys, and no cloud services.
- **No content logging:** Logs stored in `~/Library/Logs/OpenClose/<App Name>/` record only status, timestamps, and character counts—never your chat messages or subtitles.
- **Memory-only processing:** Text is read in memory and handed directly to macOS `NSSpeechSynthesizer`.

---

## What About Windows?

This repository provides native macOS implementations, **but the exact same design pattern translates directly to Windows**:

1. **Reading text:** Replace macOS Accessibility (`AXUIElement`) with **Windows UI Automation (UIA)** (via C#, Python `uiautomation`, or AutoHotkey) to watch the ChatGPT/Grok desktop window or Chrome's `ytp-caption-window-container` accessibility node. For local log-based tools, watch the transcript file directly just like Antigravity Monitor.
2. **Diffing & settling:** Keep a tiny state tracker that waits for streaming text to settle (or flushes on punctuation/timeout for rolling captions) so you only speak newly generated text once.
3. **Speech output:** Replace `NSSpeechSynthesizer` with Windows SAPI, OneCore voices, or direct NVDA/JAWS speech controller DLLs (`nvdaControllerClient.dll`).
4. **Global hotkeys:** Use Windows `RegisterHotKey` with conflict-free modifiers that do not collide with NVDA (`Insert`/`CapsLock`) or JAWS.

If you port All Things Monitor to Windows, pull requests and links to community ports are warmly welcomed.

---

## Author & Feedback

Co-authored by **Robert Liu** (blind entrepreneur, corporate trainer, writer, and long-term investor based in Shenzhen) and **Neon (Gemini Neon)**.

Questions, suggestions, or accessibility feedback? Email **robert.liu656@gmail.com** or open a GitHub issue.

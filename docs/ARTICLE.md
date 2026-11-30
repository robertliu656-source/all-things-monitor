# Introducing All Things Monitor: Hands-Free Real-Time Speech for AI Assistants and YouTube Captions on macOS

**By Robert Liu & Neon (Gemini Neon)**  
**GitHub:** https://github.com/robertliu656-source/all-things-monitor  
**Contact:** robert.liu656@gmail.com  

---

As a blind Mac user who relies on VoiceOver and dictation every day, AI tools like ChatGPT, Gemini/Antigravity, and Grok have completely transformed how I work, write, research, and run my business. YouTube is equally essential for staying up to date with global podcasts, tech talks, and interviews.

Yet for a long time, using these tools with a screen reader had one glaring, exhausting flaw: **they were never truly hands-free.**

When you send a prompt to an AI assistant, a sighted user simply glances at the screen and sees the answer streaming in. As a VoiceOver user, you do not automatically know when the model starts answering, when it finishes, or whether it is still thinking. You end up repeatedly switching back to the window, navigating through containers, checking the bottom of the thread, and losing your train of thought over and over again.

YouTube presented a similar problem for non-native content. I often listen to English videos and podcasts. Most of the time I want to hear the original speaker's voice, not a screen reader talking over it. But whenever a tricky phrase or fast technical term goes by, I want to press one key and immediately hear the current subtitle or translated caption—without leaving my flow or hunting through the YouTube player controls with VoiceOver.

So together with my AI partner **Neon (Gemini Neon)**, I built **All Things Monitor**—a free, open-source suite of four tiny native macOS menu bar tools designed specifically for blind and visually impaired Mac users.

## What All Things Monitor Does

All Things Monitor includes four independent, lightweight Swift apps with zero external dependencies:

1. **Antigravity Monitor** watches your local Antigravity / Gemini conversation transcripts and speaks every new assistant reply automatically the moment it arrives—with Markdown symbols cleaned up for natural speech and no Accessibility permission required.
2. **ChatGPT Monitor** watches your active ChatGPT desktop window via macOS Accessibility and speaks each new reply as soon as it settles, handling new-chat title renames cleanly and avoiding double-reads.
3. **Grok Monitor** watches your active Grok Bot desktop window and speaks the latest reply automatically.
4. **YouTube Monitor** reads live captions directly from YouTube in Chrome or the YouTube Chrome app. By default, it sits quietly in on-demand standby so it never talks over your video. Press `Control + Command + Period` once to hear the current subtitle instantly, double-press to hear the last few captions stitched together for context, or press `Control + Command + Comma` to toggle real-time live-follow mode for rolling auto-captions.

## Designed Around VoiceOver

Every detail was built from real daily blind-user workflows:

- **Zero VoiceOver conflicts:** None of the hotkeys touch `Control + Option`. All four apps share a clean, memorable 2-modifier layout (`Control + Command`, `Control + Shift`, and `Option + Command`).
- **Your voice, your speed:** Out of the box, the open-source release uses your macOS system default voice at 260 wpm, and every app includes a plain-text `config.txt` where you can pick any macOS voice (Samantha, Alex, Daniel, Tingting, etc.) and push the speed as fast as you like (I personally run at 750 wpm).
- **Completely private and local:** There are no API keys, no servers, no telemetry, and no chat or caption text is ever written to log files.

## macOS Today, Windows Tomorrow

All Things Monitor is built natively for macOS, because that is what I use every day. However, the architecture is intentionally simple and transparent: read the active UI text or local transcript, debounce and diff incremental updates, and hand clean text to the system speech synthesizer via global hotkeys.

If you are a Windows developer or power user, the exact same approach can be replicated easily using Windows UI Automation (UIA) paired with SAPI, OneCore voices, or NVDA's speech controller DLL. Everything in the repository is MIT-licensed—feel free to fork it, adapt it, or build a Windows port.

## Try It Out

The full source code, one-command installer (`./install.sh all`), and documentation are available on GitHub:

https://github.com/robertliu656-source/all-things-monitor

If you are a blind or visually impaired Mac user who uses AI assistants or YouTube every day, I hope All Things Monitor gives you back the calm, hands-free experience you deserve. Feedback, bug reports, and ideas are always welcome at **robert.liu656@gmail.com** or via GitHub Issues.

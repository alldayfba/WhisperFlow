# WhisperFlow

Free, private voice-to-text for macOS. Tap a key, talk, tap again, and the text pastes wherever your cursor is. Speech recognition runs on your Mac with whisper.cpp (large-v3-turbo on Metal), so nothing you say leaves the machine.

Built as a free replacement for paid dictation apps.

## How it works

- Tap Left Option to start, talk, tap again to stop. The text pastes into whatever app has focus.
- Hold Left Option for a second while recording to pause or resume.
- A small pill at the bottom of the screen shows your words as you speak. 🎤 in the menu bar holds the controls.
- Filler words ("um", "uh", "you know") are cleaned out. Non-speech noise is dropped instead of pasted.
- **Teach Correction** in the menu fixes a word it keeps getting wrong (names, brands, jargon). It also learns from edits you make right after a paste.
- Every transcript is saved to a local SQLite history.
- It looks after itself. It starts at login, restarts if it ever crashes, follows you when you switch microphones or plug in headphones, and goes quiet when the lid is closed or the Mac sleeps. If it ever gets stuck, use **🔧 Fix It** in the menu.

## Install (step by step)

You need a Mac with an Apple chip (M1 or newer) on macOS 13 or later. It takes about 10 minutes.

**1. Open Terminal.** Press Cmd + Space, type `Terminal`, press Enter.

**2. Install Apple's developer tools.** Paste this and press Enter, then click Install in the pop-up. If it says they're already installed, skip ahead.

```bash
xcode-select --install
```

**3. Install Homebrew** (skip if you already have it). Paste this, press Enter, and follow what it prints. At the end it shows a "Next steps" block with two or three commands: run those too.

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
```

**4. Download and install WhisperFlow.** Paste all three lines and press Enter. It sets up the speech engine, builds the app on your Mac and starts it. If your Mac asks for your password or asks to allow access to your keychain, say yes (it is making a local signing certificate so permissions stick).

```bash
git clone https://github.com/alldayfba/WhisperFlow.git ~/WhisperFlow
cd ~/WhisperFlow
bash install.sh
```

**5. Turn on three permissions.** Open System Settings > Privacy & Security, then switch WhisperFlow on under each of these:

- Microphone
- Accessibility
- Input Monitoring

The 🎤 menu in the menu bar lists anything still missing. After switching them on, click 🎤 > 🔧 Fix It.

**6. Try it.** Click into any text box, tap Left Option, say something, tap Left Option again. The first time it downloads the speech model (about 900 MB), so give it a minute. After that it's instant.

Prefer Right Option as the key? In step 4 run `bash install.sh 61` instead.

Keep the `~/WhisperFlow` folder where it is. The app runs its engine from there, so if you move it, run `bash install.sh` again from the new spot.

## Privacy

- Speech is turned into text on your Mac. The app makes no network calls and has no analytics. The only downloads are the speech model on first use and the Python packages during install.
- Your transcripts are saved in a local history (`history.db`), and recordings longer than 30 seconds keep a backup audio file in `backups/`. Both sit in `~/Library/Application Support/WhisperFlow/`, readable only by your Mac user. `bash uninstall.sh --all` deletes them.
- The finished text stays on your clipboard after it pastes, like a normal copy.
- For about 10 seconds after a paste, the keys you type are passed to the engine so it can learn your fixes (this is why it needs Input Monitoring). They are never saved or logged. Only a learned word pair goes into your dictionary.
- Logs record events and lengths, never what you said.
- There is an optional `"cleanup_mode": "api"` setting that polishes text with Claude. It sends your transcript to Anthropic and needs your own API key. It's off unless you turn it on in `config.json`.

## Updating

```bash
cd ~/WhisperFlow && git pull && bash install.sh
```

Your permissions, dictionary and history carry over. The app is signed with a local certificate made on first install, so macOS keeps the permission toggles across rebuilds.

## Where things live

| What | Where |
|---|---|
| App | `/Applications/WhisperFlow.app` |
| Settings, dictionary, history, model, logs | `~/Library/Application Support/WhisperFlow/` |
| Startup agent | `~/Library/LaunchAgents/com.whisperflow.shell.plist` |
| Source | `app/` (Swift menu bar app: hotkey, mic, overlay, paste) and `engine/whisperflow/` (Python: transcription, cleanup, dictionary, history) |

## Troubleshooting

- Nothing pastes? Accessibility is almost always the reason. Turn it off and on again for WhisperFlow, then use 🔧 Fix It.
- Hotkey does nothing? Input Monitoring isn't granted yet.
- Pill shows but no text comes back? Look at `~/Library/Application Support/WhisperFlow/engine.log`. If the engine never got set up, run `bash engine/whisperflow/setup_venv.sh` and then `bash app/install.sh`.
- Logs: `tail -f ~/Library/Application\ Support/WhisperFlow/shell.log ~/Library/Application\ Support/WhisperFlow/engine.log`

## Uninstall

```bash
bash uninstall.sh          # removes the app and the startup agent
bash uninstall.sh --all    # also deletes your dictionary, history and the model
```

## Tests

```bash
engine/whisperflow/.venv-engine/bin/python -m unittest discover -s engine/whisperflow/tests
```

## License

MIT

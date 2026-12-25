# Blueski for Windows

Talk or type, and your PC does the work. This is the Windows version of [Blueski](../README.md), with the same features as the Mac app. It is written in Rust with a small WebView2 interface.

Hold **Alt+Space**, say what you want and let go. Tap it to open the drawer. Press **Esc twice** anywhere to stop everything.

## Build and install

You need Windows 10 (build 19041) or later, [Rust](https://rustup.rs), Python, and the Visual Studio Build Tools with "Desktop development with C++".

```powershell
.\windows\build.ps1 -Install
```

This puts Blueski in `%LOCALAPPDATA%\Programs\Blueski` and adds a Start menu shortcut. `-Uninstall` removes both. Without a switch it only builds, into `windows\dist`.

The first build downloads Google's MediaPipe files for hand, face and sound recognition (about 50 MB). Each one is pinned to a checksum. The speech model (148 MB) is a separate download inside the app.

The program isn't signed with a code-signing certificate, so Windows SmartScreen may warn about a copy you downloaded.

## What differs from the Mac

| Mac | Windows |
|---|---|
| Option+Space | Alt+Space, and you can change it |
| Apple Speech or local Whisper | Whisper on this PC, or Windows' online speech recognition |
| Apple Vision and Sound Analysis (303 sounds) | MediaPipe hand and face tracking, and YAMNet (521 sounds) |
| Accessibility API | UI Automation |
| Keychain | Windows Credential Manager |
| Menu bar panel | Tray icon panel |
| Requests from other AI apps (MCP) are allowed by default, one approval each | Off until you turn it on in Settings → Automation, then one approval each |
| Apple Intelligence as a brain | Not available. It exists only on Apple devices. Use a local server such as Ollama to stay on this PC |
| Importing keys from the older Bluesky app | Not needed. That app was never on Windows |

You can also pick a live model, such as `gemini-live-1` or `gpt-realtime-2.1`, as the brain for typed tasks.

Windows doesn't let an ordinary program control one that runs as administrator, or the sign-in and permission screens. Blueski can't either.

## Privacy

- Built-in commands, routines, camera tracking, sound triggers and Whisper speech stay on this PC.
- Tasks and questions send your words, the names of controls, visible text and, with Vision on, a picture of the current window to the brain you choose. Recognised passwords, keys and card numbers are blacked out first. It can miss some.
- Live voice sends microphone sound and pictures of the window to the service you pick, and only after you allow it.
- API keys are kept in Windows Credential Manager and are never sent to the interface.
- Settings are in `%LOCALAPPDATA%\Blueski`.

## From a terminal

```powershell
blueski.exe --doctor         # what is set up on this PC
blueski.exe --check-control  # start, and print whether input and pictures work
blueski.exe --demo           # start with the safe demo
blueski.exe --smoke-ui       # open and close each part of the interface, then quit
```

## Tests

```powershell
.\windows\build.ps1 -Check                                      # no window, account or microphone needed
cargo test --test desktop -- --ignored --test-threads=1         # moves the mouse for about 15 seconds
cargo test --test services -- --ignored                         # uses your Codex and Claude sign-ins
```

Run the last two inside `windows`.

## Releases

Pushing a `v*` tag builds a zip, checksums and a signed update file. Copies built with `BLUESKI_UPDATE_PUBLIC_KEY` check that file for updates. To make a key pair, put 32 random bytes in Base64 in `BLUESKI_UPDATE_PRIVKEY` and run `cargo run --example sign_manifest -- --public`.

MediaPipe and YAMNet are by Google and licensed under Apache-2.0. Whisper is by OpenAI and licensed under MIT.

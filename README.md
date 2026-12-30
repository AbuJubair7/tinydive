# TinyDive

A lightweight, voice-first macOS floating computer-use assistant built in native Swift (AppKit + SwiftUI) for Apple Silicon Macs (8 GB RAM friendly). No API keys, no local LLM/VLM, and no extra speech model downloads.

## Architecture

- **Face (`~/Applications/TinyDive.app`)**: Menu-bar-only floating logo orb (no Dock icon) anchored at top-center. On open or `Option + Space`, it listens automatically via `TinyDictate`, keeps dictated text off-screen, and displays replies in a tight white-on-black rounded pill that auto-hides after a few seconds (`4.5–8.5 s`).
- **Voice (`TinyDictate.app` + TinyASR)**: Reuses an existing `~/Applications/TinyDictate.app` install and its offline English (`en-ru-uk.tzf`) and Bengali (`bn.tzf`) models in `~/Library/Application Support/TinyDictate/models/`. `AVAudioEngine` RMS silence detection runs only while listening to auto-submit after you pause.
- **Brain (Antigravity `agy` CLI)**: Spawns `agy -p --output-format stream-json --no-server` on demand using your existing Antigravity login (0 MB idle RAM) with a scoped `permissions.allow` list (never `--dangerously-skip-permissions`).
- **Primary hands & eyes (`munim-computer-use`)**: Accessibility-first MCP backend (`~/.local/bin/munim-computer-use`, Apache-2.0) for element-ID clicking, background input, and `run_steps` batching.
- **Floating UI & fallback MCP (`tinydive-mcp`)**: Zero-dependency Swift stdio MCP server bundled inside `TinyDive.app/Contents/MacOS/tinydive-mcp` talking over a mode-`0600` Unix domain socket (`~/Library/Application Support/TinyDive/control.sock`) — zero open TCP/UDP ports.

## Features

- Upper-middle circular floating logo orb (idle / listening waveform / rotating working arc) — draggable, remembers position.
- Tight white-on-black rounded reply bubbles with AppKit `boundingRect` sizing (no clipping on multi-line replies) and automatic hide after a few seconds.
- Auto-listen on launch and `Option + Space` (customizable in Settings → Shortcut Recorder), with key-release guard and cancel retry.
- Voice language switcher: English / Bengali (reuses `TinyDictate` models).
- Start at Login toggle (off by default via `SMAppService.mainApp`).
- `tinydive-mcp` tools: `show_response`, `show_status`, `screenshot` (optional faint 100 px `grid: true` overlay), `accessibility_tree`, `click`, `double_click`, `right_click`, `type_text`, `press_key`, `scroll`, `open_app`, `run_applescript`, `clipboard_read`, `clipboard_write`, `wait`.

## Safety

- Timestamped action log at `~/Library/Logs/TinyDive.log` (auto-rotates at 5 MB).
- Kill switch: **Escape pressed twice** (`Esc ×2`), clicking the orb while working, or menu bar **Stop**.
- Mouse-takeover brake: pauses control if you move the pointer more than `25 px` from the last synthetic position.
- Refuses typing into `AXSecureTextField` password fields; blocks destructive/outward-facing AppleScript (`Mail`, `Messages`, `Keychain`, Trash/delete, `System Settings`, `sudo`).
- Pairs with `munim-computer-use`'s `policy.json` (recommended at `~/Library/Application Support/computer-use/policy.json`: block `Mail`, `Messages`, `Keychain Access`, `Passwords`, `evaluate`; `System Settings: read`).

## Build & Setup

### Prerequisites
- macOS 13+ on Apple Silicon (`arm64`) with Xcode Command Line Tools (`swiftc`)
- Antigravity CLI (`agy`) signed in locally
- `TinyDictate.app` installed in `~/Applications/` with English/Bengali models
- `munim-computer-use` arm64 binary installed at `~/.local/bin/munim-computer-use`

### Build & install TinyDive.app

```bash
./build.sh
# Builds TinyDive and tinydive-mcp into ~/Applications/TinyDive.app
open ~/Applications/TinyDive.app
```

To keep macOS permissions across rebuilds, pass a valid signing identity:

```bash
TINYDIVE_SIGN_IDENTITY="Your Signing Identity" ./build.sh
```

### Register MCP servers with Antigravity

```bash
agy mcp add tinydive "$HOME/Applications/TinyDive.app/Contents/MacOS/tinydive-mcp"
agy mcp add \
  --env COMPUTER_USE_SPEED=fastest \
  --env COMPUTER_USE_AGENT_CURSOR=1 \
  --env COMPUTER_USE_BROWSER=0 \
  munim-computer-use "$HOME/.local/bin/munim-computer-use"
```

### Permissions (System Settings → Privacy & Security)
- **Accessibility**: `TinyDive` (and your terminal / `munim-computer-use` host)
- **Input Monitoring**: `TinyDive` (for global `Esc ×2` while other apps are focused)
- **Screen Recording**: `TinyDive` (and `munim-computer-use` host, for screenshots/zoom)
- **Microphone**: `TinyDictate` and `TinyDive` (for hands-free silence auto-stop)
- **Automation**: Allow once when macOS asks for Notes, Safari, Chrome, Finder, or Music

## Verification flags

```bash
~/Applications/TinyDive.app/Contents/MacOS/TinyDive --selftest-safety
```

Verifies kill-switch `wait` interruption, post-kill action blocking, and the 25 px mouse-takeover brake.

## Notices & License

MIT © 2026 AbuJubair7 — see [LICENSE](LICENSE) and [NOTICE.md](NOTICE.md) for attributions (`munim-computer-use` Apache-2.0, Saydo MIT ideas adapted in Swift, and external `TinyDictate` reuse).

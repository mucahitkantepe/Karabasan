# Karabasan

A tiny macOS menu bar app that prevents your Mac from sleeping. One click to toggle.

Named after the **Karabasan** — the sleep paralysis demon from Turkic mythology.

## Usage

- **Click** the eye to keep your Mac awake until you turn it off; click again to let it sleep
- **Right-click** (or Control-click) for durations (30 minutes to 8 hours) and settings
- **Hover** the icon to see how long a session has left

| Icon | State |
|------|-------|
| Eye closed | Off: your Mac sleeps normally |
| Red eye | On: all sleep blocked, lid close included |

## Smart power

While on, Karabasan adapts to how the Mac is being used. Each rule can be switched off in the menu.

| Situation | What Karabasan does |
|-----------|---------------------|
| Unplugged | Low Power Mode (set on the battery profile, so macOS drops it as soon as you plug in) |
| Lid closed, no external display (in a bag) | Screen off and brightness to zero; brightness comes back when you open the lid |
| Lid closed, external display connected | Nothing special: works as a desktop, screen kept awake |
| Lid open | Screen kept awake |
| Battery reaches the Safety Stop level (10% by default), or the Mac overheats in a bag | Turns itself off and lets the Mac sleep, with a notification |

Everything Karabasan changes is put back when the session ends, even after a crash or restart.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/mucahitkantepe/Karabasan/main/install.sh | sh
```

Or download `Karabasan.zip` from [Releases](../../releases) manually.

### Build from Source

Requires Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/mucahitkantepe/Karabasan.git
cd Karabasan
./build.sh
open build/Karabasan.app
```

Builds a universal binary (Apple Silicon + Intel).

## Security

- **No network access** — zero outbound connections
- **No data collection**: only a session file (`~/.karabasan_state`) and its own preferences
- **Self-cleaning** — idle assertion is released when the app quits
- Uses `pmset disablesleep` and `pmset -b lowpowermode`; a session persists after quit (by design)
- Passwordless `sudo` is limited to those exact `pmset` commands (`/etc/sudoers.d/karabasan`); if the rule is missing, the menu offers **Grant Permission…**

## License

MIT

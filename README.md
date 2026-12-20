# DockX

A custom macOS dock: one identical dock bar on **every monitor**, window previews on hover, and a few
window-management extras. DockX is built on top of the open-source **DockDoor** project.

> ### Original source code
> DockX is a modified version of **DockDoor** by ejbills.
> **Original project: https://github.com/ejbills/DockDoor**
> Both are licensed under the **GNU GPL v3.0** (see [LICENSE](LICENSE)). DockDoor provides the window
> preview and window switcher engine; DockX adds the dock bar and the features listed below.
> DockX is not affiliated with or endorsed by the DockDoor author. "DockDoor Pro" is a separate paid product.

## What DockX adds on top of DockDoor

- **A dock bar on every monitor** – identical on all screens, built from your pinned apps plus running apps.
- **Hover previews** on the bar, using DockDoor's preview engine (needs Screen Recording for window images).
- **Drag and drop** apps from Finder / Applications / Launchpad onto the bar to pin them; drag pinned icons to reorder; right-click → *Keep in Dock* / *Remove from Dock*.
- **Windows never overlap the bar** – maximizing a window (e.g. double-click the title bar) stops just above the bar.
- **Dock size** – presets in the menu and a continuous slider in Settings → General → Dock Bar.
- **Move All Windows To…** – send every window to the monitor you choose (including the MacBook display).
- **Minimize / full screen** – a minimize button collapses the bar to a small handle; in full-screen spaces the bar starts minimized and the handle expands it.
- **Chromium profiles** – right-click Chrome / Edge / Brave → *Open Profile*; switches to the profile's window if open, otherwise opens it.
- **Hide the macOS Dock** with one menu toggle (restores your previous Dock settings when turned off).
- Cleaned-up menus: no update checks, no promotional links. DockDoor's automatic update checking is disabled.

## Install (pre-built app)

1. Download **`DockX-1.0.zip`** from the [Releases](../../releases) page. Optionally verify the checksum:
   `shasum -a 256 DockX-1.0.zip` and compare with `DockX-1.0.zip.sha256`.
2. Unzip it and move **DockX.app** to `/Applications`.
3. The app is **not notarized by Apple** (that needs a paid Apple developer account), so macOS will warn the first time:
   - Right-click **DockX.app → Open → Open**, **or**
   - run `xattr -dr com.apple.quarantine /Applications/DockX.app` in Terminal.
   - If macOS still refuses: *System Settings → Privacy & Security → Open Anyway*.
4. Grant two permissions in **System Settings → Privacy & Security** (DockX asks for them on first launch; if it
   is not listed, add it with the **+** button):
   - **Accessibility** – detect and move/resize windows.
   - **Screen & System Audio Recording** – draw the window images in previews.
5. **Quit and reopen DockX** (macOS only applies new permissions to a freshly started app).
6. Optional: turn on *Launch DockX at login* in Settings, and use **Hide macOS Dock** from the DockX menu-bar icon
   so you only see one dock.

> Managed / corporate Macs may block unnotarized apps or Screen Recording by policy. If previews show window names
> but no images, Screen Recording is not granted to the running app.

## Build from source

### Prerequisites

| Requirement | Notes |
|---|---|
| macOS on Apple Silicon or Intel | Developed and tested on macOS 26 (project deployment target: macOS 14.5). |
| **Xcode 27 or later** | Installed in `/Applications`. Tested with Xcode 27.3. Download from the Mac App Store or developer.apple.com. |
| Xcode selected and licensed | `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer` then `sudo xcodebuild -license accept`. |
| Internet access on the first build | Swift Package Manager downloads the dependencies, and a build step runs SwiftFormat (fetched into `BuildTools/.build`, a few hundred MB). The build step **reformats the source files** in place. |
| A code-signing option | See below. No paid Apple account is required. |

Dependencies resolved automatically: Sparkle, Defaults, LaunchAtLogin-Modern, ConfettiSwiftUI, SmoothGradient,
mediaremote-adapter, swift-syntax.

### Steps

```bash
git clone <this repository>
cd <repository folder>
```

**Option A – quickest (ad-hoc signature).** macOS treats every rebuild as a new app, so you must re-grant
Accessibility and Screen Recording after each build:

```bash
./scripts/build.sh --adhoc
```

**Option B – stable signature (recommended if you rebuild).** Create a local self-signed identity once, then sign with it.
Permissions then survive rebuilds. This uses a separate keychain (`~/Library/Keychains/dockx-signing.keychain-db`) and
stores its random password in `~/.dockx-signing-pw` (readable only by you); your login keychain is not touched.

```bash
./scripts/create-signing-identity.sh      # prints a 40-character identity hash
./scripts/build.sh --identity <that hash>
```

The app is written to `build/Build/Products/Release/DockX.app`. Install and run it:

```bash
ditto build/Build/Products/Release/DockX.app /Applications/DockX.app
open /Applications/DockX.app
```

Then grant the two permissions as described in *Install*, and restart the app.

To create a zip like the one on the Releases page: `./scripts/package.sh` (output in `dist/`).

### Troubleshooting

- **`xcodebuild requires Xcode`** – Xcode is not installed or `xcode-select` still points at the Command Line Tools.
- **App crashes immediately with "Library not loaded … Sparkle"** – the build was made with the hardened runtime; use `scripts/build.sh`, which turns it off.
- **`errSecInternalComponent` while signing** – the keychain is locked or its password changed; rerun `scripts/create-signing-identity.sh`.
- **Previews show names but no images** – Screen Recording is not granted to the *running* build; grant it and restart DockX.
- **Two docks on one screen** – the macOS Dock is still visible; use *Hide macOS Dock* in the DockX menu.

## Known limitations

- Not notarized; there is no auto-update. Update by installing a newer build.
- Chromium profile switching identifies windows by their title; if a title does not carry the profile name, DockX opens a new window of that profile instead.
- Windows on other Spaces cannot be moved or listed by macOS apps.
- Dock position is a single row at the bottom edge (no left/right placement or folders/stacks yet).

## License and credits

GNU GPL v3.0 – see [LICENSE](LICENSE). This is a derivative of
[DockDoor](https://github.com/ejbills/DockDoor) © 2024 ejbills and contributors. If you distribute DockX
(including the pre-built app), you must also make this source available under the same license.

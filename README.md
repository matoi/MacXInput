# MacXInput

Low-latency macOS userspace USB X-Input (XUSB) bridge written in Swift.

> [!NOTE]
> **Output Modes:**
> 1. **Keyboard Mode (`CGEvent`)** — Translates X-Input buttons into macOS keyboard events. Suited for **leverless controllers and fighting sticks** on native macOS apps and Wine/CrossOver. (For titles like *Street Fighter 6* where menu keys are hardcoded separately from battle keys, use a regular keyboard/mouse for menus.)
> 2. **Wine / CrossOver XInput Mode (Shared Memory + `xinput1_4.dll`)** — Writes full `XINPUT_STATE` (all buttons, analog sticks, and analog triggers for up to 4 players) into a lock-free seqlock shared memory file (`/tmp/macxinput.shm`) read directly by a lightweight Windows DLL inside any Wine prefix (`WINEPREFIX`, including CrossOver bottles, Whisky, Kegworks/Wineskin, and Homebrew Wine). Games see a **native Xbox controller** (including menus and analog axes) with near-zero overhead.
>
> *System-wide macOS virtual gamepad output (`IOHIDUserDevice`) is not currently implemented.*

## Features

- **Zero external Swift dependencies**: Uses only Apple's `IOKit`, `IOUSBHost`, `CoreGraphics`, `GameController`, and `AppKit` frameworks.
- **Auto-detects generic X-Input controllers**: Matches standard USB XUSB interfaces (`0xFF / 0x5D / 0x01`) without hardcoding VID/PID lists, with automatic left-stick-to-D-pad fallback and Player 1 LED init.
- **Multi-controller & hotplug**: Automatically attaches/detaches multiple controllers as you plug or unplug them, with global and per-controller enable/disable toggles.
- **Low-latency hot path**: Keeps 4 DMA buffers permanently queued on the USB Interrupt IN pipe (`.userInteractive` QoS, App Nap disabled via `.latencyCritical`) and decodes 20-byte XUSB packets with zero heap allocations.
- **Menu bar app (`MacXInput.app`)**: Lightweight AppKit status item with per-controller output mode submenus, individual enable/disable toggles, and live-reloading `~/.config/macxinput/keymap.json`.
- **Wine / CrossOver XInput bridge**: 4-player lock-free seqlock shared memory (`/tmp/macxinput.shm`) paired with lightweight Windows XInput bridge DLLs (`xinput1_4.dll`, `xinput1_3.dll`, `xinput9_1_0.dll`) and menu bar + CLI install/update/uninstall tooling for any Wine prefix (`WINEPREFIX`) and auto-discovered CrossOver bottles.
- **CLI tool (`macxinput`)**: Includes `list`, real-time input/latency `monitor`, `keyboard`, and `bridge` subcommands.

## Quick Start

### 1. Build and Launch the Menu Bar App

```bash
./Scripts/build-app.sh
open .build/MacXInput.app
```

- **Keyboard Mode**: On first launch, grant **MacXInput.app** permission under **System Settings > Privacy & Security > Accessibility** (and **Input Monitoring / Device Control & Data Access** if prompted). Keymap config is stored at `~/.config/macxinput/keymap.json` (aligned 1:1 with *Street Fighter 6* PC default keyboard bindings) and can be reloaded live from the menu bar.

### 2. Wine / CrossOver XInput Bridge Mode (Optional — Full Gamepad in Wine / CrossOver)

Allows 64-bit Windows games inside any Wine prefix (`WINEPREFIX` — CrossOver, Whisky, Kegworks/Wineskin, Homebrew Wine, etc.) to read your controller directly via `XInputGetState` / `XInputGetStateEx` with full analog & menu support.

1. Build the Windows XInput bridge DLLs (requires `brew install mingw-w64`):
   ```bash
   ./Scripts/build-wine-dll.sh
   ```
   This produces `xinput1_4.dll`, `xinput1_3.dll`, and `xinput9_1_0.dll` in `.build/wine-dll/`. (`./Scripts/build-app.sh` also builds and bundles them into `MacXInput.app/Contents/Resources/wine-dll/` automatically when `mingw-w64` is installed.)
2. Install the bridge into any Wine prefix — either from the `MacXInput.app` menu bar (**Wine / CrossOver Bridge > Install Bridge to Wine Prefix...**, or from an auto-discovered CrossOver bottle submenu with a full-path confirmation dialog), or via CLI:
   ```bash
   ./Scripts/install-wine-dll.sh list
   # Install into any Wine prefix path (e.g. ~/.wine, Whisky, Heroic, or Wineskin/Kegworks .app):
   ./Scripts/install-wine-dll.sh install ~/.wine
   ./Scripts/install-wine-dll.sh install "/path/to/Wrapper.app"
   # Or by CrossOver bottle name (auto-detects CrossOver's BottleDir):
   ./Scripts/install-wine-dll.sh install Steam
   # Install into all discovered CrossOver bottles and registered Wine prefixes:
   # ./Scripts/install-wine-dll.sh install --all
   # Explicitly point at Wine's own xinput1_4.dll for native controller fallback:
   # ./Scripts/install-wine-dll.sh install ~/.wine --wine-xinput "/path/to/xinput1_4.dll"
   # Inspect installed prefixes for overwrites, outdated DLLs, broken fallback links, or missing Z: drive mapping:
   # ./Scripts/install-wine-dll.sh status
   # ./Scripts/install-wine-dll.sh status ~/.wine
   # To revert cleanly (single prefix or all installed prefixes):
   # ./Scripts/install-wine-dll.sh uninstall ~/.wine
   # ./Scripts/install-wine-dll.sh uninstall --all
   ```
   *(Using `native,builtin` keeps 32-bit helpers such as Steam working with Wine's builtin 32-bit DLLs while 64-bit games use the native bridge DLL. Installed prefixes are tracked in `~/.config/macxinput/wine-prefixes.json` alongside auto-discovered CrossOver bottles. For native controller fallback (`xinput1_4_wine.dll`), CrossOver bottles auto-link CrossOver.app's `xinput1_4.dll`, whereas generic Wine prefixes use their own original `xinput1_4.dll` (preserving symlinked Wine runtime DLLs or copying the backup) and never cross-link CrossOver.app's DLL.)*
3. In Steam, disable **Steam Input** (in the game's Properties > Controller, and in Steam's Controller settings if needed). Besides preventing double input, leaving Steam Input enabled under CrossOver with MSync can cause `steam.exe` / `winedevice.exe` to hang on exit and remain orphaned.
4. In the `MacXInput.app` menu bar, open the target controller under **Controllers** and select **Wine / CrossOver XInput (Shared Memory)**.

> [!IMPORTANT]
> **When a game stops seeing your controller (`modified bridge DLL` / `outdated bridge DLL` / `invalid Z: drive mapping`):**
> First-run game installers (such as DirectX June 2010 Redistributable / `UE4PrereqSetup`) or Wine/CrossOver updates can overwrite bridge DLLs inside a prefix. Because DirectX Redistributable overwrites only `xinput1_3.dll`, a game using `xinput1_4.dll` (e.g. *Street Fighter 6*) can keep working while a game using `xinput1_3.dll` (e.g. Unreal Engine 4 titles such as *Stellar Blade*) stops responding completely. Generic Wine prefixes also require `dosdevices/z:` to point to `/` so the bridge DLL can open `Z:\tmp\macxinput.shm`.
>
> - Check the `MacXInput.app` menu bar for `⚠ Wine Bridge Issue` / `⚠ Wine Bridge Update` (or **Wine / CrossOver Bridge**), or run `./Scripts/install-wine-dll.sh status`.
> - To repair, update, or uninstall, use the prefix's submenu in the menu bar (a confirmation dialog lists the exact prefix path, kind, source DLLs, and every target file before modifying anything), or run:
>   ```bash
>   ./Scripts/install-wine-dll.sh install <prefix-or-bottle>   # or --all
>   ```
> - Existing `.macxinput.bak` backups are preserved. Restart Wine/CrossOver and any running games for the restored DLLs to take effect.

> [!NOTE]
> **CrossOver + Steam exit behavior (not caused by MacXInput):**
> Launching a game directly via CrossOver's per-game `.app` shortcut (generated from Steam's `.url` file, e.g. `steam://rungameid/...`) keeps `steam.exe` running in the background after the game closes, which makes macOS show the game as still running and leaves Dock icons such as `steamsysinfo.exe` (`steamwebhelper.exe`). To exit cleanly, launch **Steam.app** first, start the game from the Steam library, and use **Steam > Exit** after closing the game (or reopen **Steam.app** to bring the hidden window back and choose **Steam > Exit**).

> [!CAUTION]
> Replacing `xinput*.dll` inside a Wine prefix is intended for Wine/CrossOver environments only. Use at your own discretion with online games that enforce strict anti-cheat or tamper policies.

### 3. Per-Controller Output Mode & Settings

Each connected controller can use a different output backend. In the menu bar, open **Controllers**, then the controller's submenu:

- **Enabled** — toggle this controller without affecting others (persisted across restarts; disabling releases its XInput slot).
- **Keyboard (CGEvent)** — send macOS key events through the current keymap.
- **Wine / CrossOver XInput (Shared Memory)** — expose a native XInput player slot (`P1`–`P4`) to Wine/CrossOver.
- **Player Slot (`Auto` / `P1`–`P4`)** — assign a preferred XInput player slot (swapping or displacing an existing occupant automatically).

The parent controller item shows the active mode and USB interface (`if=<N>`), for example `[XInput P1] Vendor Product (VID:PID, if=3)`. Switching one controller's mode stops and re-attaches only that controller; other controllers keep running. Reloading the keymap re-attaches only keyboard-mode controllers. The menu bar app keeps shared memory alive even with no Wine-mode USB controllers so player routing and Wine native feedback remain available.

Per-controller modes, enabled states, preferred player slots, explicit player routes, and Auto priority are saved to `~/.config/macxinput/settings.json`:

```json
{
  "defaultOutputMode" : "keyboard",
  "enabledStates" : {
    "045E:028E:if=3" : false
  },
  "outputModes" : {
    "045E:028E:if=0:sn=ABC123" : "wineXInput",
    "045E:028E:if=0:sn=DEF456" : "keyboard"
  },
  "preferredPlayerSlots" : {
    "045E:028E:if=0:sn=ABC123" : 0
  },
  "slotPriority" : "macXInputFirst",
  "playerSlotRoutes" : {
    "0" : {
      "type" : "macXInput",
      "persistenceKey" : "045E:028E:if=0:sn=ABC123"
    },
    "1" : {
      "type" : "wineNative",
      "wineSlot" : 0
    },
    "2" : {
      "type" : "none"
    }
  }
}
```

Entries are keyed by `VID:PID:if=<N>:sn=<serial>` when the USB serial number is available, or `VID:PID:if=<N>` when it is not. Controllers with the same VID:PID and no serial number (or duplicate serial numbers) share the same persisted entry, so the last saved mode applies after restart; while the app is running, each connected controller still has its own independent in-session override. Existing settings files without `slotPriority` or `playerSlotRoutes` remain compatible.

### 4. XInput Player Slots & Native Controllers

The **XInput Player Slots** section configures each game-facing `P1`–`P4` independently:

- **Auto** assigns sources using **Auto Slot Priority**: **MacXInput First** (default) or **Wine Native First**.
- A connected **MacXInput** controller explicitly binds that player to the selected USB controller.
- **Wine Native Slot 1–4** explicitly selects Wine's fallback index, including sparse/gapped connections; active slots are marked **Connected** when the Windows bridge reports them.
- **None (Disabled)** makes that player report `ERROR_DEVICE_NOT_CONNECTED`.

By default player slots are **sticky**: an unplugged controller keeps its slot reserved so the same controller reclaims `P1`–`P4` on reconnect, and other controllers never steal an active player's slot. A newly connected controller takes the next free player slot. Sticky reservations are kept for the current routing epoch; **Reset Auto Slots** clears the reservations for disconnected controllers (active controllers stay put) so a newly connected controller can be assigned to the lowest free player.

- **Auto-Reassign on Change** (default **OFF**) restores the legacy dynamic behavior, where remaining controllers shift/promote into the lowest free player slot when one disconnects. Turning it off again re-enables sticky assignment.
- **Reset Auto Slots** clears disconnected reservations and tells the Windows bridge to re-evaluate Auto routes.

The per-controller **Player Slot (Auto / P1–P4)** submenu and this section update the same routes, including swaps and conflict clearing. While a CrossOver/Wine game is probing XInput, the menu shows its active Wine slots. It also lists macOS `GameController` devices (for example a Bluetooth DualSense pad) as read-only **macOS Native** information before a game starts.

### 5. CLI

```bash
swift build -c release
.build/release/macxinput list
.build/release/macxinput monitor
.build/release/macxinput keyboard
.build/release/macxinput bridge
```

## License

MIT

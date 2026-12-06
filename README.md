# MacXInput

Low-latency macOS userspace USB X-Input (XUSB) bridge written in Swift.

> [!NOTE]
> **Output Modes:**
> 1. **Keyboard Mode (`CGEvent`)** — Translates X-Input buttons into macOS keyboard events. Suited for **leverless controllers and fighting sticks** on native macOS apps and CrossOver. (For titles like *Street Fighter 6* where menu keys are hardcoded separately from battle keys, use a regular keyboard/mouse for menus.)
> 2. **CrossOver XInput Mode (Shared Memory + `xinput1_4.dll`)** — Writes full `XINPUT_STATE` (all buttons, analog sticks, and analog triggers for up to 4 players) into a lock-free seqlock shared memory file (`/tmp/macxinput.shm`) read directly by a lightweight Windows DLL inside a CrossOver/Wine bottle. Games inside CrossOver see a **native Xbox controller** (including menus and analog axes) with near-zero overhead.
>
> *System-wide macOS virtual gamepad output (`IOHIDUserDevice`) is not currently implemented.*

## Features

- **Zero external Swift dependencies**: Uses only Apple's `IOKit`, `IOUSBHost`, `CoreGraphics`, and `AppKit` frameworks.
- **Auto-detects generic X-Input controllers**: Matches standard USB XUSB interfaces (`0xFF / 0x5D / 0x01`) without hardcoding VID/PID lists, with automatic left-stick-to-D-pad fallback and Player 1 LED init.
- **Multi-controller & hotplug**: Automatically attaches/detaches multiple controllers as you plug or unplug them, with global and per-controller enable/disable toggles.
- **Low-latency hot path**: Keeps 4 DMA buffers permanently queued on the USB Interrupt IN pipe (`.userInteractive` QoS, App Nap disabled via `.latencyCritical`) and decodes 20-byte XUSB packets with zero heap allocations.
- **Menu bar app (`MacXInput.app`)**: Lightweight AppKit status item for switching output modes, toggling individual controllers, and live-reloading `~/.config/macxinput/keymap.json`.
- **CrossOver / Wine XInput bridge**: 4-player lock-free seqlock shared memory (`/tmp/macxinput.shm`) paired with a lightweight Windows `xinput1_4.dll` and automated bottle install/uninstall scripts.
- **CLI tool (`macxinput`)**: Includes `list`, real-time input/latency `monitor`, `keyboard`, and `bridge` subcommands.

## Quick Start

### 1. Build and Launch the Menu Bar App

```bash
./Scripts/build-app.sh
open .build/MacXInput.app
```

- **Keyboard Mode**: On first launch, grant **MacXInput.app** permission under **System Settings > Privacy & Security > Accessibility** (and **Input Monitoring / Device Control & Data Access** if prompted). Keymap config is stored at `~/.config/macxinput/keymap.json` (aligned 1:1 with *Street Fighter 6* PC default keyboard bindings) and can be reloaded live from the menu bar.

### 2. CrossOver XInput Bridge Mode (Optional — Full Gamepad in CrossOver)

Allows 64-bit Windows games inside CrossOver/Wine (such as *Street Fighter 6*) to read your controller directly via `XInputGetState` / `XInputGetStateEx` with full analog & menu support.

1. Build the Windows XInput bridge DLLs (requires `brew install mingw-w64`):
   ```bash
   ./Scripts/build-wine-dll.sh
   ```
   This produces `xinput1_4.dll`, `xinput1_3.dll`, and `xinput9_1_0.dll` in `.build/wine-dll/`.
2. Install them into a CrossOver bottle (automatically detects custom `BottleDir` from CrossOver settings, backs up original DLLs, and configures `native,builtin` overrides in `user.reg`):
   ```bash
   ./Scripts/install-wine-dll.sh list
   ./Scripts/install-wine-dll.sh install Steam
   # Or specify a custom bottles directory or full bottle path:
   # ./Scripts/install-wine-dll.sh install /path/to/Bottles/EpicGames
   # To revert cleanly:
   # ./Scripts/install-wine-dll.sh uninstall Steam
   ```
   *(Using `native,builtin` keeps 32-bit Steam working with Wine's builtin 32-bit DLLs while 64-bit games use the native bridge DLL.)*
3. In Steam, disable **Steam Input** for the target game if it intercepts controller input.
4. In the `MacXInput.app` menu bar, switch **Output Mode** to **CrossOver XInput (Shared Memory)**.

> [!CAUTION]
> Replacing `xinput*.dll` inside a CrossOver bottle is intended for Wine/CrossOver environments only. Use at your own discretion with online games that enforce strict anti-cheat or tamper policies.

### 3. CLI

```bash
swift build -c release
.build/release/macxinput list
.build/release/macxinput monitor
.build/release/macxinput keyboard
.build/release/macxinput bridge
```

## License

MIT

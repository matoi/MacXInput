import AppKit
import ApplicationServices
import Foundation
import MacXInputCore
import MacXInputUSB

@MainActor
final class MenuBarAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
  private var statusItem: NSStatusItem!
  private var manager: XUSBControllerManager!
  private var latestSnapshots: [ManagedControllerSnapshot] = []
  private var globalEnabled: Bool = true
  private var outputMode: OutputMode = .keyboard
  private var configURL: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".config/macxinput/keymap.json")
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    ensureConfigFileExists()
    let profile = loadProfileOrDefault()

    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    updateStatusIcon()

    let menu = NSMenu()
    menu.delegate = self
    statusItem.menu = menu

    manager = XUSBControllerManager(profile: profile, outputMode: outputMode) {
      [weak self] snapshots, enabled, mode in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.latestSnapshots = snapshots
        self.globalEnabled = enabled
        self.outputMode = mode
        self.updateStatusIcon()
      }
    }
    manager.start()
  }

  func applicationWillTerminate(_ notification: Notification) {
    manager?.stop()
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()

    let activeCount = latestSnapshots.filter { $0.errorMessage == nil && $0.isEnabled }.count
    let connectedCount = latestSnapshots.filter { $0.errorMessage == nil }.count
    let statusText: String
    if connectedCount == 0 {
      statusText = "Waiting for X-Input controller..."
    } else if !globalEnabled {
      statusText = "Paused (\(connectedCount) connected)"
    } else {
      statusText = "Active (\(activeCount)/\(connectedCount) controllers)"
    }

    let headerItem = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
    headerItem.isEnabled = false
    menu.addItem(headerItem)

    let globalToggle = NSMenuItem(
      title: "Enable Output",
      action: #selector(toggleGlobalEnabled),
      keyEquivalent: "e"
    )
    globalToggle.target = self
    globalToggle.state = globalEnabled ? .on : .off
    menu.addItem(globalToggle)

    menu.addItem(.separator())

    let modeHeader = NSMenuItem(title: "Output Mode", action: nil, keyEquivalent: "")
    modeHeader.isEnabled = false
    menu.addItem(modeHeader)

    let keyboardModeItem = NSMenuItem(
      title: "Keyboard (CGEvent)",
      action: #selector(selectKeyboardMode),
      keyEquivalent: ""
    )
    keyboardModeItem.target = self
    keyboardModeItem.state = outputMode == .keyboard ? .on : .off
    menu.addItem(keyboardModeItem)

    let crossoverModeItem = NSMenuItem(
      title: "CrossOver XInput (Shared Memory)",
      action: #selector(selectCrossOverMode),
      keyEquivalent: ""
    )
    crossoverModeItem.target = self
    crossoverModeItem.state = outputMode == .crossoverXInput ? .on : .off
    menu.addItem(crossoverModeItem)

    menu.addItem(.separator())

    let sectionTitle = NSMenuItem(title: "Controllers", action: nil, keyEquivalent: "")
    sectionTitle.isEnabled = false
    menu.addItem(sectionTitle)

    if latestSnapshots.isEmpty {
      let emptyItem = NSMenuItem(title: "  None connected", action: nil, keyEquivalent: "")
      emptyItem.isEnabled = false
      menu.addItem(emptyItem)
    } else {
      for snapshot in latestSnapshots {
        let title: String
        if let error = snapshot.errorMessage {
          title = "\(snapshot.displayName) — Error: \(error)"
        } else {
          title = snapshot.displayName
        }
        let item = NSMenuItem(
          title: title,
          action: snapshot.errorMessage == nil ? #selector(toggleController(_:)) : nil,
          keyEquivalent: ""
        )
        item.target = self
        item.representedObject = snapshot.id
        item.state = (snapshot.errorMessage == nil && snapshot.isEnabled) ? .on : .off
        item.isEnabled = snapshot.errorMessage == nil
        menu.addItem(item)
      }
    }

    menu.addItem(.separator())

    if outputMode == .keyboard && !AXIsProcessTrusted() {
      let axItem = NSMenuItem(
        title: "Grant Accessibility Permission...",
        action: #selector(openAccessibilitySettings),
        keyEquivalent: ""
      )
      axItem.target = self
      menu.addItem(axItem)
      menu.addItem(.separator())
    }

    let openConfigItem = NSMenuItem(
      title: "Open Keymap Config...",
      action: #selector(openConfigFile),
      keyEquivalent: ","
    )
    openConfigItem.target = self
    menu.addItem(openConfigItem)

    let reloadItem = NSMenuItem(
      title: "Reload Keymap",
      action: #selector(reloadKeymap),
      keyEquivalent: "r"
    )
    reloadItem.target = self
    menu.addItem(reloadItem)

    menu.addItem(.separator())

    let quitItem = NSMenuItem(
      title: "Quit MacXInput",
      action: #selector(quitApp),
      keyEquivalent: "q"
    )
    quitItem.target = self
    menu.addItem(quitItem)
  }

  private func updateStatusIcon() {
    guard let button = statusItem?.button else { return }
    let hasActive = globalEnabled && latestSnapshots.contains { $0.errorMessage == nil && $0.isEnabled }
    let symbolName = hasActive ? "gamecontroller.fill" : "gamecontroller"
    let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "MacXInput")
    image?.isTemplate = true
    button.image = image
    button.appearsDisabled = !globalEnabled
  }

  @objc private func toggleGlobalEnabled() {
    manager.setGlobalEnabled(!globalEnabled)
  }

  @objc private func selectKeyboardMode() {
    manager.setOutputMode(.keyboard)
  }

  @objc private func selectCrossOverMode() {
    manager.setOutputMode(.crossoverXInput)
  }

  @objc private func toggleController(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? ControllerID else { return }
    let currentlyEnabled = sender.state == .on
    manager.setControllerEnabled(id, enabled: !currentlyEnabled)
  }

  @objc private func openAccessibilitySettings() {
    if let url = URL(
      string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    ) {
      NSWorkspace.shared.open(url)
    }
  }

  @objc private func openConfigFile() {
    ensureConfigFileExists()
    NSWorkspace.shared.open(configURL)
  }

  @objc private func reloadKeymap() {
    do {
      let profile = try KeyboardProfile.load(from: configURL)
      try manager.reloadProfile(profile)
    } catch {
      let alert = NSAlert()
      alert.messageText = "Failed to Reload Keymap"
      alert.informativeText = "\(error)"
      alert.alertStyle = .warning
      alert.runModal()
    }
  }

  @objc private func quitApp() {
    NSApp.terminate(nil)
  }

  private func ensureConfigFileExists() {
    let fm = FileManager.default
    let dir = configURL.deletingLastPathComponent()
    if !fm.fileExists(atPath: dir.path) {
      try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    if !fm.fileExists(atPath: configURL.path) {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      if let data = try? encoder.encode(KeyboardProfile.fightingDefault) {
        try? data.write(to: configURL, options: .atomic)
      }
    }
  }

  private func loadProfileOrDefault() -> KeyboardProfile {
    (try? KeyboardProfile.load(from: configURL)) ?? .fightingDefault
  }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = MenuBarAppDelegate()
app.delegate = delegate
app.run()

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
  private var bottleHealthReports: [BottleHealthReport] = []
  private var lastBottleHealthCheck: Date?
  private let bottleHealthCheckInterval: TimeInterval = 10
  private var configURL: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".config/macxinput/keymap.json")
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    ensureConfigFileExists()
    let profile = loadProfileOrDefault()
    let settings = (try? ControllerSettings.load()) ?? ControllerSettings()

    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    updateStatusIcon()

    let menu = NSMenu()
    menu.delegate = self
    statusItem.menu = menu

    manager = XUSBControllerManager(profile: profile, settings: settings) {
      [weak self] snapshots, enabled in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.latestSnapshots = snapshots
        self.globalEnabled = enabled
        self.updateStatusIcon()
      }
    }
    manager.start()
    refreshBottleHealth(force: true)
    updateStatusIcon()
  }

  func applicationWillTerminate(_ notification: Notification) {
    manager?.stop()
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    refreshBottleHealth()
    updateStatusIcon()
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

    let problematicBottles = bottleHealthReports.filter { $0.isInstalled && !$0.isHealthy }
    if !problematicBottles.isEmpty {
      for report in problematicBottles {
        let warningItem = NSMenuItem(
          title: "⚠ CrossOver Bridge Issue: \(report.bottleName) — \(report.summary)",
          action: nil,
          keyEquivalent: ""
        )
        warningItem.isEnabled = false
        warningItem.toolTip = report.bottlePath
        menu.addItem(warningItem)
      }
      menu.addItem(.separator())
    }

    let globalToggle = NSMenuItem(
      title: "Enable Output",
      action: #selector(toggleGlobalEnabled),
      keyEquivalent: "e"
    )
    globalToggle.target = self
    globalToggle.state = globalEnabled ? .on : .off
    menu.addItem(globalToggle)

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
        let modeLabel = "[\(outputModeLabel(for: snapshot))]"
        let baseName =
          "\(snapshot.vendorName) \(snapshot.productName) (\(snapshot.vidPidString), if=\(snapshot.interfaceNumber))"
        let title: String
        if let error = snapshot.errorMessage {
          title = "\(modeLabel) \(baseName) — Error: \(error)"
        } else {
          title = "\(modeLabel) \(baseName)"
        }

        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.representedObject = snapshot.id
        item.state = (snapshot.errorMessage == nil && snapshot.isEnabled) ? .on : .off
        item.submenu = makeControllerMenu(for: snapshot)
        menu.addItem(item)
      }
    }

    menu.addItem(.separator())

    let connectedSnapshots = latestSnapshots.filter { $0.errorMessage == nil }
    let keyboardModeInUse = connectedSnapshots.contains { $0.outputMode == .keyboard }
    let defaultKeyboardWithoutControllers =
      connectedSnapshots.isEmpty && (manager?.defaultOutputMode ?? .keyboard) == .keyboard

    if !AXIsProcessTrusted() && (keyboardModeInUse || defaultKeyboardWithoutControllers) {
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

  private func outputModeLabel(for snapshot: ManagedControllerSnapshot) -> String {
    switch snapshot.outputMode {
    case .keyboard:
      return "Keyboard"
    case .crossoverXInput:
      if let playerSlot = snapshot.playerSlot {
        return "XInput P\(playerSlot + 1)"
      }
      return "XInput"
    }
  }

  private func makeControllerMenu(for snapshot: ManagedControllerSnapshot) -> NSMenu {
    let submenu = NSMenu()

    let enabledItem = NSMenuItem(
      title: "Enabled",
      action: #selector(toggleController(_:)),
      keyEquivalent: ""
    )
    enabledItem.target = self
    enabledItem.representedObject = snapshot.id
    enabledItem.state = (snapshot.errorMessage == nil && snapshot.isEnabled) ? .on : .off
    enabledItem.isEnabled = snapshot.errorMessage == nil
    submenu.addItem(enabledItem)

    submenu.addItem(.separator())

    let keyboardItem = NSMenuItem(
      title: "Keyboard (CGEvent)",
      action: #selector(selectControllerMode(_:)),
      keyEquivalent: ""
    )
    keyboardItem.target = self
    keyboardItem.representedObject = snapshot.id
    keyboardItem.tag = 0
    keyboardItem.state = snapshot.outputMode == .keyboard ? .on : .off
    submenu.addItem(keyboardItem)

    let crossoverItem = NSMenuItem(
      title: "CrossOver XInput (Shared Memory)",
      action: #selector(selectControllerMode(_:)),
      keyEquivalent: ""
    )
    crossoverItem.target = self
    crossoverItem.representedObject = snapshot.id
    crossoverItem.tag = 1
    crossoverItem.state = snapshot.outputMode == .crossoverXInput ? .on : .off
    submenu.addItem(crossoverItem)

    submenu.addItem(.separator())

    let slotMenuTitle: String
    if let preferred = snapshot.preferredPlayerSlot {
      slotMenuTitle = "Player Slot (P\(preferred + 1))"
    } else {
      slotMenuTitle = "Player Slot (Auto)"
    }
    let slotMenuItem = NSMenuItem(title: slotMenuTitle, action: nil, keyEquivalent: "")
    let slotSubmenu = NSMenu()
    let slotChoices: [(title: String, tag: Int, slot: Int?)] = [
      ("Auto", -1, nil),
      ("P1", 0, 0),
      ("P2", 1, 1),
      ("P3", 2, 2),
      ("P4", 3, 3),
    ]
    for choice in slotChoices {
      let choiceItem = NSMenuItem(
        title: choice.title,
        action: #selector(selectPlayerSlot(_:)),
        keyEquivalent: ""
      )
      choiceItem.target = self
      choiceItem.representedObject = snapshot.id
      choiceItem.tag = choice.tag
      choiceItem.state = snapshot.preferredPlayerSlot == choice.slot ? .on : .off
      slotSubmenu.addItem(choiceItem)
    }
    slotMenuItem.submenu = slotSubmenu
    submenu.addItem(slotMenuItem)

    return submenu
  }

  private func updateStatusIcon() {
    guard let button = statusItem?.button else { return }
    let hasBottleIssues = bottleHealthReports.contains { $0.isInstalled && !$0.isHealthy }
    let hasActive = globalEnabled && latestSnapshots.contains { $0.errorMessage == nil && $0.isEnabled }
    let symbolName: String
    if hasBottleIssues {
      symbolName = "exclamationmark.triangle.fill"
    } else {
      symbolName = hasActive ? "gamecontroller.fill" : "gamecontroller"
    }
    let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "MacXInput")
    image?.isTemplate = true
    button.image = image
    button.appearsDisabled = !globalEnabled
  }

  private func refreshBottleHealth(force: Bool = false) {
    let now = Date()
    if !force, let lastBottleHealthCheck,
       now.timeIntervalSince(lastBottleHealthCheck) < bottleHealthCheckInterval {
      return
    }
    lastBottleHealthCheck = now
    bottleHealthReports = BottleHealthChecker.inspectAllInstalledBottles(
      in: BottleHealthChecker.defaultBottlesDirectory()
    )
  }

  @objc private func toggleGlobalEnabled() {
    manager.setGlobalEnabled(!globalEnabled)
  }

  @objc private func selectControllerMode(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? ControllerID else { return }
    let mode: OutputMode = sender.tag == 1 ? .crossoverXInput : .keyboard
    manager.setOutputMode(mode, for: id)
  }

  @objc private func toggleController(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? ControllerID else { return }
    let currentlyEnabled = sender.state == .on
    manager.setControllerEnabled(id, enabled: !currentlyEnabled)
  }

  @objc private func selectPlayerSlot(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? ControllerID else { return }
    let preferredSlot: Int? = sender.tag >= 0 ? sender.tag : nil
    manager.setPreferredPlayerSlot(preferredSlot, for: id)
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

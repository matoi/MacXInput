import AppKit
import ApplicationServices
import Foundation
import MacXInputCore
import MacXInputUSB

private struct PlayerSlotRouteSelection {
  let playerSlot: Int
  let route: PlayerSlotRoute
}

@MainActor
final class MenuBarAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
  private var statusItem: NSStatusItem!
  private var manager: XUSBControllerManager!
  private let nativeControllerMonitor = NativeControllerMonitor()
  private var latestSnapshots: [ManagedControllerSnapshot] = []
  private var globalEnabled: Bool = true
  private var latestWineFeedback = WineFeedbackSnapshot()
  private var lastWineHeartbeatChange: Date?
  private var wineFeedbackTimer: Timer?
  private var prefixHealthReports: [WinePrefixHealthReport] = []
  private var bundledBridgeSource: BundledBridgeDLLSource?
  private var lastPrefixHealthCheck: Date?
  private let prefixHealthCheckInterval: TimeInterval = 10
  private var configURL: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".config/macxinput/keymap.json")
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    bundledBridgeSource = BundledBridgeDLLSource.fromBundle(.main)
    ensureConfigFileExists()
    let profile = loadProfileOrDefault()
    let settings = (try? ControllerSettings.load()) ?? ControllerSettings()

    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    updateStatusIcon()

    let menu = NSMenu()
    menu.delegate = self
    statusItem.menu = menu

    manager = XUSBControllerManager(
      profile: profile,
      settings: settings,
      keepSharedMemoryAlive: true
    ) {
      [weak self] snapshots, enabled in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.latestSnapshots = snapshots
        self.globalEnabled = enabled
        self.updateStatusIcon()
      }
    }
    manager.start()
    refreshWineFeedback()
    startWineFeedbackMonitoring()
    refreshPrefixHealth(force: true)
    updateStatusIcon()
  }

  func applicationWillTerminate(_ notification: Notification) {
    wineFeedbackTimer?.invalidate()
    manager?.stop()
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    refreshWineFeedback()
    refreshPrefixHealth()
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

    let problematicPrefixes = prefixHealthReports.filter { $0.isInstalled && !$0.isHealthy }
    if !problematicPrefixes.isEmpty {
      for report in problematicPrefixes {
        let isUpdateOnly = !report.issues.isEmpty && report.issues.allSatisfy {
          if case .outdatedBridgeDLL = $0 { return true }
          return false
        }
        let title = isUpdateOnly
          ? "⚠ Wine Bridge Update: \(report.prefixName) — \(report.summary)"
          : "⚠ Wine Bridge Issue: \(report.prefixName) — \(report.summary)"
        let warningItem = NSMenuItem(
          title: title,
          action: nil,
          keyEquivalent: ""
        )
        warningItem.toolTip = report.prefixPath
        warningItem.submenu = makePrefixActionMenu(for: report)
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
    addPlayerSlotSection(to: menu)
    menu.addItem(.separator())

    let bridgeSectionItem = NSMenuItem(
      title: "Wine / CrossOver Bridge",
      action: nil,
      keyEquivalent: ""
    )
    bridgeSectionItem.submenu = makeWineBridgeMenu()
    menu.addItem(bridgeSectionItem)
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
    case .wineXInput:
      if let playerSlot = snapshot.playerSlot {
        return "XInput P\(playerSlot + 1)"
      }
      return "XInput"
    }
  }

  private func makeWineBridgeMenu() -> NSMenu {
    let submenu = NSMenu()

    if bundledBridgeSource != nil {
      let installItem = NSMenuItem(
        title: "Install Bridge to Wine Prefix...",
        action: #selector(selectAndInstallWinePrefix),
        keyEquivalent: ""
      )
      installItem.target = self
      submenu.addItem(installItem)
    } else {
      let unavailableItem = NSMenuItem(
        title: "Install Bridge to Wine Prefix (Bundled DLLs Unavailable)",
        action: nil,
        keyEquivalent: ""
      )
      unavailableItem.isEnabled = false
      submenu.addItem(unavailableItem)
    }

    submenu.addItem(.separator())

    if prefixHealthReports.isEmpty {
      let emptyItem = NSMenuItem(
        title: "No Wine prefixes discovered",
        action: nil,
        keyEquivalent: ""
      )
      emptyItem.isEnabled = false
      submenu.addItem(emptyItem)
    } else {
      for report in prefixHealthReports {
        let badge: String
        switch report.status {
        case .healthy:
          badge = "[OK]"
        case .notInstalled:
          badge = "[Not Installed]"
        case .issues:
          let isUpdateOnly = !report.issues.isEmpty && report.issues.allSatisfy {
            if case .outdatedBridgeDLL = $0 { return true }
            return false
          }
          badge = isUpdateOnly ? "[Update]" : "[Issue]"
        }
        let item = NSMenuItem(
          title: "\(badge) \(report.prefixName)",
          action: nil,
          keyEquivalent: ""
        )
        item.toolTip = report.prefixPath
        item.submenu = makePrefixActionMenu(for: report)
        submenu.addItem(item)
      }
    }

    return submenu
  }

  private func makePrefixActionMenu(for report: WinePrefixHealthReport) -> NSMenu {
    let submenu = NSMenu()

    let pathItem = NSMenuItem(
      title: "Prefix: \(report.prefixPath)",
      action: nil,
      keyEquivalent: ""
    )
    pathItem.isEnabled = false
    submenu.addItem(pathItem)

    let kindDescription = report.kind == .crossoverBottle
      ? "CrossOver Bottle"
      : "Generic Wine Prefix"
    let kindItem = NSMenuItem(
      title: "Kind: \(kindDescription)",
      action: nil,
      keyEquivalent: ""
    )
    kindItem.isEnabled = false
    submenu.addItem(kindItem)

    let statusText: String
    switch report.status {
    case .healthy:
      statusText = "Healthy"
    case .notInstalled:
      statusText = "Not Installed"
    case .issues:
      statusText = report.summary
    }
    let statusItem = NSMenuItem(
      title: "Status: \(statusText)",
      action: nil,
      keyEquivalent: ""
    )
    statusItem.isEnabled = false
    submenu.addItem(statusItem)

    submenu.addItem(.separator())

    if bundledBridgeSource != nil {
      let installItem = NSMenuItem(
        title: report.isInstalled
          ? "Reinstall / Update Bridge in \"\(report.prefixName)\"..."
          : "Install Bridge in \"\(report.prefixName)\"...",
        action: #selector(confirmInstallOrReinstallBridge(_:)),
        keyEquivalent: ""
      )
      installItem.target = self
      installItem.representedObject = report.prefixPath
      installItem.tag = report.isInstalled ? 1 : 0
      submenu.addItem(installItem)
    } else {
      let unavailableItem = NSMenuItem(
        title: "Bundled bridge DLLs unavailable — run ./Scripts/install-wine-dll.sh install \"\(report.prefixPath)\"",
        action: nil,
        keyEquivalent: ""
      )
      unavailableItem.isEnabled = false
      submenu.addItem(unavailableItem)
    }

    if report.isInstalled {
      let uninstallItem = NSMenuItem(
        title: "Uninstall Bridge from \"\(report.prefixName)\"...",
        action: #selector(confirmUninstallBridge(_:)),
        keyEquivalent: ""
      )
      uninstallItem.target = self
      uninstallItem.representedObject = report.prefixPath
      submenu.addItem(uninstallItem)
    }

    return submenu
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
      title: "Wine / CrossOver XInput (Shared Memory)",
      action: #selector(selectControllerMode(_:)),
      keyEquivalent: ""
    )
    crossoverItem.target = self
    crossoverItem.representedObject = snapshot.id
    crossoverItem.tag = 1
    crossoverItem.state = snapshot.outputMode == .wineXInput ? .on : .off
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

  private func addPlayerSlotSection(to menu: NSMenu) {
    let sectionTitle = NSMenuItem(title: "XInput Player Slots", action: nil, keyEquivalent: "")
    sectionTitle.isEnabled = false
    menu.addItem(sectionTitle)

    for playerSlot in 0..<SharedMemoryLayout.maxSlots {
      let route = manager?.playerSlotRoute(for: playerSlot) ?? .auto
      let item = NSMenuItem(
        title: playerSlotTitle(playerSlot: playerSlot, route: route),
        action: nil,
        keyEquivalent: ""
      )
      item.submenu = makePlayerSlotMenu(playerSlot: playerSlot, selectedRoute: route)
      menu.addItem(item)
    }

    let priorityItem = NSMenuItem(title: "Auto Slot Priority", action: nil, keyEquivalent: "")
    let priorityMenu = NSMenu()
    let priorities: [(title: String, priority: SlotPriority, tag: Int)] = [
      ("MacXInput First", .macXInputFirst, 0),
      ("Wine Native First", .wineNativeFirst, 1),
    ]
    for choice in priorities {
      let item = NSMenuItem(
        title: choice.title,
        action: #selector(selectSlotPriority(_:)),
        keyEquivalent: ""
      )
      item.target = self
      item.tag = choice.tag
      item.state = manager?.slotPriority == choice.priority ? .on : .off
      priorityMenu.addItem(item)
    }
    priorityItem.submenu = priorityMenu
    menu.addItem(priorityItem)

    let autoReassignItem = NSMenuItem(
      title: "Auto-Reassign on Change",
      action: #selector(toggleAutoReassignSlots),
      keyEquivalent: ""
    )
    autoReassignItem.target = self
    autoReassignItem.state = (manager?.autoReassignSlots ?? false) ? .on : .off
    menu.addItem(autoReassignItem)

    let resetAutoItem = NSMenuItem(
      title: "Reset Auto Slots",
      action: #selector(resetAutoSlots),
      keyEquivalent: ""
    )
    resetAutoItem.target = self
    menu.addItem(resetAutoItem)

    if wineHeartbeatIsActive {
      let activeSlots = (0..<SharedMemoryLayout.maxSlots)
        .filter { latestWineFeedback.isConnected(wineSlot: $0) }
        .map { "Slot \($0 + 1)" }
      let title = activeSlots.isEmpty
        ? "Wine Native: Probing (no connected slots)"
        : "Wine Native Active: \(activeSlots.joined(separator: ", "))"
      let wineItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
      wineItem.isEnabled = false
      menu.addItem(wineItem)
    }

    for controller in nativeControllerMonitor.controllers() {
      let nativeItem = NSMenuItem(
        title: "macOS Native: \(controller.displayName)",
        action: nil,
        keyEquivalent: ""
      )
      nativeItem.isEnabled = false
      menu.addItem(nativeItem)
    }
  }

  private func playerSlotTitle(playerSlot: Int, route: PlayerSlotRoute) -> String {
    let prefix = "P\(playerSlot + 1):"
    switch route {
    case .auto:
      return "\(prefix) Auto"
    case .none:
      return "\(prefix) Disabled"
    case .wineNative(let wineSlot):
      let connection = latestWineFeedback.isConnected(wineSlot: wineSlot) ? " (Connected)" : ""
      return "\(prefix) [Wine Native] Slot \(wineSlot + 1)\(connection)"
    case .macXInput(let persistenceKey):
      if let snapshot = latestSnapshots.first(where: {
        $0.persistenceKey == persistenceKey && $0.errorMessage == nil
      }) {
        return "\(prefix) [MacXInput] \(snapshot.vendorName) \(snapshot.productName)"
      }
      return "\(prefix) [MacXInput] \(persistenceKey) (Not Connected)"
    }
  }

  private func makePlayerSlotMenu(playerSlot: Int, selectedRoute: PlayerSlotRoute) -> NSMenu {
    let submenu = NSMenu()

    let autoItem = NSMenuItem(
      title: "Auto",
      action: #selector(selectPlayerSlotRoute(_:)),
      keyEquivalent: ""
    )
    autoItem.target = self
    autoItem.representedObject = PlayerSlotRouteSelection(playerSlot: playerSlot, route: .auto)
    autoItem.state = selectedRoute == .auto ? .on : .off
    submenu.addItem(autoItem)
    submenu.addItem(.separator())

    for snapshot in latestSnapshots where snapshot.errorMessage == nil {
      let route = PlayerSlotRoute.macXInput(persistenceKey: snapshot.persistenceKey)
      let item = NSMenuItem(
        title: "[MacXInput] \(snapshot.vendorName) \(snapshot.productName) (if=\(snapshot.interfaceNumber))",
        action: #selector(selectPlayerSlotRoute(_:)),
        keyEquivalent: ""
      )
      item.target = self
      item.representedObject = PlayerSlotRouteSelection(playerSlot: playerSlot, route: route)
      item.state = selectedRoute == route ? .on : .off
      submenu.addItem(item)
    }
    if !latestSnapshots.isEmpty {
      submenu.addItem(.separator())
    }

    for wineSlot in 0..<SharedMemoryLayout.maxSlots {
      let route = PlayerSlotRoute.wineNative(wineSlot)
      let connection = latestWineFeedback.isConnected(wineSlot: wineSlot) ? " (Connected)" : ""
      let item = NSMenuItem(
        title: "Wine Native Slot \(wineSlot + 1)\(connection)",
        action: #selector(selectPlayerSlotRoute(_:)),
        keyEquivalent: ""
      )
      item.target = self
      item.representedObject = PlayerSlotRouteSelection(playerSlot: playerSlot, route: route)
      item.state = selectedRoute == route ? .on : .off
      submenu.addItem(item)
    }

    submenu.addItem(.separator())
    let noneItem = NSMenuItem(
      title: "None (Disabled)",
      action: #selector(selectPlayerSlotRoute(_:)),
      keyEquivalent: ""
    )
    noneItem.target = self
    noneItem.representedObject = PlayerSlotRouteSelection(playerSlot: playerSlot, route: .none)
    noneItem.state = selectedRoute == .none ? .on : .off
    submenu.addItem(noneItem)
    return submenu
  }

  private var wineHeartbeatIsActive: Bool {
    guard latestWineFeedback.heartbeat != 0,
          let lastWineHeartbeatChange else { return false }
    return Date().timeIntervalSince(lastWineHeartbeatChange) < 3
  }

  private func refreshWineFeedback() {
    guard let manager else { return }
    let feedback = manager.wineFeedback()
    if feedback.heartbeat != latestWineFeedback.heartbeat {
      lastWineHeartbeatChange = Date()
    }
    latestWineFeedback = feedback
  }

  private func startWineFeedbackMonitoring() {
    let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.refreshWineFeedback()
      }
    }
    wineFeedbackTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  private func updateStatusIcon() {
    guard let button = statusItem?.button else { return }
    let hasPrefixIssues = prefixHealthReports.contains { $0.isInstalled && !$0.isHealthy }
    let hasActive = globalEnabled && latestSnapshots.contains { $0.errorMessage == nil && $0.isEnabled }
    let symbolName: String
    if hasPrefixIssues {
      symbolName = "exclamationmark.triangle.fill"
    } else {
      symbolName = hasActive ? "gamecontroller.fill" : "gamecontroller"
    }
    let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "MacXInput")
    image?.isTemplate = true
    button.image = image
    button.appearsDisabled = !globalEnabled
  }

  private func refreshPrefixHealth(force: Bool = false) {
    let now = Date()
    if !force, let lastPrefixHealthCheck,
       now.timeIntervalSince(lastPrefixHealthCheck) < prefixHealthCheckInterval {
      return
    }
    lastPrefixHealthCheck = now
    prefixHealthReports = WinePrefixHealthChecker.inspectAllDiscoveredPrefixes(
      crossOverBottlesDirectory: WinePrefixHealthChecker.defaultCrossOverBottlesDirectory(),
      registryURL: WinePrefixRegistry.defaultRegistryURL(),
      expectedBridgeSha256: bundledBridgeSource?.bridgeDllSha256
    )
  }

  @objc private func selectAndInstallWinePrefix() {
    guard let source = bundledBridgeSource else { return }

    NSApp.activate(ignoringOtherApps: true)

    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = false
    panel.showsHiddenFiles = true
    panel.message =
      "Select a Wine prefix folder (containing drive_c/windows/system32) or a Wineskin/Kegworks .app wrapper."
    panel.prompt = "Select Prefix"
    guard panel.runModal() == .OK, let selectedURL = panel.url else { return }

    guard let resolvedURL = WinePrefixBridgeInstaller.resolvePrefixURL(from: selectedURL) else {
      let alert = NSAlert()
      alert.messageText = "Not a Valid Wine Prefix"
      alert.informativeText =
        "Selected path does not contain drive_c/windows/system32:\n\(selectedURL.path)"
      alert.alertStyle = .warning
      alert.runModal()
      return
    }

    let alreadyInstalled = WinePrefixHealthChecker.inspectPrefix(at: resolvedURL).isInstalled
    presentInstallConfirmationAndApply(
      prefixURL: resolvedURL,
      source: source,
      isReinstall: alreadyInstalled
    )
  }

  @objc private func confirmInstallOrReinstallBridge(_ sender: NSMenuItem) {
    guard let prefixPath = sender.representedObject as? String,
          let source = bundledBridgeSource else { return }

    NSApp.activate(ignoringOtherApps: true)
    presentInstallConfirmationAndApply(
      prefixURL: URL(fileURLWithPath: prefixPath, isDirectory: true),
      source: source,
      isReinstall: sender.tag == 1
    )
  }

  private func presentInstallConfirmationAndApply(
    prefixURL: URL,
    source: BundledBridgeDLLSource,
    isReinstall: Bool
  ) {
    let plan: WinePrefixInstallPlan
    do {
      plan = try WinePrefixBridgeInstaller.makeInstallPlan(
        prefixURL: prefixURL,
        source: source
      )
    } catch {
      let alert = NSAlert()
      alert.messageText = isReinstall
        ? "Failed to Prepare Bridge Reinstall"
        : "Failed to Prepare Bridge Installation"
      alert.informativeText = error.localizedDescription
      alert.alertStyle = .warning
      alert.runModal()
      return
    }

    let confirmation = NSAlert()
    confirmation.messageText = isReinstall
      ? "Reinstall MacXInput Bridge in \"\(plan.prefixName)\"?"
      : "Install MacXInput Bridge in \"\(plan.prefixName)\"?"
    confirmation.informativeText = plan.confirmationSummary
    confirmation.alertStyle = .warning
    confirmation.addButton(withTitle: isReinstall ? "Reinstall Bridge" : "Install Bridge")
    confirmation.addButton(withTitle: "Cancel")
    guard confirmation.runModal() == .alertFirstButtonReturn else { return }

    do {
      let postReport = try WinePrefixBridgeInstaller.apply(plan)
      refreshPrefixHealth(force: true)
      updateStatusIcon()
      if postReport.isHealthy {
        let alert = NSAlert()
        alert.messageText = isReinstall
          ? "MacXInput Bridge Reinstalled"
          : "MacXInput Bridge Installed"
        let actionWord = isReinstall ? "Reinstalled" : "Installed"
        alert.informativeText =
          "\(actionWord) the MacXInput bridge in:\n\(postReport.prefixPath)\n\nRestart Wine/CrossOver and any running games for the changes to take effect."
        alert.alertStyle = .informational
        alert.runModal()
      } else {
        let alert = NSAlert()
        alert.messageText = isReinstall
          ? "Bridge Reinstall Completed with Issues"
          : "Bridge Install Completed with Issues"
        alert.informativeText = postReport.summary
        alert.alertStyle = .warning
        alert.runModal()
      }
    } catch {
      let alert = NSAlert()
      alert.messageText = isReinstall
        ? "Failed to Reinstall Bridge"
        : "Failed to Install Bridge"
      alert.informativeText = error.localizedDescription
      alert.alertStyle = .warning
      alert.runModal()
    }
  }

  @objc private func confirmUninstallBridge(_ sender: NSMenuItem) {
    guard let prefixPath = sender.representedObject as? String else { return }

    NSApp.activate(ignoringOtherApps: true)

    let plan: WinePrefixUninstallPlan
    do {
      plan = try WinePrefixBridgeInstaller.makeUninstallPlan(
        prefixURL: URL(fileURLWithPath: prefixPath, isDirectory: true)
      )
    } catch {
      let alert = NSAlert()
      alert.messageText = "Failed to Prepare Bridge Uninstall"
      alert.informativeText = error.localizedDescription
      alert.alertStyle = .warning
      alert.runModal()
      return
    }

    let confirmation = NSAlert()
    confirmation.messageText = "Uninstall MacXInput Bridge from \"\(plan.prefixName)\"?"
    confirmation.informativeText = plan.confirmationSummary
    confirmation.alertStyle = .warning
    confirmation.addButton(withTitle: "Uninstall Bridge")
    confirmation.addButton(withTitle: "Cancel")
    guard confirmation.runModal() == .alertFirstButtonReturn else { return }

    do {
      let postReport = try WinePrefixBridgeInstaller.apply(plan)
      refreshPrefixHealth(force: true)
      updateStatusIcon()
      let alert = NSAlert()
      alert.messageText = "MacXInput Bridge Uninstalled"
      alert.informativeText =
        "Uninstalled the MacXInput bridge from:\n\(postReport.prefixPath)\n\nRestart Wine/CrossOver and any running games for the changes to take effect."
      alert.alertStyle = .informational
      alert.runModal()
    } catch {
      let alert = NSAlert()
      alert.messageText = "Failed to Uninstall Bridge"
      alert.informativeText = error.localizedDescription
      alert.alertStyle = .warning
      alert.runModal()
    }
  }

  @objc private func toggleGlobalEnabled() {
    manager.setGlobalEnabled(!globalEnabled)
  }

  @objc private func selectControllerMode(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? ControllerID else { return }
    let mode: OutputMode = sender.tag == 1 ? .wineXInput : .keyboard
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

  @objc private func selectPlayerSlotRoute(_ sender: NSMenuItem) {
    guard let selection = sender.representedObject as? PlayerSlotRouteSelection else { return }
    manager.setPlayerSlotRoute(selection.route, forPlayerSlot: selection.playerSlot)
  }

  @objc private func selectSlotPriority(_ sender: NSMenuItem) {
    manager.setSlotPriority(sender.tag == 1 ? .wineNativeFirst : .macXInputFirst)
  }

  @objc private func toggleAutoReassignSlots() {
    manager.setAutoReassignSlots(!(manager.autoReassignSlots))
  }

  @objc private func resetAutoSlots() {
    manager.resetAutoSlots()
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

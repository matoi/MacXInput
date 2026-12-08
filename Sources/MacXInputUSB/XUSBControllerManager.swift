import Foundation
import IOKit
import MacXInputCore
import os

/// Unique identifier for a connected USB X-Input controller interface.
public struct ControllerID: Hashable, Sendable, CustomStringConvertible {
  public let locationID: UInt32
  public let interfaceNumber: UInt8

  public init(locationID: UInt32, interfaceNumber: UInt8) {
    self.locationID = locationID
    self.interfaceNumber = interfaceNumber
  }

  public init(device: XUSBDeviceInfo) {
    self.locationID = device.locationID
    self.interfaceNumber = device.interfaceNumber
  }

  public var description: String {
    String(format: "0x%08X:%u", locationID, interfaceNumber)
  }
}

/// Output backend mode for an individual controller.
public enum OutputMode: String, Codable, Sendable, Equatable {
  case keyboard
  case crossoverXInput
}

/// Pure inactivity tracker used to auto-reset sticky slots when a Wine session ends.
///
/// A session becomes "active" once the DLL heartbeat is non-zero and changes. It becomes
/// inactive when the heartbeat has stayed unchanged for `inactivityThreshold` seconds, which
/// yields exactly one reset event per session.
public struct WineSessionActivityTracker: Equatable, Sendable {
  public let inactivityThreshold: TimeInterval

  private var lastHeartbeat: UInt32?
  private var lastChange: Date?
  private var sessionObservedActive = false
  private var didResetForSession = false

  public init(inactivityThreshold: TimeInterval = 3.0) {
    self.inactivityThreshold = inactivityThreshold
  }

  /// Returns `true` on the single tick that transitions an active session to inactive.
  public mutating func observe(heartbeat: UInt32, now: Date) -> Bool {
    if lastHeartbeat != heartbeat {
      lastHeartbeat = heartbeat
      lastChange = now
      if heartbeat != 0 {
        sessionObservedActive = true
        didResetForSession = false
      }
      return false
    }

    guard sessionObservedActive,
          !didResetForSession,
          heartbeat != 0,
          let lastChange
    else { return false }

    guard now.timeIntervalSince(lastChange) >= inactivityThreshold else { return false }
    didResetForSession = true
    sessionObservedActive = false
    return true
  }
}

/// Snapshot of a managed controller's state for UI display.
public struct ManagedControllerSnapshot: Equatable, Sendable {
  public let id: ControllerID
  public let vendorName: String
  public let productName: String
  public let vidPidString: String
  public let interfaceNumber: UInt8
  public let persistenceKey: String
  public let outputMode: OutputMode
  public let isEnabled: Bool
  public let playerSlot: Int?
  public let preferredPlayerSlot: Int?
  public let errorMessage: String?

  public var displayName: String {
    if let playerSlot {
      return "P\(playerSlot + 1): \(vendorName) \(productName) (\(vidPidString), if=\(interfaceNumber))"
    }
    return "\(vendorName) \(productName) (\(vidPidString), if=\(interfaceNumber))"
  }
}

/// Multi-controller manager with IOKit hotplug discovery and per-controller low-latency pipelines.
///
/// Each connected controller runs on its own `.userInteractive` USB queue and reads a lock-protected
/// boolean gate (`OSAllocatedUnfairLock`) so toggling output has nanosecond overhead and releases
/// held keys immediately on disable or disconnect.
///
/// Output mode is resolved independently per controller:
/// 1. An in-session override set through `setOutputMode(_:for:)`.
/// 2. The persisted `ControllerSettings` entry for the device's `persistenceKey`.
/// 3. `ControllerSettings.defaultOutputMode`.
public final class XUSBControllerManager: @unchecked Sendable {
  private final class Slot: @unchecked Sendable {
    let id: ControllerID
    let device: XUSBDeviceInfo
    let mode: OutputMode
    let enabledGate: OSAllocatedUnfairLock<Bool>
    let output: any XInputOutput
    let reader: XUSBReader
    let playerSlot: Int?
    let sessionToken: UInt64
    var individuallyEnabled: Bool

    init(
      id: ControllerID,
      device: XUSBDeviceInfo,
      mode: OutputMode,
      output: any XInputOutput,
      reader: XUSBReader,
      enabledGate: OSAllocatedUnfairLock<Bool>,
      individuallyEnabled: Bool,
      playerSlot: Int?,
      sessionToken: UInt64
    ) {
      self.id = id
      self.device = device
      self.mode = mode
      self.output = output
      self.reader = reader
      self.enabledGate = enabledGate
      self.individuallyEnabled = individuallyEnabled
      self.playerSlot = playerSlot
      self.sessionToken = sessionToken
    }
  }

  private struct State {
    var globalEnabled: Bool = true
    var profile: KeyboardProfile
    var settings: ControllerSettings
    var sharedMemory: SharedMemoryBridge?
    var playerSlots = PlayerSlotAllocator()
    var sessionOutputModes: [ControllerID: OutputMode] = [:]
    var slots: [ControllerID: Slot] = [:]
    var disabledDevices: [ControllerID: XUSBDeviceInfo] = [:]
    var disabledIDs: Set<ControllerID> = []
    var failedDevices: [ControllerID: (device: XUSBDeviceInfo, message: String)] = [:]
    var nextSessionToken: UInt64 = 0
  }

  private let state: OSAllocatedUnfairLock<State>
  private let settingsURL: URL
  private let keepSharedMemoryAlive: Bool
  private let hotplugQueue = DispatchQueue(label: "com.macxinput.hotplug", qos: .utility)
  private let onChange: @Sendable ([ManagedControllerSnapshot], Bool) -> Void
  private var notificationPort: IONotificationPortRef?
  private var matchedIterator: io_iterator_t = 0
  private var terminatedIterator: io_iterator_t = 0
  private var maintenanceTimer: DispatchSourceTimer?
  private var wineSessionTracker = WineSessionActivityTracker()
  private var isStarted = false

  public init(
    profile: KeyboardProfile = .fightingDefault,
    settings: ControllerSettings = ControllerSettings(),
    settingsURL: URL = ControllerSettings.defaultURL,
    keepSharedMemoryAlive: Bool = false,
    onChange: @escaping @Sendable ([ManagedControllerSnapshot], Bool) -> Void
  ) {
    var initialSettings = settings
    initialSettings.migrateLegacyPreferredPlayerSlots()
    self.state = OSAllocatedUnfairLock(
      initialState: State(profile: profile, settings: initialSettings)
    )
    self.settingsURL = settingsURL
    self.keepSharedMemoryAlive = keepSharedMemoryAlive
    self.onChange = onChange
  }

  deinit {
    stop()
  }

  public var isGlobalEnabled: Bool {
    state.withLock { $0.globalEnabled }
  }

  /// Default mode used for controllers without a persisted entry or session override.
  public var defaultOutputMode: OutputMode {
    state.withLock { $0.settings.defaultOutputMode }
  }

  public var slotPriority: SlotPriority {
    state.withLock { $0.settings.slotPriority }
  }

  /// `false` (default) keeps player slots latched to controllers across disconnects.
  public var autoReassignSlots: Bool {
    state.withLock { $0.settings.autoReassignSlots }
  }

  public func playerSlotRoute(for playerSlot: Int) -> PlayerSlotRoute {
    state.withLock { $0.settings.playerSlotRoute(forPlayerSlot: playerSlot) }
  }

  public func wineFeedback() -> WineFeedbackSnapshot {
    state.withLock { $0.sharedMemory?.wineFeedback() ?? WineFeedbackSnapshot() }
  }

  public func snapshots() -> [ManagedControllerSnapshot] {
    state.withLock { current in
      Self.buildSnapshots(from: current)
    }
  }

  /// Resolves the mode for a device, preferring a session override over persisted settings.
  public static func resolveOutputMode(
    for device: XUSBDeviceInfo,
    settings: ControllerSettings,
    sessionOverrides: [ControllerID: OutputMode]
  ) -> OutputMode {
    let id = ControllerID(device: device)
    if let override = sessionOverrides[id] {
      return override
    }
    return settings.outputMode(forPersistenceKey: device.persistenceKey)
  }

  /// Starts IOKit hotplug monitoring and attaches all currently connected X-Input controllers.
  public func start() {
    hotplugQueue.sync {
      guard !isStarted else { return }
      isStarted = true
      ensureSharedMemoryBridgeIfNeeded()
      startMaintenanceTimer()

      guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
        scanAndAttach()
        return
      }
      IONotificationPortSetDispatchQueue(port, hotplugQueue)
      self.notificationPort = port

      guard let matching = IOServiceMatching("IOUSBHostInterface") else {
        scanAndAttach()
        return
      }

      let refcon = Unmanaged.passUnretained(self).toOpaque()
      let callback: IOServiceMatchingCallback = { refcon, iterator in
        guard let refcon else { return }
        let manager = Unmanaged<XUSBControllerManager>.fromOpaque(refcon).takeUnretainedValue()
        manager.drainIterator(iterator)
        manager.scanAndAttach()
      }

      let kr = IOServiceAddMatchingNotification(
        port,
        kIOMatchedNotification,
        matching,
        callback,
        refcon,
        &matchedIterator
      )

      if kr == KERN_SUCCESS {
        drainIterator(matchedIterator)
      }

      // Terminated notifications prune unplugged `disabledDevices`/`failedDevices` immediately
      // and detach active slots even if the USB transfer pipeline only reported `kIOReturnAborted`.
      if let terminatedMatching = IOServiceMatching("IOUSBHostInterface") {
        let terminatedKR = IOServiceAddMatchingNotification(
          port,
          kIOTerminatedNotification,
          terminatedMatching,
          callback,
          refcon,
          &terminatedIterator
        )
        if terminatedKR == KERN_SUCCESS {
          drainIterator(terminatedIterator)
        }
      }
      scanAndAttach()
    }
  }

  /// Stops hotplug monitoring, releases all held keys, and closes every USB session.
  public func stop() {
    hotplugQueue.sync {
      guard isStarted else { return }
      isStarted = false

      maintenanceTimer?.cancel()
      maintenanceTimer = nil
      wineSessionTracker = WineSessionActivityTracker()

      if matchedIterator != 0 {
        IOObjectRelease(matchedIterator)
        matchedIterator = 0
      }
      if terminatedIterator != 0 {
        IOObjectRelease(terminatedIterator)
        terminatedIterator = 0
      }
      if let port = notificationPort {
        IONotificationPortDestroy(port)
        notificationPort = nil
      }

      let activeSlots: [Slot] = state.withLock { current in
        let list = Array(current.slots.values)
        current.slots.removeAll()
        current.disabledDevices.removeAll()
        current.playerSlots = PlayerSlotAllocator()
        current.failedDevices.removeAll()
        current.sharedMemory = nil
        return list
      }

      for slot in activeSlots {
        detach(slot)
      }
    }
  }

  private func startMaintenanceTimer() {
    guard maintenanceTimer == nil else { return }
    let timer = DispatchSource.makeTimerSource(queue: hotplugQueue)
    timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
    timer.setEventHandler { [weak self] in
      self?.runMaintenanceTick()
    }
    maintenanceTimer = timer
    timer.resume()
  }

  private func runMaintenanceTick() {
    let now = Date()
    let heartbeat: UInt32? = state.withLock { current in
      guard let bridge = current.sharedMemory else { return nil }
      bridge.bumpHostHeartbeat()
      return bridge.wineFeedback().heartbeat
    }
    guard let heartbeat else { return }
    if wineSessionTracker.observe(heartbeat: heartbeat, now: now) {
      performResetAutoSlots()
    }
  }

  /// Toggles global output on or off. Releases all held keys immediately when disabled.
  public func setGlobalEnabled(_ enabled: Bool) {
    let (slotsToRelease, snapshots): ([Slot], [ManagedControllerSnapshot]) =
      state.withLock { current in
        current.globalEnabled = enabled
        var toRelease: [Slot] = []
        for slot in current.slots.values {
          let effective = enabled && slot.individuallyEnabled
          slot.enabledGate.withLock { $0 = effective }
          if !effective {
            toRelease.append(slot)
          }
        }
        return (toRelease, Self.buildSnapshots(from: current))
      }

    for slot in slotsToRelease {
      slot.output.releaseAll()
    }
    onChange(snapshots, enabled)
  }

  /// Switches the output backend for a single controller without disturbing other controllers.
  ///
  /// Only the target controller's slot is stopped and re-attached. The shared memory bridge is
  /// maintained while at least one `.crossoverXInput` controller remains attached and is released
  /// as soon as the last one detaches.
  public func setOutputMode(_ mode: OutputMode, for id: ControllerID) {
    hotplugQueue.async { [weak self] in
      guard let self else { return }

      let action:
        (slotToDetach: Slot?, deviceToAttach: XUSBDeviceInfo?, settingsToSave: ControllerSettings?) =
          self.state.withLock { current in
            current.sessionOutputModes[id] = mode

            let device =
              current.slots[id]?.device ?? current.disabledDevices[id]
              ?? current.failedDevices[id]?.device
            if let device {
              current.settings.setOutputMode(mode, forPersistenceKey: device.persistenceKey)
            }

            var slotToDetach: Slot?
            var deviceToAttach: XUSBDeviceInfo?
            if let slot = current.slots[id] {
              if slot.mode != mode {
                current.slots.removeValue(forKey: id)
                current.playerSlots.release(id)
                current.failedDevices.removeValue(forKey: id)
                slotToDetach = slot
                deviceToAttach = slot.device
              }
            } else if current.disabledDevices[id] != nil {
              current.playerSlots.release(id)
            } else if let device {
              current.failedDevices.removeValue(forKey: id)
              deviceToAttach = device
            }

            return (
              slotToDetach,
              deviceToAttach,
              device == nil ? nil : current.settings
            )
          }

      if let slot = action.slotToDetach {
        self.detach(slot)
      }
      self.releaseSharedMemoryIfUnused()

      if let settings = action.settingsToSave {
        try? settings.save(to: self.settingsURL)
      }
      if let device = action.deviceToAttach {
        self.attach(device)
      }
      self.notifyChange()
    }
  }

  /// Toggles a single controller on or off without disturbing other connected controllers.
  ///
  /// Disabling a controller persists the disabled state and frees any occupied XInput player slot
  /// so other controllers can use it. Re-enabling re-attaches the controller and allocates a slot.
  public func setControllerEnabled(_ id: ControllerID, enabled: Bool) {
    hotplugQueue.async { [weak self] in
      guard let self else { return }

      let action:
        (
          slotToDetach: Slot?,
          deviceToAttach: XUSBDeviceInfo?,
          settingsToSave: ControllerSettings?
        ) = self.state.withLock { current in
          if enabled {
            current.disabledIDs.remove(id)
          } else {
            current.disabledIDs.insert(id)
          }

          let device =
            current.slots[id]?.device ?? current.disabledDevices[id]
            ?? current.failedDevices[id]?.device
          if let device {
            current.settings.setEnabled(enabled, forPersistenceKey: device.persistenceKey)
          }

          var slotToDetach: Slot?
          var deviceToAttach: XUSBDeviceInfo?

          if !enabled {
            if let slot = current.slots.removeValue(forKey: id) {
              current.playerSlots.release(id)
              current.disabledDevices[id] = slot.device
              slotToDetach = slot
            } else if let failed = current.failedDevices.removeValue(forKey: id) {
              current.playerSlots.release(id)
              current.disabledDevices[id] = failed.device
            }
          } else {
            if let paused = current.disabledDevices.removeValue(forKey: id) {
              deviceToAttach = paused
            } else if let slot = current.slots[id] {
              slot.individuallyEnabled = true
              let effective = current.globalEnabled
              slot.enabledGate.withLock { $0 = effective }
            } else if let failed = current.failedDevices.removeValue(forKey: id) {
              deviceToAttach = failed.device
            }
          }

          return (slotToDetach, deviceToAttach, device == nil ? nil : current.settings)
        }

      if let slot = action.slotToDetach {
        self.detach(slot)
      }
      self.releaseSharedMemoryIfUnused()

      if let settings = action.settingsToSave {
        try? settings.save(to: self.settingsURL)
      }
      if let device = action.deviceToAttach {
        self.attach(device)
      }
      self.notifyChange()
    }
  }

  /// Selects the source priority used to fill Auto player routes.
  public func setSlotPriority(_ priority: SlotPriority) {
    hotplugQueue.async { [weak self] in
      guard let self else { return }
      let settingsToSave = self.state.withLock { current in
        current.settings.slotPriority = priority
        current.sharedMemory?.bumpSlotResetEpoch()
        Self.synchronizeSharedMemoryRoutingLocked(&current)
        return current.settings
      }
      try? settingsToSave.save(to: self.settingsURL)
      self.notifyChange()
    }
  }

  /// Enables/disables dynamic player-slot reassignment (default: sticky/off).
  public func setAutoReassignSlots(_ enabled: Bool) {
    hotplugQueue.async { [weak self] in
      guard let self else { return }
      let settingsToSave = self.state.withLock { current in
        let wasEnabled = current.settings.autoReassignSlots
        current.settings.autoReassignSlots = enabled
        if enabled {
          current.playerSlots.clearAllReservations()
        } else if wasEnabled {
          // Rebuild ownership from active controllers so upcoming disconnects stay sticky.
          Self.rebuildStickyReservationsLocked(&current)
        }
        current.sharedMemory?.bumpSlotResetEpoch()
        Self.synchronizeSharedMemoryRoutingLocked(&current)
        return current.settings
      }
      try? settingsToSave.save(to: self.settingsURL)
      self.notifyChange()
    }
  }

  /// Replaces sticky reservations with the current active crossover assignments.
  private static func rebuildStickyReservationsLocked(_ current: inout State) {
    var activeOwners: [Int: String] = [:]
    for slot in current.slots.values where slot.mode == .crossoverXInput {
      if let playerSlot = slot.playerSlot {
        activeOwners[playerSlot] = slot.device.persistenceKey
      }
    }
    current.playerSlots.replaceReservations(activeOwners)
  }

  /// Clears reservations for disconnected controllers, keeping active controllers on their slots.
  public func resetAutoSlots() {
    hotplugQueue.async { [weak self] in
      self?.performResetAutoSlots()
    }
  }

  private func performResetAutoSlots() {
    state.withLock { current in
      current.playerSlots.clearDisconnectedReservations()
      current.sharedMemory?.bumpSlotResetEpoch()
      Self.synchronizeSharedMemoryRoutingLocked(&current)
    }
    notifyChange()
  }

  /// Assigns Auto, None, a MacXInput controller, or a Wine native index to P1...P4.
  public func setPlayerSlotRoute(_ route: PlayerSlotRoute, forPlayerSlot playerSlot: Int) {
    hotplugQueue.async { [weak self] in
      guard let self else { return }
      let settingsToSave = self.state.withLock { current in
        current.settings.setPlayerSlotRoute(route, forPlayerSlot: playerSlot)
        current.sharedMemory?.bumpSlotResetEpoch()
        Self.synchronizeSharedMemoryRoutingLocked(&current)
        return current.settings
      }
      self.rebuildCrossoverControllers()
      self.synchronizeSharedMemoryRouting()
      try? settingsToSave.save(to: self.settingsURL)
      self.notifyChange()
    }
  }

  /// Sets or clears (`nil` = Auto) the preferred XInput player slot (`0..<4`) for a controller.
  /// This is the controller-centric view of `setPlayerSlotRoute(_:forPlayerSlot:)`; both stay synchronized.
  public func setPreferredPlayerSlot(_ preferredSlot: Int?, for id: ControllerID) {
    hotplugQueue.async { [weak self] in
      guard let self else { return }
      let settingsToSave = self.state.withLock { current -> ControllerSettings? in
        let device =
          current.slots[id]?.device ?? current.disabledDevices[id]
          ?? current.failedDevices[id]?.device
        guard let device else { return nil }
        current.settings.setPreferredPlayerSlot(
          preferredSlot,
          forPersistenceKey: device.persistenceKey
        )
        current.sharedMemory?.bumpSlotResetEpoch()
        Self.synchronizeSharedMemoryRoutingLocked(&current)
        return current.settings
      }
      guard let settingsToSave else { return }
      self.rebuildCrossoverControllers()
      self.synchronizeSharedMemoryRouting()
      try? settingsToSave.save(to: self.settingsURL)
      self.notifyChange()
    }
  }

  /// Replaces the active keyboard profile and re-attaches only keyboard-mode controllers.
  ///
  /// Controllers currently using `.crossoverXInput` keep their USB sessions and player slots.
  public func reloadProfile(_ profile: KeyboardProfile) throws {
    // Validate compilation before tearing down active sessions.
    _ = try profile.compile()

    hotplugQueue.async { [weak self] in
      guard let self else { return }
      let keyboardSlots: [Slot] = self.state.withLock { current in
        current.profile = profile
        let targets = current.slots.values.filter { $0.mode == .keyboard }
        for slot in targets {
          current.slots.removeValue(forKey: slot.id)
        }
        return targets
      }

      for slot in keyboardSlots {
        self.detach(slot)
      }

      self.scanAndAttach()
    }
  }

  private func ensureSharedMemoryBridgeIfNeeded() {
    let needsBridge = state.withLock {
      $0.sharedMemory == nil && (keepSharedMemoryAlive || !$0.playerSlots.usedSlots.isEmpty)
    }
    guard needsBridge, let bridge = try? SharedMemoryBridge() else { return }
    state.withLock { current in
      if current.sharedMemory == nil {
        current.sharedMemory = bridge
        bridge.bumpHostHeartbeat()
      }
      Self.synchronizeSharedMemoryRoutingLocked(&current)
    }
  }

  private func synchronizeSharedMemoryRouting() {
    state.withLock { current in
      Self.synchronizeSharedMemoryRoutingLocked(&current)
    }
  }

  private static func synchronizeSharedMemoryRoutingLocked(_ current: inout State) {
    guard let bridge = current.sharedMemory else { return }
    var flags: UInt32 = 0
    if current.settings.slotPriority == .wineNativeFirst {
      flags |= SharedMemoryLayout.winePriorityFlag
    }
    if current.settings.autoReassignSlots {
      flags |= SharedMemoryLayout.autoReassignFlag
    }
    bridge.setFlags(flags)

    var sourceSlotByPersistenceKey: [String: Int] = [:]
    for slot in current.slots.values where slot.mode == .crossoverXInput {
      guard let sourceSlot = slot.playerSlot else { continue }
      let key = slot.device.persistenceKey
      if let existing = sourceSlotByPersistenceKey[key] {
        sourceSlotByPersistenceKey[key] = min(existing, sourceSlot)
      } else {
        sourceSlotByPersistenceKey[key] = sourceSlot
      }
    }

    for playerSlot in 0..<SharedMemoryLayout.maxSlots {
      let route = current.settings.playerSlotRoute(forPlayerSlot: playerSlot)
      let routeSpec: SharedSlotRouteSpec
      switch route {
      case .auto:
        routeSpec = .auto
      case .none:
        routeSpec = .none
      case .wineNative(let wineSlot):
        routeSpec = .wine(wineSlot)
      case .macXInput(let persistenceKey):
        if let sourceSlot = sourceSlotByPersistenceKey[persistenceKey] {
          routeSpec = .shm(sourceSlot)
        } else {
          // Keep an explicitly selected device disabled until that device is available.
          routeSpec = .none
        }
      }
      bridge.setRouteSpec(routeSpec, for: playerSlot)
    }
  }

  private func rebuildCrossoverControllers() {
    let removed = state.withLock { current in
      let targets = current.slots.values.filter { $0.mode == .crossoverXInput }
      for slot in targets {
        current.slots.removeValue(forKey: slot.id)
      }
      // Preserve sticky reservations so active/reconnecting devices keep their source slots.
      current.playerSlots = PlayerSlotAllocator(
        stickyReservations: current.playerSlots.stickyReservations
      )
      return targets
    }
    for slot in removed {
      detach(slot)
    }

    let settings = state.withLock { $0.settings }
    let ordered = removed.sorted {
      let left = settings.preferredPlayerSlot(forPersistenceKey: $0.device.persistenceKey)
      let right = settings.preferredPlayerSlot(forPersistenceKey: $1.device.persistenceKey)
      if left != right {
        return (left ?? Int.max) < (right ?? Int.max)
      }
      if $0.id.locationID != $1.id.locationID {
        return $0.id.locationID < $1.id.locationID
      }
      return $0.id.interfaceNumber < $1.id.interfaceNumber
    }
    for slot in ordered {
      attach(slot.device)
    }
    releaseSharedMemoryIfUnused()
  }

  private func drainIterator(_ iterator: io_iterator_t) {
    while case let service = IOIteratorNext(iterator), service != 0 {
      IOObjectRelease(service)
    }
  }

  private func scanAndAttach() {
    let discovered = XUSBDeviceDiscovery.listDevices()
    let discoveredIDs = Set(discovered.map(ControllerID.init(device:)))

    // Prune stale entries and tear down sessions whose device vanished or whose reader
    // already stopped (a rapid same-port unplug/replug re-attaches these below).
    let staleSlots: [Slot] = state.withLock { current in
      current.failedDevices = current.failedDevices.filter { discoveredIDs.contains($0.key) }
      current.disabledDevices = current.disabledDevices.filter { discoveredIDs.contains($0.key) }
      let staleIDs = current.slots.keys.filter { id in
        guard let slot = current.slots[id] else { return false }
        return !discoveredIDs.contains(id) || !slot.reader.isActive
      }
      var removed: [Slot] = []
      for id in staleIDs {
        guard let slot = current.slots.removeValue(forKey: id) else { continue }
        current.failedDevices.removeValue(forKey: id)
        if slot.mode == .crossoverXInput && !current.settings.autoReassignSlots {
          // Sticky: the disconnected controller keeps its source slot reserved.
          current.playerSlots.releaseLeavingReservation(id)
        } else {
          current.playerSlots.release(id)
        }
        removed.append(slot)
      }
      return removed
    }
    for slot in staleSlots {
      detach(slot)
    }

    for device in discovered {
      let id = ControllerID(device: device)
      let alreadyManaged = state.withLock {
        $0.slots[id] != nil || $0.disabledDevices[id] != nil
      }
      if alreadyManaged { continue }
      attach(device)
    }

    notifyChange()
  }

  private func attach(_ device: XUSBDeviceInfo, allowDisplace: Bool = true) {
    let id = ControllerID(device: device)
    let plan:
      (
        profile: KeyboardProfile, mode: OutputMode, globalEnabled: Bool,
        individuallyEnabled: Bool, preferredSlot: Int?, sticky: Bool,
        existingBridge: SharedMemoryBridge?
      ) = state.withLock { current in
        let mode = Self.resolveOutputMode(
          for: device,
          settings: current.settings,
          sessionOverrides: current.sessionOutputModes
        )
        let persistedEnabled = current.settings.isEnabled(forPersistenceKey: device.persistenceKey)
        let individuallyEnabled = persistedEnabled && !current.disabledIDs.contains(id)
        let preferredSlot = current.settings.preferredPlayerSlot(
          forPersistenceKey: device.persistenceKey
        )
        return (
          current.profile,
          mode,
          current.globalEnabled,
          individuallyEnabled,
          preferredSlot,
          !current.settings.autoReassignSlots,
          current.sharedMemory
        )
      }

    if !plan.individuallyEnabled {
      state.withLock { current in
        current.playerSlots.release(id)
        current.disabledDevices[id] = device
        current.failedDevices.removeValue(forKey: id)
      }
      releaseSharedMemoryIfUnused()
      return
    }

    var createdOutput: (any XInputOutput)?
    var displacedSlotToReattach: Slot?
    do {
      let output: any XInputOutput
      let assignedPlayerSlot: Int?

      switch plan.mode {
      case .keyboard:
        output = try KeyboardOutput(profile: plan.profile)
        assignedPlayerSlot = nil
      case .crossoverXInput:
        let bridge: SharedMemoryBridge
        if let existingBridge = plan.existingBridge {
          bridge = existingBridge
        } else {
          bridge = try SharedMemoryBridge()
        }

        let assignment: (slot: Int?, displacedSlot: Slot?) = state.withLock { current in
          let result: (slot: Int?, displacedID: ControllerID?)
          if plan.sticky {
            result = current.playerSlots.assignSticky(
              id,
              persistenceKey: device.persistenceKey,
              mode: .crossoverXInput,
              enabled: true,
              allowDisplace: false
            )
          } else {
            result = current.playerSlots.assign(
              id,
              mode: .crossoverXInput,
              enabled: true,
              preferredSlot: allowDisplace ? plan.preferredSlot : nil
            )
          }
          guard let slot = result.slot else {
            return (nil, nil)
          }
          if current.sharedMemory == nil {
            current.sharedMemory = bridge
            bridge.bumpHostHeartbeat()
          }
          let displaced = result.displacedID.flatMap { current.slots.removeValue(forKey: $0) }
          return (slot, displaced)
        }
        guard let playerSlot = assignment.slot else {
          throw XUSBTransportError.openFailed("All 4 XInput player slots are occupied")
        }
        if let displaced = assignment.displacedSlot {
          detach(displaced)
          displacedSlotToReattach = displaced
        }
        output = SharedMemoryOutput(bridge: bridge, slot: playerSlot)
        assignedPlayerSlot = playerSlot
      }
      createdOutput = output

      let effectiveEnabled = plan.globalEnabled && plan.individuallyEnabled
      let gate = OSAllocatedUnfairLock(initialState: effectiveEnabled)
      let sessionToken: UInt64 = state.withLock { current in
        current.nextSessionToken &+= 1
        return current.nextSessionToken
      }

      let reader = try XUSBReader(
        device: device,
        onReport: { state, timestamp in
          guard gate.withLock({ $0 }) else { return }
          output.handle(state, timestamp: timestamp)
        },
        onDisconnect: { [weak self] _ in
          self?.handleDisconnect(id: id, sessionToken: sessionToken)
        }
      )

      let slot = Slot(
        id: id,
        device: device,
        mode: plan.mode,
        output: output,
        reader: reader,
        enabledGate: gate,
        individuallyEnabled: plan.individuallyEnabled,
        playerSlot: assignedPlayerSlot,
        sessionToken: sessionToken
      )
      try reader.start(pipelineDepth: 4)
      state.withLock { current in
        current.slots[id] = slot
        current.disabledDevices.removeValue(forKey: id)
        current.failedDevices.removeValue(forKey: id)
        Self.synchronizeSharedMemoryRoutingLocked(&current)
      }
      if let displaced = displacedSlotToReattach {
        attach(displaced.device, allowDisplace: false)
      }
    } catch {
      createdOutput?.releaseAll()
      state.withLock { current in
        if plan.sticky {
          // A failed (re)attach keeps the sticky reservation for the next attempt.
          current.playerSlots.releaseLeavingReservation(id)
        } else {
          current.playerSlots.release(id)
        }
        if current.playerSlots.usedSlots.isEmpty && !self.keepSharedMemoryAlive {
          current.sharedMemory = nil
        }
        Self.synchronizeSharedMemoryRoutingLocked(&current)
        current.failedDevices[id] = (device: device, message: "\(error)")
      }
      if let displaced = displacedSlotToReattach {
        attach(displaced.device, allowDisplace: false)
      }
    }
  }

  private func detach(_ slot: Slot) {
    slot.enabledGate.withLock { $0 = false }
    slot.reader.stop()
    slot.output.releaseAll()
  }

  private func releaseSharedMemoryIfUnused() {
    let needsPersistentBridge = state.withLock { current in
      if current.playerSlots.usedSlots.isEmpty && !keepSharedMemoryAlive {
        current.sharedMemory = nil
      }
      Self.synchronizeSharedMemoryRoutingLocked(&current)
      return current.sharedMemory == nil && keepSharedMemoryAlive
    }
    if needsPersistentBridge {
      ensureSharedMemoryBridgeIfNeeded()
    }
  }

  private func handleDisconnect(id: ControllerID, sessionToken: UInt64) {
    hotplugQueue.async { [weak self] in
      guard let self else { return }
      let removed: Slot? = self.state.withLock { current in
        // Only remove the slot that belongs to the reader session reporting the disconnect.
        // A rapid unplug/replug may already have replaced it with a newer session.
        guard let slot = current.slots[id], slot.sessionToken == sessionToken else {
          return nil
        }
        current.failedDevices.removeValue(forKey: id)
        if slot.mode == .crossoverXInput && !current.settings.autoReassignSlots {
          // Keep the sticky reservation so the same physical controller reclaims its slot.
          current.playerSlots.releaseLeavingReservation(id)
        } else {
          current.playerSlots.release(id)
        }
        return current.slots.removeValue(forKey: id)
      }
      if let removed {
        self.detach(removed)
      }
      self.releaseSharedMemoryIfUnused()
      self.notifyChange()
    }
  }

  private func notifyChange() {
    let (snapshots, globalEnabled) = state.withLock { current in
      (Self.buildSnapshots(from: current), current.globalEnabled)
    }
    onChange(snapshots, globalEnabled)
  }

  private static func buildSnapshots(from current: State) -> [ManagedControllerSnapshot] {
    var list: [ManagedControllerSnapshot] = current.slots.values.map { slot in
      ManagedControllerSnapshot(
        id: slot.id,
        vendorName: slot.device.vendorName,
        productName: slot.device.productName,
        vidPidString: slot.device.vidPidString,
        interfaceNumber: slot.device.interfaceNumber,
        persistenceKey: slot.device.persistenceKey,
        outputMode: slot.mode,
        isEnabled: slot.individuallyEnabled,
        playerSlot: slot.playerSlot,
        preferredPlayerSlot: current.settings.preferredPlayerSlot(
          forPersistenceKey: slot.device.persistenceKey
        ),
        errorMessage: nil
      )
    }
    for (id, device) in current.disabledDevices where current.slots[id] == nil {
      let mode = resolveOutputMode(
        for: device,
        settings: current.settings,
        sessionOverrides: current.sessionOutputModes
      )
      list.append(
        ManagedControllerSnapshot(
          id: id,
          vendorName: device.vendorName,
          productName: device.productName,
          vidPidString: device.vidPidString,
          interfaceNumber: device.interfaceNumber,
          persistenceKey: device.persistenceKey,
          outputMode: mode,
          isEnabled: false,
          playerSlot: nil,
          preferredPlayerSlot: current.settings.preferredPlayerSlot(
            forPersistenceKey: device.persistenceKey
          ),
          errorMessage: nil
        )
      )
    }
    for (id, failure) in current.failedDevices
      where current.slots[id] == nil && current.disabledDevices[id] == nil
    {
      let mode = resolveOutputMode(
        for: failure.device,
        settings: current.settings,
        sessionOverrides: current.sessionOutputModes
      )
      list.append(
        ManagedControllerSnapshot(
          id: id,
          vendorName: failure.device.vendorName,
          productName: failure.device.productName,
          vidPidString: failure.device.vidPidString,
          interfaceNumber: failure.device.interfaceNumber,
          persistenceKey: failure.device.persistenceKey,
          outputMode: mode,
          isEnabled: false,
          playerSlot: nil,
          preferredPlayerSlot: current.settings.preferredPlayerSlot(
            forPersistenceKey: failure.device.persistenceKey
          ),
          errorMessage: failure.message
        )
      )
    }
    return list.sorted {
      if $0.id.locationID != $1.id.locationID {
        return $0.id.locationID < $1.id.locationID
      }
      return $0.id.interfaceNumber < $1.id.interfaceNumber
    }
  }
}

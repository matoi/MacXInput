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

/// Output backend mode for `XUSBControllerManager`.
public enum OutputMode: String, Sendable, Equatable {
  case keyboard
  case crossoverXInput
}

/// Snapshot of a managed controller's state for UI display.
public struct ManagedControllerSnapshot: Equatable, Sendable {
  public let id: ControllerID
  public let vendorName: String
  public let productName: String
  public let vidPidString: String
  public let isEnabled: Bool
  public let playerSlot: Int?
  public let errorMessage: String?

  public var displayName: String {
    if let playerSlot {
      return "P\(playerSlot + 1): \(vendorName) \(productName) (\(vidPidString))"
    }
    return "\(vendorName) \(productName) (\(vidPidString))"
  }
}

/// Multi-controller manager with IOKit hotplug discovery and per-controller low-latency pipelines.
///
/// Each connected controller runs on its own `.userInteractive` USB queue and reads a lock-protected
/// boolean gate (`OSAllocatedUnfairLock`) so toggling global or per-device output has nanosecond
/// overhead and releases held keys immediately on disable or disconnect.
public final class XUSBControllerManager: @unchecked Sendable {
  private final class Slot: @unchecked Sendable {
    let id: ControllerID
    let device: XUSBDeviceInfo
    let enabledGate: OSAllocatedUnfairLock<Bool>
    let output: any XInputOutput
    let reader: XUSBReader
    let playerSlot: Int?
    var individuallyEnabled: Bool

    init(
      id: ControllerID,
      device: XUSBDeviceInfo,
      output: any XInputOutput,
      reader: XUSBReader,
      enabledGate: OSAllocatedUnfairLock<Bool>,
      individuallyEnabled: Bool,
      playerSlot: Int?
    ) {
      self.id = id
      self.device = device
      self.output = output
      self.reader = reader
      self.enabledGate = enabledGate
      self.individuallyEnabled = individuallyEnabled
      self.playerSlot = playerSlot
    }
  }

  private struct State {
    var globalEnabled: Bool = true
    var outputMode: OutputMode = .keyboard
    var profile: KeyboardProfile
    var sharedMemory: SharedMemoryBridge?
    var slots: [ControllerID: Slot] = [:]
    var disabledIDs: Set<ControllerID> = []
    var failedDevices: [ControllerID: (device: XUSBDeviceInfo, message: String)] = [:]
  }

  private let state: OSAllocatedUnfairLock<State>
  private let hotplugQueue = DispatchQueue(label: "com.macxinput.hotplug", qos: .utility)
  private let onChange: @Sendable ([ManagedControllerSnapshot], Bool, OutputMode) -> Void
  private var notificationPort: IONotificationPortRef?
  private var matchedIterator: io_iterator_t = 0
  private var isStarted = false

  public init(
    profile: KeyboardProfile = .fightingDefault,
    outputMode: OutputMode = .keyboard,
    onChange: @escaping @Sendable ([ManagedControllerSnapshot], Bool, OutputMode) -> Void
  ) {
    self.state = OSAllocatedUnfairLock(initialState: State(outputMode: outputMode, profile: profile))
    self.onChange = onChange
  }

  deinit {
    stop()
  }

  public var isGlobalEnabled: Bool {
    state.withLock { $0.globalEnabled }
  }

  public var outputMode: OutputMode {
    state.withLock { $0.outputMode }
  }

  public func snapshots() -> [ManagedControllerSnapshot] {
    state.withLock { current in
      Self.buildSnapshots(from: current)
    }
  }

  /// Starts IOKit hotplug monitoring and attaches all currently connected X-Input controllers.
  public func start() {
    hotplugQueue.sync {
      guard !isStarted else { return }
      isStarted = true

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
      scanAndAttach()
    }
  }

  /// Stops hotplug monitoring, releases all held keys, and closes every USB session.
  public func stop() {
    hotplugQueue.sync {
      guard isStarted else { return }
      isStarted = false

      if matchedIterator != 0 {
        IOObjectRelease(matchedIterator)
        matchedIterator = 0
      }
      if let port = notificationPort {
        IONotificationPortDestroy(port)
        notificationPort = nil
      }

      let activeSlots: [Slot] = state.withLock { current in
        let list = Array(current.slots.values)
        current.slots.removeAll()
        current.failedDevices.removeAll()
        return list
      }

      for slot in activeSlots {
        slot.enabledGate.withLock { $0 = false }
        slot.reader.stop()
        slot.output.releaseAll()
      }
    }
  }

  /// Toggles global output on or off. Releases all held keys immediately when disabled.
  public func setGlobalEnabled(_ enabled: Bool) {
    let (slotsToRelease, snapshots, mode): ([Slot], [ManagedControllerSnapshot], OutputMode) =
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
        return (toRelease, Self.buildSnapshots(from: current), current.outputMode)
      }

    for slot in slotsToRelease {
      slot.output.releaseAll()
    }
    onChange(snapshots, enabled, mode)
  }

  /// Switches output backend between Keyboard (`CGEvent`) and CrossOver XInput (shared memory).
  public func setOutputMode(_ mode: OutputMode) {
    hotplugQueue.async { [weak self] in
      guard let self else { return }
      let oldSlots: [Slot] = self.state.withLock { current in
        guard current.outputMode != mode else { return [] }
        current.outputMode = mode
        if mode != .crossoverXInput {
          current.sharedMemory = nil
        }
        let list = Array(current.slots.values)
        current.slots.removeAll()
        current.failedDevices.removeAll()
        return list
      }

      for slot in oldSlots {
        slot.enabledGate.withLock { $0 = false }
        slot.reader.stop()
        slot.output.releaseAll()
      }

      self.scanAndAttach()
    }
  }

  /// Toggles a single controller on or off without disturbing other connected controllers.
  public func setControllerEnabled(_ id: ControllerID, enabled: Bool) {
    let (slotToRelease, snapshots, globalEnabled, mode):
      (Slot?, [ManagedControllerSnapshot], Bool, OutputMode) =
      state.withLock { current in
        if enabled {
          current.disabledIDs.remove(id)
        } else {
          current.disabledIDs.insert(id)
        }

        var releaseSlot: Slot?
        if let slot = current.slots[id] {
          slot.individuallyEnabled = enabled
          let effective = current.globalEnabled && enabled
          slot.enabledGate.withLock { $0 = effective }
          if !effective {
            releaseSlot = slot
          }
        }
        return (
          releaseSlot, Self.buildSnapshots(from: current), current.globalEnabled, current.outputMode
        )
      }

    slotToRelease?.output.releaseAll()
    onChange(snapshots, globalEnabled, mode)
  }

  /// Replaces the active keyboard profile and re-attaches controllers with the new bindings.
  public func reloadProfile(_ profile: KeyboardProfile) throws {
    // Validate compilation before tearing down active sessions.
    _ = try profile.compile()

    hotplugQueue.async { [weak self] in
      guard let self else { return }
      let oldSlots: [Slot] = self.state.withLock { current in
        current.profile = profile
        let list = Array(current.slots.values)
        current.slots.removeAll()
        current.failedDevices.removeAll()
        return list
      }

      for slot in oldSlots {
        slot.enabledGate.withLock { $0 = false }
        slot.reader.stop()
        slot.output.releaseAll()
      }

      self.scanAndAttach()
    }
  }

  private func drainIterator(_ iterator: io_iterator_t) {
    while case let service = IOIteratorNext(iterator), service != 0 {
      IOObjectRelease(service)
    }
  }

  private func scanAndAttach() {
    let discovered = XUSBDeviceDiscovery.listDevices()
    let discoveredIDs = Set(discovered.map(ControllerID.init(device:)))

    // Prune stale failure entries for devices that were unplugged.
    state.withLock { current in
      current.failedDevices = current.failedDevices.filter { discoveredIDs.contains($0.key) }
    }

    for device in discovered {
      let id = ControllerID(device: device)
      let alreadyManaged = state.withLock { $0.slots[id] != nil }
      if alreadyManaged { continue }

      let (profile, mode, globalEnabled, individuallyEnabled, existingBridge, usedPlayerSlots) =
        state.withLock { current in
          (
            current.profile,
            current.outputMode,
            current.globalEnabled,
            !current.disabledIDs.contains(id),
            current.sharedMemory,
            Set(current.slots.values.compactMap(\.playerSlot))
          )
        }

      do {
        let output: any XInputOutput
        let assignedPlayerSlot: Int?

        switch mode {
        case .keyboard:
          output = try KeyboardOutput(profile: profile)
          assignedPlayerSlot = nil
        case .crossoverXInput:
          let bridge: SharedMemoryBridge
          if let existingBridge {
            bridge = existingBridge
          } else {
            bridge = try SharedMemoryBridge()
            state.withLock { $0.sharedMemory = bridge }
          }
          guard let nextSlot = (0..<SharedMemoryLayout.maxSlots).first(where: { !usedPlayerSlots.contains($0) }) else {
            throw XUSBTransportError.openFailed("All 4 XInput player slots are occupied")
          }
          output = SharedMemoryOutput(bridge: bridge, slot: nextSlot)
          assignedPlayerSlot = nextSlot
        }

        let effectiveEnabled = globalEnabled && individuallyEnabled
        let gate = OSAllocatedUnfairLock(initialState: effectiveEnabled)

        let reader = try XUSBReader(
          device: device,
          onReport: { state, timestamp in
            guard gate.withLock({ $0 }) else { return }
            output.handle(state, timestamp: timestamp)
          },
          onDisconnect: { [weak self] _ in
            self?.handleDisconnect(id: id)
          }
        )

        let slot = Slot(
          id: id,
          device: device,
          output: output,
          reader: reader,
          enabledGate: gate,
          individuallyEnabled: individuallyEnabled,
          playerSlot: assignedPlayerSlot
        )
        try reader.start(pipelineDepth: 4)
        state.withLock { current in
          current.slots[id] = slot
          current.failedDevices.removeValue(forKey: id)
        }
      } catch {
        state.withLock { current in
          current.failedDevices[id] = (device: device, message: "\(error)")
        }
      }
    }

    notifyChange()
  }

  private func handleDisconnect(id: ControllerID) {
    hotplugQueue.async { [weak self] in
      guard let self else { return }
      let removed: Slot? = self.state.withLock { current in
        current.failedDevices.removeValue(forKey: id)
        return current.slots.removeValue(forKey: id)
      }
      if let removed {
        removed.enabledGate.withLock { $0 = false }
        removed.reader.stop()
        removed.output.releaseAll()
      }
      self.notifyChange()
    }
  }

  private func notifyChange() {
    let (snapshots, globalEnabled, mode) = state.withLock { current in
      (Self.buildSnapshots(from: current), current.globalEnabled, current.outputMode)
    }
    onChange(snapshots, globalEnabled, mode)
  }

  private static func buildSnapshots(from current: State) -> [ManagedControllerSnapshot] {
    var list: [ManagedControllerSnapshot] = current.slots.values.map { slot in
      ManagedControllerSnapshot(
        id: slot.id,
        vendorName: slot.device.vendorName,
        productName: slot.device.productName,
        vidPidString: slot.device.vidPidString,
        isEnabled: slot.individuallyEnabled,
        playerSlot: slot.playerSlot,
        errorMessage: nil
      )
    }
    for (id, failure) in current.failedDevices where current.slots[id] == nil {
      list.append(
        ManagedControllerSnapshot(
          id: id,
          vendorName: failure.device.vendorName,
          productName: failure.device.productName,
          vidPidString: failure.device.vidPidString,
          isEnabled: false,
          playerSlot: nil,
          errorMessage: failure.message
        )
      )
    }
    return list.sorted { $0.id.locationID < $1.id.locationID }
  }
}

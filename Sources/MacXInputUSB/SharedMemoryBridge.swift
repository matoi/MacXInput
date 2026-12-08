import Darwin
import Foundation
import MacXInputCore

/// Lock-free seqlock shared memory layout shared between macOS (`MacXInput`) and
/// the CrossOver/Wine `xinput1_4.dll` bridge (`Z:\tmp\macxinput.shm`).
///
/// Binary layout (little-endian, 144 bytes total):
/// - Header (16 bytes):
///   - 0..3: magic (`0x5049584D`, ASCII "MXIP")
///   - 4..7: version (`1`)
///   - 8..11: maxSlots (`4`)
///   - 12..15: flags
/// - Slots[0..3] (32 bytes each, starting at offset 16):
///   - +0..3: sequence (UInt32, seqlock: odd = writing, even = stable)
///   - +4..7: connected (UInt32, 1 = connected, 0 = disconnected)
///   - +8..11: packetNumber (UInt32, monotonic)
///   - +12..13: buttons (UInt16, XUSB / XINPUT_GAMEPAD.wButtons)
///   - +14: leftTrigger (UInt8)
///   - +15: rightTrigger (UInt8)
///   - +16..17: leftStickX (Int16)
///   - +18..19: leftStickY (Int16)
///   - +20..21: rightStickX (Int16)
///   - +22..23: rightStickY (Int16)
///   - +24..27: routeSpec (game-facing player slot routing)
///   - +28..31: wineFeedback (written only by the Windows bridge DLL)
public enum SharedMemoryLayout {
  public static let defaultPath = "/tmp/macxinput.shm"
  public static let magic: UInt32 = 0x5049_584D // "MXIP"
  public static let version: UInt32 = 1
  public static let maxSlots: Int = 4
  public static let headerSize: Int = 16
  public static let slotSize: Int = 32
  public static let totalSize: Int = headerSize + (maxSlots * slotSize)

  public static let headerFlagsOffset: Int = 12
  public static let slotRouteSpecOffset: Int = 24
  public static let slotWineFeedbackOffset: Int = 28
  public static let wineConnectedMaskOffset: Int = headerSize + slotWineFeedbackOffset
  public static let wineHeartbeatOffset: Int = headerSize + slotSize + slotWineFeedbackOffset

  /// Host -> DLL heartbeat stored in the otherwise unused `slots[2].wineFeedback` field.
  public static let hostHeartbeatOffset: Int =
    headerSize + (2 * slotSize) + slotWineFeedbackOffset
  /// Host -> DLL routing reset epoch stored in the otherwise unused `slots[3].wineFeedback` field.
  public static let slotResetEpochOffset: Int =
    headerSize + (3 * slotSize) + slotWineFeedbackOffset

  public static let winePriorityFlag: UInt32 = 0x0000_0001
  /// `0` keeps sticky/default assignment; `1` restores dynamic auto-reassignment.
  public static let autoReassignFlag: UInt32 = 0x0000_0002
  public static let routeAuto: UInt32 = 0
  public static let routeNone: UInt32 = 1
  public static let routeSHM: UInt32 = 2
  public static let routeWine: UInt32 = 3
  public static let routeKindMask: UInt32 = 0xFF
}

/// Strongly typed representation of the version-1 `SharedSlot.routeSpec` field.
public enum SharedSlotRouteSpec: Equatable, Sendable {
  case auto
  case none
  case shm(Int)
  case wine(Int)

  public init?(rawValue: UInt32) {
    let kind = rawValue & SharedMemoryLayout.routeKindMask
    let source = Int(rawValue >> 8)
    switch kind {
    case SharedMemoryLayout.routeAuto:
      guard rawValue == SharedMemoryLayout.routeAuto else { return nil }
      self = .auto
    case SharedMemoryLayout.routeNone:
      self = .none
    case SharedMemoryLayout.routeSHM:
      self = .shm(source)
    case SharedMemoryLayout.routeWine:
      self = .wine(source)
    default:
      return nil
    }
  }

  public var rawValue: UInt32 {
    switch self {
    case .auto:
      return SharedMemoryLayout.routeAuto
    case .none:
      return SharedMemoryLayout.routeNone
    case .shm(let source):
      return Self.encode(kind: SharedMemoryLayout.routeSHM, source: source)
    case .wine(let source):
      return Self.encode(kind: SharedMemoryLayout.routeWine, source: source)
    }
  }

  private static func encode(kind: UInt32, source: Int) -> UInt32 {
    guard source >= 0 && source <= 0x00FF_FFFF else {
      return SharedMemoryLayout.routeNone
    }
    return kind | (UInt32(source) << 8)
  }
}

/// Wine native controller feedback published by the Windows bridge DLL.
public struct WineFeedbackSnapshot: Equatable, Sendable {
  public let connectedMask: UInt32
  public let heartbeat: UInt32

  public init(connectedMask: UInt32 = 0, heartbeat: UInt32 = 0) {
    self.connectedMask = connectedMask & 0x0F
    self.heartbeat = heartbeat
  }

  public func isConnected(wineSlot: Int) -> Bool {
    guard wineSlot >= 0 && wineSlot < SharedMemoryLayout.maxSlots else { return false }
    return (connectedMask & (UInt32(1) << UInt32(wineSlot))) != 0
  }
}

/// Memory-mapped writer for `/tmp/macxinput.shm` supporting up to 4 concurrent XInput players.
public final class SharedMemoryBridge: @unchecked Sendable {
  private let fd: Int32
  private let basePointer: UnsafeMutableRawPointer
  private let path: String
  private var packetNumbers: [UInt32] = [0, 0, 0, 0]
  private let lock = NSLock()

  public init(path: String = SharedMemoryLayout.defaultPath) throws {
    self.path = path
    let permissions = S_IRUSR | S_IWUSR | S_IRGRP | S_IWGRP | S_IROTH | S_IWOTH
    let fd = open(path, O_RDWR | O_CREAT, permissions)
    guard fd >= 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    // CrossOver/Wine must be able to map the file read-write for native feedback.
    _ = fchmod(fd, permissions)

    if ftruncate(fd, off_t(SharedMemoryLayout.totalSize)) != 0 {
      let err = errno
      close(fd)
      throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
    }

    let mapped = mmap(
      nil,
      SharedMemoryLayout.totalSize,
      PROT_READ | PROT_WRITE,
      MAP_SHARED,
      fd,
      0
    )
    guard let mapped, mapped != MAP_FAILED else {
      let err = errno
      close(fd)
      throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
    }

    self.fd = fd
    self.basePointer = mapped

    // Initialize header and clear all 4 slots.
    memset(basePointer, 0, SharedMemoryLayout.totalSize)
    basePointer.storeBytes(of: SharedMemoryLayout.magic.littleEndian, toByteOffset: 0, as: UInt32.self)
    basePointer.storeBytes(of: SharedMemoryLayout.version.littleEndian, toByteOffset: 4, as: UInt32.self)
    basePointer.storeBytes(of: UInt32(SharedMemoryLayout.maxSlots).littleEndian, toByteOffset: 8, as: UInt32.self)
    basePointer.storeBytes(of: UInt32(0).littleEndian, toByteOffset: SharedMemoryLayout.headerFlagsOffset, as: UInt32.self)
    OSMemoryBarrier()
  }

  deinit {
    for slot in 0..<SharedMemoryLayout.maxSlots {
      disconnect(slot: slot)
    }
    munmap(basePointer, SharedMemoryLayout.totalSize)
    close(fd)
  }

  /// Header flags used by the Windows resolver.
  public var flags: UInt32 {
    get { readFlags() }
    set { setFlags(newValue) }
  }

  public func readFlags() -> UInt32 {
    lock.lock()
    defer { lock.unlock() }
    OSMemoryBarrier()
    return basePointer.load(fromByteOffset: SharedMemoryLayout.headerFlagsOffset, as: UInt32.self).littleEndian
  }

  public func setFlags(_ flags: UInt32) {
    lock.lock()
    basePointer.storeBytes(
      of: flags.littleEndian,
      toByteOffset: SharedMemoryLayout.headerFlagsOffset,
      as: UInt32.self
    )
    OSMemoryBarrier()
    lock.unlock()
  }

  /// Advances the host liveness heartbeat, wrapping `UInt32.max` back to `1` so `0` always
  /// means "the host has not published a heartbeat yet".
  public func bumpHostHeartbeat() {
    lock.lock()
    let current = basePointer.load(
      fromByteOffset: SharedMemoryLayout.hostHeartbeatOffset,
      as: UInt32.self
    ).littleEndian
    let next = current == UInt32.max ? UInt32(1) : current &+ 1
    basePointer.storeBytes(
      of: next.littleEndian,
      toByteOffset: SharedMemoryLayout.hostHeartbeatOffset,
      as: UInt32.self
    )
    OSMemoryBarrier()
    lock.unlock()
  }

  public func readHostHeartbeat() -> UInt32 {
    lock.lock()
    defer { lock.unlock() }
    OSMemoryBarrier()
    return basePointer.load(
      fromByteOffset: SharedMemoryLayout.hostHeartbeatOffset,
      as: UInt32.self
    ).littleEndian
  }

  /// Signals the Windows bridge to drop its sticky assignment latch.
  public func bumpSlotResetEpoch() {
    lock.lock()
    let current = basePointer.load(
      fromByteOffset: SharedMemoryLayout.slotResetEpochOffset,
      as: UInt32.self
    ).littleEndian
    basePointer.storeBytes(
      of: (current &+ 1).littleEndian,
      toByteOffset: SharedMemoryLayout.slotResetEpochOffset,
      as: UInt32.self
    )
    OSMemoryBarrier()
    lock.unlock()
  }

  public func readSlotResetEpoch() -> UInt32 {
    lock.lock()
    defer { lock.unlock() }
    OSMemoryBarrier()
    return basePointer.load(
      fromByteOffset: SharedMemoryLayout.slotResetEpochOffset,
      as: UInt32.self
    ).littleEndian
  }

  /// Returns nil for an out-of-range slot or an unknown raw route kind.
  public func routeSpec(for slot: Int) -> SharedSlotRouteSpec? {
    guard slot >= 0 && slot < SharedMemoryLayout.maxSlots else { return nil }
    lock.lock()
    defer { lock.unlock() }
    OSMemoryBarrier()
    let rawValue = basePointer.load(
      fromByteOffset: Self.slotOffset(for: slot) + SharedMemoryLayout.slotRouteSpecOffset,
      as: UInt32.self
    ).littleEndian
    return SharedSlotRouteSpec(rawValue: rawValue)
  }

  /// Invalid player slots are ignored. Source indices are validated by the C resolver.
  public func setRouteSpec(_ routeSpec: SharedSlotRouteSpec, for slot: Int) {
    guard slot >= 0 && slot < SharedMemoryLayout.maxSlots else { return }
    lock.lock()
    basePointer.storeBytes(
      of: routeSpec.rawValue.littleEndian,
      toByteOffset: Self.slotOffset(for: slot) + SharedMemoryLayout.slotRouteSpecOffset,
      as: UInt32.self
    )
    OSMemoryBarrier()
    lock.unlock()
  }

  /// Reads the two DLL-owned feedback fields without modifying the controller seqlocks.
  public func wineFeedback() -> WineFeedbackSnapshot {
    OSMemoryBarrier()
    let connectedMask = basePointer.load(
      fromByteOffset: SharedMemoryLayout.wineConnectedMaskOffset,
      as: UInt32.self
    ).littleEndian
    let heartbeat = basePointer.load(
      fromByteOffset: SharedMemoryLayout.wineHeartbeatOffset,
      as: UInt32.self
    ).littleEndian
    return WineFeedbackSnapshot(connectedMask: connectedMask, heartbeat: heartbeat)
  }

  /// Writes a controller state snapshot into `slot` (0..3) using a lock-free seqlock.
  /// This deliberately never touches `routeSpec` or the DLL-owned `wineFeedback` field.
  public func write(slot: Int, state: XInputState, connected: Bool = true) {
    guard slot >= 0 && slot < SharedMemoryLayout.maxSlots else { return }
    let offset = Self.slotOffset(for: slot)

    lock.lock()
    packetNumbers[slot] &+= 1
    let packetNumber = packetNumbers[slot]
    let seqPtr = basePointer.advanced(by: offset).assumingMemoryBound(to: UInt32.self)
    let currentSeq = seqPtr.pointee

    // Begin seqlock write (odd).
    seqPtr.pointee = (currentSeq &+ 1).littleEndian
    OSMemoryBarrier()

    basePointer.storeBytes(of: UInt32(connected ? 1 : 0).littleEndian, toByteOffset: offset + 4, as: UInt32.self)
    basePointer.storeBytes(of: packetNumber.littleEndian, toByteOffset: offset + 8, as: UInt32.self)
    basePointer.storeBytes(of: state.buttons.rawValue.littleEndian, toByteOffset: offset + 12, as: UInt16.self)
    basePointer.storeBytes(of: state.leftTrigger, toByteOffset: offset + 14, as: UInt8.self)
    basePointer.storeBytes(of: state.rightTrigger, toByteOffset: offset + 15, as: UInt8.self)
    basePointer.storeBytes(of: state.leftStickX.littleEndian, toByteOffset: offset + 16, as: Int16.self)
    basePointer.storeBytes(of: state.leftStickY.littleEndian, toByteOffset: offset + 18, as: Int16.self)
    basePointer.storeBytes(of: state.rightStickX.littleEndian, toByteOffset: offset + 20, as: Int16.self)
    basePointer.storeBytes(of: state.rightStickY.littleEndian, toByteOffset: offset + 22, as: Int16.self)

    // End seqlock write (even).
    OSMemoryBarrier()
    seqPtr.pointee = (currentSeq &+ 2).littleEndian
    lock.unlock()
  }

  /// Marks `slot` as disconnected and resets controls to neutral.
  public func disconnect(slot: Int) {
    write(slot: slot, state: .neutral, connected: false)
  }

  /// Reads back a slot (useful for diagnostics and unit tests).
  public func read(slot: Int) -> (connected: Bool, packetNumber: UInt32, state: XInputState)? {
    guard slot >= 0 && slot < SharedMemoryLayout.maxSlots else { return nil }
    let offset = Self.slotOffset(for: slot)

    for _ in 0..<8 {
      let seq1 = basePointer.load(fromByteOffset: offset, as: UInt32.self).littleEndian
      if (seq1 & 1) != 0 { continue }
      OSMemoryBarrier()

      let connected = basePointer.load(fromByteOffset: offset + 4, as: UInt32.self).littleEndian != 0
      let packetNumber = basePointer.load(fromByteOffset: offset + 8, as: UInt32.self).littleEndian
      let buttons = basePointer.load(fromByteOffset: offset + 12, as: UInt16.self).littleEndian
      let lt = basePointer.load(fromByteOffset: offset + 14, as: UInt8.self)
      let rt = basePointer.load(fromByteOffset: offset + 15, as: UInt8.self)
      let lx = basePointer.load(fromByteOffset: offset + 16, as: Int16.self).littleEndian
      let ly = basePointer.load(fromByteOffset: offset + 18, as: Int16.self).littleEndian
      let rx = basePointer.load(fromByteOffset: offset + 20, as: Int16.self).littleEndian
      let ry = basePointer.load(fromByteOffset: offset + 22, as: Int16.self).littleEndian

      OSMemoryBarrier()
      let seq2 = basePointer.load(fromByteOffset: offset, as: UInt32.self).littleEndian
      if seq1 == seq2 {
        return (
          connected: connected,
          packetNumber: packetNumber,
          state: XInputState(
            buttons: XInputButtons(rawValue: buttons),
            leftTrigger: lt,
            rightTrigger: rt,
            leftStickX: lx,
            leftStickY: ly,
            rightStickX: rx,
            rightStickY: ry
          )
        )
      }
    }
    return nil
  }

  private static func slotOffset(for slot: Int) -> Int {
    SharedMemoryLayout.headerSize + (slot * SharedMemoryLayout.slotSize)
  }
}

/// XInputOutput adapter that writes into a single player slot (0..3) of `SharedMemoryBridge`.
///
/// Deduplicates identical consecutive snapshots so high-polling controllers (e.g. 1000–3000 Hz)
/// only advance `dwPacketNumber` and touch the seqlock when input state actually changes.
public final class SharedMemoryOutput: XInputOutput {
  private let bridge: SharedMemoryBridge
  public let slot: Int
  private var lastState: XInputState?
  private var isConnected: Bool = false

  public init(bridge: SharedMemoryBridge, slot: Int) {
    self.bridge = bridge
    self.slot = slot
    bridge.write(slot: slot, state: .neutral, connected: true)
    self.lastState = .neutral
    self.isConnected = true
  }

  public func handle(_ state: XInputState, timestamp: UInt64) {
    if isConnected && lastState == state {
      return
    }
    bridge.write(slot: slot, state: state, connected: true)
    lastState = state
    isConnected = true
  }

  public func releaseAll() {
    bridge.disconnect(slot: slot)
    lastState = nil
    isConnected = false
  }
}

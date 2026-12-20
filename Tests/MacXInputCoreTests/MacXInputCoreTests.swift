import CryptoKit
import Foundation
import Testing
@testable import MacXInputCore
@testable import MacXInputUSB

@Suite("XUSBParser Equivalence & Boundary Tests")
struct XUSBParserTests {
  // Valid equivalence class: neutral 20-byte XUSB input report
  @Test("Parses neutral 20-byte XUSB input report")
  func parsesNeutralReport() {
    var packet = [UInt8](repeating: 0, count: 20)
    packet[0] = 0x00
    packet[1] = 0x14

    let state = XUSBParser.parse(packet)
    #expect(state == .neutral)
  }

  // Valid equivalence class: all buttons, max triggers, min/max signed 16-bit stick boundaries
  @Test("Parses button bits, trigger bounds, and signed stick extremes")
  func parsesButtonsAndBoundaryValues() {
    let packet: [UInt8] = [
      0x00, 0x14,
      0x15, 0xF3, // up(0) + left(2) + start(4) + lb(8) + rb(9) + a(12) + b(13) + x(14) + y(15)
      0xFF,       // LT = 255 (upper bound)
      0x01,       // RT = 1 (lower non-zero bound)
      0x00, 0x80, // LS X = -32768 (Int16.min)
      0xFF, 0x7F, // LS Y =  32767 (Int16.max)
      0xFF, 0xFF, // RS X = -1
      0x01, 0x00, // RS Y =  1
      0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    ]

    let state = XUSBParser.parse(packet)
    #expect(state != nil)
    #expect(state?.buttons.contains(.dpadUp) == true)
    #expect(state?.buttons.contains(.dpadLeft) == true)
    #expect(state?.buttons.contains(.dpadDown) == false)
    #expect(state?.buttons.contains(.start) == true)
    #expect(state?.buttons.contains(.leftShoulder) == true)
    #expect(state?.buttons.contains(.rightShoulder) == true)
    #expect(state?.buttons.contains(.a) == true)
    #expect(state?.buttons.contains(.b) == true)
    #expect(state?.buttons.contains(.x) == true)
    #expect(state?.buttons.contains(.y) == true)
    #expect(state?.leftTrigger == 255)
    #expect(state?.rightTrigger == 1)
    #expect(state?.leftStickX == Int16.min)
    #expect(state?.leftStickY == Int16.max)
    #expect(state?.rightStickX == -1)
    #expect(state?.rightStickY == 1)
  }

  // Boundary: packet longer than 20 bytes (trailing padding allowed)
  @Test("Accepts valid XUSB report with trailing bytes")
  func acceptsLongerPacket() {
    var packet = [UInt8](repeating: 0, count: 32)
    packet[0] = 0x00
    packet[1] = 0x14
    packet[3] = 0x10 // A button (bit 12)

    let state = XUSBParser.parse(packet)
    #expect(state?.buttons == [.a])
  }

  // Invalid equivalence class: short packet (19 bytes, 0 bytes)
  @Test("Rejects packets shorter than 20 bytes")
  func rejectsShortPackets() {
    #expect(XUSBParser.parse([]) == nil)
    var shortPacket = [UInt8](repeating: 0, count: 19)
    shortPacket[0] = 0x00
    shortPacket[1] = 0x14
    #expect(XUSBParser.parse(shortPacket) == nil)
  }

  // Invalid equivalence class: non-input report type or wrong length byte
  @Test("Rejects non-input XUSB reports such as LED status")
  func rejectsNonInputReports() {
    var ledStatus = [UInt8](repeating: 0, count: 20)
    ledStatus[0] = 0x01 // LED report
    ledStatus[1] = 0x03
    #expect(XUSBParser.parse(ledStatus) == nil)

    var badLength = [UInt8](repeating: 0, count: 20)
    badLength[0] = 0x00
    badLength[1] = 0x13
    #expect(XUSBParser.parse(badLength) == nil)
  }
}

@Suite("KeyboardProfile & DigitalState Tests")
struct KeyMapTests {
  @Test("Compiles fighting default profile cleanly")
  func compilesFightingDefault() throws {
    let compiled = try KeyboardProfile.fightingDefault.compile()
    #expect(compiled.count == KeyboardProfile.fightingDefault.bindings.count)
  }

  @Test("Applies trigger threshold boundary accurately")
  func triggerThresholdBoundary() {
    let below = XInputState(leftTrigger: 31, rightTrigger: 0)
    let exact = XInputState(leftTrigger: 32, rightTrigger: 32)

    let belowBits = DigitalState.from(state: below, triggerThreshold: 32).rawValue
    let exactBits = DigitalState.from(state: exact, triggerThreshold: 32).rawValue

    #expect((belowBits & DigitalState.bit(for: .leftTrigger)) == 0)
    #expect((exactBits & DigitalState.bit(for: .leftTrigger)) != 0)
    #expect((exactBits & DigitalState.bit(for: .rightTrigger)) != 0)
  }

  @Test("Rejects unknown control or key names")
  func rejectsInvalidMappingNames() {
    let badControl = KeyboardProfile(bindings: ["turbo": "a"])
    #expect(throws: KeyMapError.unknownControl("turbo")) {
      _ = try badControl.compile()
    }

    let badKey = KeyboardProfile(bindings: ["a": "nonexistent_key"])
    #expect(throws: KeyMapError.unknownKey("nonexistent_key")) {
      _ = try badKey.compile()
    }
  }

  @Test("Resolves raw hex keycodes")
  func resolvesHexKeyCode() {
    #expect(MacKeyCode.resolve("0x24") == 0x24)
    #expect(MacKeyCode.resolve("W") == 0x0D)
  }

  @Test("Maps left stick axes to D-pad across deadzone boundaries and Int16 extremes")
  func leftStickToDpadBoundaries() {
    let below = XInputState(leftStickX: 16383, leftStickY: -16383)
    let belowBits = DigitalState.from(state: below, leftStickAsDpad: true, stickDeadzone: 16384).rawValue
    #expect(belowBits == 0)

    let exactRightUp = XInputState(leftStickX: 16384, leftStickY: 16384)
    let exactBits = DigitalState.from(state: exactRightUp, leftStickAsDpad: true, stickDeadzone: 16384).rawValue
    #expect((exactBits & DigitalState.bit(for: .dpadRight)) != 0)
    #expect((exactBits & DigitalState.bit(for: .dpadUp)) != 0)
    #expect((exactBits & DigitalState.bit(for: .dpadLeft)) == 0)
    #expect((exactBits & DigitalState.bit(for: .dpadDown)) == 0)

    let extremeLeftDown = XInputState(leftStickX: Int16.min, leftStickY: Int16.min)
    let extremeBits = DigitalState.from(state: extremeLeftDown, leftStickAsDpad: true, stickDeadzone: 16384).rawValue
    #expect((extremeBits & DigitalState.bit(for: .dpadLeft)) != 0)
    #expect((extremeBits & DigitalState.bit(for: .dpadDown)) != 0)

    let disabledBits = DigitalState.from(state: extremeLeftDown, leftStickAsDpad: false, stickDeadzone: 16384).rawValue
    #expect(disabledBits == 0)
  }

  @Test("Decodes legacy keymap JSON without stick fields using defaults")
  func decodesLegacyKeymapJson() throws {
    let json = #"{"triggerThreshold": 40, "bindings": {"a": "j"}}"#
    let profile = try JSONDecoder().decode(KeyboardProfile.self, from: Data(json.utf8))
    #expect(profile.triggerThreshold == 40)
    #expect(profile.leftStickAsDpad == true)
    #expect(profile.stickDeadzone == 16384)
    #expect(profile.bindings == ["a": "j"])
  }
}

private func makeTestDevice(
  locationID: UInt32,
  interfaceNumber: UInt8 = 0,
  serialNumber: String? = nil
) -> XUSBDeviceInfo {
  XUSBDeviceInfo(
    index: 0,
    vendorID: 0x045E,
    productID: 0x028E,
    locationID: locationID,
    interfaceNumber: interfaceNumber,
    productName: "Test Controller",
    vendorName: "Microsoft",
    exclusiveOwner: nil,
    serialNumber: serialNumber
  )
}

@Suite("ControllerSettings & Persistence Tests")
struct ControllerSettingsTests {
  @Test("Builds persistence keys with and without serial numbers")
  func persistenceKeyGeneration() {
    let withSerial = makeTestDevice(locationID: 1, serialNumber: "ABC123")
    #expect(withSerial.persistenceKey == "045E:028E:if=0:sn=ABC123")

    let withoutSerial = makeTestDevice(locationID: 2, serialNumber: nil)
    #expect(withoutSerial.persistenceKey == "045E:028E:if=0")

    #expect(withSerial.serialNumber == "ABC123")
    #expect(withoutSerial.serialNumber == nil)

    // Boundary: empty / whitespace-only serials are treated as absent.
    let emptySerial = makeTestDevice(locationID: 3, serialNumber: "")
    let whitespaceSerial = makeTestDevice(locationID: 4, serialNumber: "   ")
    #expect(emptySerial.serialNumber == nil)
    #expect(emptySerial.persistenceKey == "045E:028E:if=0")
    #expect(whitespaceSerial.serialNumber == nil)
    #expect(whitespaceSerial.persistenceKey == "045E:028E:if=0")

    // Surrounding whitespace is trimmed.
    let paddedSerial = makeTestDevice(locationID: 5, serialNumber: "  ABC123 \n")
    #expect(paddedSerial.serialNumber == "ABC123")
    #expect(paddedSerial.persistenceKey == "045E:028E:if=0:sn=ABC123")
  }

  @Test("Round-trips multiple per-controller modes through JSON on disk")
  func settingsRoundTrip() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("macxinput-settings-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }

    let settings = ControllerSettings(
      defaultOutputMode: .keyboard,
      outputModes: [
        "045E:028E:if=0:sn=ABC123": .wineXInput,
        "045E:028E:if=0:sn=DEF456": .keyboard,
        "045E:028E:if=0": .wineXInput,
      ]
    )

    try settings.save(to: url)
    let loaded = try ControllerSettings.load(from: url)
    #expect(loaded == settings)
    #expect(loaded.outputMode(forPersistenceKey: "045E:028E:if=0:sn=ABC123") == .wineXInput)
    #expect(loaded.outputMode(forPersistenceKey: "045E:028E:if=0:sn=DEF456") == .keyboard)
  }

  @Test("Decodes minimal and partial JSON using defaults")
  func decodesLegacyOrMinimalJson() throws {
    let empty = try JSONDecoder().decode(ControllerSettings.self, from: Data("{}".utf8))
    #expect(empty.defaultOutputMode == .keyboard)
    #expect(empty.outputModes.isEmpty)

    let partial = try JSONDecoder().decode(
      ControllerSettings.self,
      from: Data(#"{"outputModes":{"045E:028E:if=0":"wineXInput"}}"#.utf8)
    )
    #expect(partial.defaultOutputMode == .keyboard)
    #expect(partial.outputModes["045E:028E:if=0"] == .wineXInput)

    let missingOutputModes = try JSONDecoder().decode(
      ControllerSettings.self,
      from: Data(#"{"defaultOutputMode":"wineXInput"}"#.utf8)
    )
    #expect(missingOutputModes.defaultOutputMode == .wineXInput)
    #expect(missingOutputModes.outputModes.isEmpty)
  }

  @Test("Throws on malformed JSON")
  func rejectsMalformedJson() {
    #expect(throws: (any Error).self) {
      try JSONDecoder().decode(ControllerSettings.self, from: Data("not-json".utf8))
    }
  }
}

@Suite("Per-Controller Output Mode Resolution Tests")
struct OutputModeResolutionTests {
  @Test("Prefers persisted mode, then default, then session override")
  func resolvesPersistedDefaultAndOverride() {
    let device = makeTestDevice(locationID: 7, serialNumber: "ABC123")
    let id = ControllerID(device: device)
    let key = device.persistenceKey

    let persisted = ControllerSettings(
      defaultOutputMode: .keyboard,
      outputModes: [key: .wineXInput]
    )
    #expect(
      XUSBControllerManager.resolveOutputMode(
        for: device,
        settings: persisted,
        sessionOverrides: [:]
      ) == .wineXInput
    )

    let defaultOnly = ControllerSettings(defaultOutputMode: .wineXInput)
    #expect(
      XUSBControllerManager.resolveOutputMode(
        for: device,
        settings: defaultOnly,
        sessionOverrides: [:]
      ) == .wineXInput
    )

    #expect(
      XUSBControllerManager.resolveOutputMode(
        for: device,
        settings: persisted,
        sessionOverrides: [id: .keyboard]
      ) == .keyboard
    )
  }

  @Test("Keeps independent session overrides for duplicate persistence keys")
  func duplicatePersistenceKeysStayIndependent() {
    let first = makeTestDevice(locationID: 1, serialNumber: "ABC123")
    let second = makeTestDevice(locationID: 2, serialNumber: "ABC123")
    #expect(first.persistenceKey == second.persistenceKey)

    let firstID = ControllerID(device: first)
    let secondID = ControllerID(device: second)
    let settings = ControllerSettings(
      defaultOutputMode: .keyboard,
      outputModes: [first.persistenceKey: .wineXInput]
    )
    let overrides: [ControllerID: OutputMode] = [firstID: .keyboard]

    #expect(
      XUSBControllerManager.resolveOutputMode(
        for: first,
        settings: settings,
        sessionOverrides: overrides
      ) == .keyboard
    )
    #expect(
      XUSBControllerManager.resolveOutputMode(
        for: second,
        settings: settings,
        sessionOverrides: overrides
      ) == .wineXInput
    )
  }
}

@Suite("Player Slot Allocation Tests")
struct PlayerSlotAllocatorTests {
  @Test("Allocates 0..3 only for crossover controllers and reclaims switched slots")
  func mixedModeAllocationAndReclaim() {
    var allocator = PlayerSlotAllocator()
    let ids = (0..<5).map { ControllerID(locationID: UInt32($0 + 1), interfaceNumber: 0) }

    for index in 0..<4 {
      #expect(allocator.assign(ids[index], mode: .wineXInput) == index)
    }
    #expect(allocator.usedSlots == Set(0..<4))

    // Boundary: a 5th crossover controller cannot be assigned.
    #expect(allocator.assign(ids[4], mode: .wineXInput) == nil)
    #expect(allocator.assignedSlot(for: ids[4]) == nil)

    // Switching one controller to keyboard frees its slot.
    #expect(allocator.assign(ids[0], mode: .keyboard) == nil)
    #expect(allocator.assignedSlot(for: ids[0]) == nil)
    #expect(allocator.usedSlots == Set(1..<4))

    // The waiting 5th controller can now reuse the freed slot.
    #expect(allocator.assign(ids[4], mode: .wineXInput) == 0)
    #expect(allocator.usedSlots == Set(0..<4))
  }

  @Test("Keyboard controllers never consume player slots")
  func keyboardDoesNotConsumeSlots() {
    var allocator = PlayerSlotAllocator()
    let keyboardID = ControllerID(locationID: 10, interfaceNumber: 0)
    let crossoverID = ControllerID(locationID: 11, interfaceNumber: 0)

    #expect(allocator.assign(keyboardID, mode: .keyboard) == nil)
    #expect(allocator.usedSlots.isEmpty)
    #expect(allocator.assign(crossoverID, mode: .wineXInput) == 0)
    #expect(allocator.assignedSlot(for: keyboardID) == nil)
  }

  @Test("Reassigning an already allocated crossover controller is idempotent")
  func repeatedAssignmentIsStable() {
    var allocator = PlayerSlotAllocator()
    let id = ControllerID(locationID: 20, interfaceNumber: 0)

    #expect(allocator.assign(id, mode: .wineXInput) == 0)
    #expect(allocator.assign(id, mode: .wineXInput) == 0)
    #expect(allocator.usedSlots == [0])
  }
}

@Suite("SharedMemoryBridge Seqlock & Boundary Tests")
struct SharedMemoryBridgeTests {
  @Test("Writes and reads back XInputState across 4 independent slots")
  func writesAndReadsAcrossSlots() throws {
    let tempPath = "/tmp/macxinput-test-\(UUID().uuidString).shm"
    defer { unlink(tempPath) }

    let bridge = try SharedMemoryBridge(path: tempPath)
    let state0 = XInputState(
      buttons: [.a, .dpadRight, .guide],
      leftTrigger: 120,
      rightTrigger: 255,
      leftStickX: Int16.min,
      leftStickY: Int16.max,
      rightStickX: -1234,
      rightStickY: 5678
    )
    let state3 = XInputState(buttons: [.x, .y])

    bridge.write(slot: 0, state: state0, connected: true)
    bridge.write(slot: 3, state: state3, connected: true)

    let read0 = bridge.read(slot: 0)
    let read1 = bridge.read(slot: 1)
    let read3 = bridge.read(slot: 3)

    #expect(read0?.connected == true)
    #expect(read0?.packetNumber == 1)
    #expect(read0?.state == state0)
    #expect(read1?.connected == false)
    #expect(read3?.connected == true)
    #expect(read3?.state == state3)

    bridge.disconnect(slot: 0)
    let afterDisconnect = bridge.read(slot: 0)
    #expect(afterDisconnect?.connected == false)
    #expect(afterDisconnect?.state == .neutral)
  }

  @Test("Ignores out-of-range player slots safely")
  func ignoresOutOfRangeSlots() throws {
    let tempPath = "/tmp/macxinput-test-\(UUID().uuidString).shm"
    defer { unlink(tempPath) }

    let bridge = try SharedMemoryBridge(path: tempPath)
    bridge.write(slot: -1, state: .neutral)
    bridge.write(slot: 4, state: .neutral)
    #expect(bridge.read(slot: -1) == nil)
    #expect(bridge.read(slot: 4) == nil)
  }

  @Test("SharedMemoryOutput deduplicates unchanged states and reconnects after releaseAll")
  func deduplicatesUnchangedStates() throws {
    let tempPath = "/tmp/macxinput-test-\(UUID().uuidString).shm"
    defer { unlink(tempPath) }

    let bridge = try SharedMemoryBridge(path: tempPath)
    let output = SharedMemoryOutput(bridge: bridge, slot: 1)

    let initial = bridge.read(slot: 1)
    #expect(initial?.connected == true)
    #expect(initial?.packetNumber == 1)

    // Repeated neutral reports must not advance packetNumber
    output.handle(.neutral, timestamp: 1)
    output.handle(.neutral, timestamp: 2)
    #expect(bridge.read(slot: 1)?.packetNumber == 1)

    // State transition must advance packetNumber once
    let pressed = XInputState(buttons: [.a])
    output.handle(pressed, timestamp: 3)
    output.handle(pressed, timestamp: 4)
    #expect(bridge.read(slot: 1)?.packetNumber == 2)
    #expect(bridge.read(slot: 1)?.state == pressed)

    // After releaseAll, even an identical state must reconnect the slot
    output.releaseAll()
    #expect(bridge.read(slot: 1)?.connected == false)
    output.handle(pressed, timestamp: 5)
    #expect(bridge.read(slot: 1)?.connected == true)
    #expect(bridge.read(slot: 1)?.state == pressed)
  }
}

@Suite("WinePrefixHealthChecker Tests")
struct WinePrefixHealthCheckerTests {
  private var fm: FileManager { .default }

  private func createBottle() throws -> URL {
    let bottle = fm.temporaryDirectory
      .appendingPathComponent("MacXInputBottleTests-\(UUID().uuidString)", isDirectory: true)
    try prepareBottle(at: bottle)
    return bottle
  }

  private func prepareBottle(at bottle: URL) throws {
    try fm.createDirectory(
      at: bottle.appendingPathComponent("drive_c/windows/system32", isDirectory: true),
      withIntermediateDirectories: true
    )
    let dosdevices = bottle.appendingPathComponent("dosdevices", isDirectory: true)
    try fm.createDirectory(at: dosdevices, withIntermediateDirectories: true)
    let zDrive = dosdevices.appendingPathComponent("z:")
    if !fm.fileExists(atPath: zDrive.path) && (try? fm.destinationOfSymbolicLink(atPath: zDrive.path)) == nil {
      try fm.createSymbolicLink(atPath: zDrive.path, withDestinationPath: "/")
    }
  }

  private func system32(_ bottle: URL) -> URL {
    bottle.appendingPathComponent("drive_c/windows/system32", isDirectory: true)
  }

  @discardableResult
  private func installLayout(at bottle: URL, mode: String) throws -> String {
    let bridgeContents = "BRIDGE"
    let bridgeSHA = Self.sha256(bridgeContents)
    for name in WinePrefixHealthChecker.bridgeDLLNames {
      try bridgeContents.write(
        to: system32(bottle).appendingPathComponent(name),
        atomically: true,
        encoding: .utf8
      )
    }

    let fallbackContents = "WINE_FALLBACK"
    let fallbackURL = system32(bottle).appendingPathComponent(WinePrefixHealthChecker.fallbackDLLName)
    var fallbackTarget: String?
    var fallbackSHA: String?

    switch mode {
    case "symlink":
      let source = bottle.appendingPathComponent("wine-xinput1_4.dll")
      try fallbackContents.write(to: source, atomically: true, encoding: .utf8)
      try fm.createSymbolicLink(atPath: fallbackURL.path, withDestinationPath: source.path)
      fallbackTarget = source.path
      fallbackSHA = Self.sha256(fallbackContents)
    case "copy":
      try fallbackContents.write(to: fallbackURL, atomically: true, encoding: .utf8)
      fallbackSHA = Self.sha256(fallbackContents)
    default:
      break
    }

    try writeManifest(
      at: bottle,
      bridgeSHA: bridgeSHA,
      mode: mode,
      target: fallbackTarget,
      fallbackSHA: fallbackSHA
    )
    try writeUserReg(at: bottle, overrides: WinePrefixHealthChecker.dllOverrideNames)
    return bridgeSHA
  }

  private func writeManifest(
    at bottle: URL,
    bridgeSHA: String,
    mode: String,
    target: String?,
    fallbackSHA: String?
  ) throws {
    let targetValue: Any = target.map { $0 as Any } ?? NSNull()
    let fallbackSHAValue: Any = fallbackSHA.map { $0 as Any } ?? NSNull()
    let object: [String: Any] = [
      "version": 1,
      "bridgeDllSha256": bridgeSHA,
      "fallbackMode": mode,
      "fallbackTarget": targetValue,
      "fallbackSha256": fallbackSHAValue,
    ]
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    try data.write(to: bottle.appendingPathComponent(WinePrefixHealthChecker.manifestName))
  }

  private func writeUserReg(at bottle: URL, overrides: [String]) throws {
    var lines = [
      "WINE REGISTRY Version 2",
      "",
      #"[Software\\Wine\\DllOverrides] 1700000000"#,
    ]
    lines.append(contentsOf: overrides.map { "\"\($0)\"=\"native,builtin\"" })
    try (lines.joined(separator: "\n") + "\n").write(
      to: bottle.appendingPathComponent("user.reg"),
      atomically: true,
      encoding: .utf8
    )
  }

  private static func sha256(_ string: String) -> String {
    SHA256.hash(data: Data(string.utf8))
      .map { String(format: "%02x", $0) }
      .joined()
  }

  @Test("Healthy symlink-mode bottle reports healthy")
  func healthySymlinkMode() throws {
    let bottle = try createBottle()
    defer { try? fm.removeItem(at: bottle) }
    try installLayout(at: bottle, mode: "symlink")

    let report = WinePrefixHealthChecker.inspectPrefix(at: bottle)
    #expect(report.status == .healthy)
    #expect(report.isInstalled)
    #expect(report.isHealthy)
    #expect(report.issues.isEmpty)
  }

  @Test("Healthy copy-mode bottle reports healthy")
  func healthyCopyMode() throws {
    let bottle = try createBottle()
    defer { try? fm.removeItem(at: bottle) }
    try installLayout(at: bottle, mode: "copy")

    let report = WinePrefixHealthChecker.inspectPrefix(at: bottle)
    #expect(report.status == .healthy)
  }

  @Test("None fallback mode does not require a fallback DLL")
  func noneFallbackMode() throws {
    let bottle = try createBottle()
    defer { try? fm.removeItem(at: bottle) }
    try installLayout(at: bottle, mode: "none")

    let report = WinePrefixHealthChecker.inspectPrefix(at: bottle)
    #expect(report.status == .healthy)
    #expect(!fm.fileExists(
      atPath: system32(bottle).appendingPathComponent(WinePrefixHealthChecker.fallbackDLLName).path
    ))
  }

  @Test("Bottle without metadata reports notInstalled")
  func notInstalled() throws {
    let bottle = try createBottle()
    defer { try? fm.removeItem(at: bottle) }

    let report = WinePrefixHealthChecker.inspectPrefix(at: bottle)
    #expect(report.status == .notInstalled)
    #expect(!report.isInstalled)
    #expect(!report.isHealthy)
    #expect(report.issues.isEmpty)
  }

  @Test("Modified bridge DLL is detected")
  func modifiedBridgeDLL() throws {
    let bottle = try createBottle()
    defer { try? fm.removeItem(at: bottle) }
    try installLayout(at: bottle, mode: "symlink")

    try "TAMPERED".write(
      to: system32(bottle).appendingPathComponent("xinput1_4.dll"),
      atomically: true,
      encoding: .utf8
    )

    let report = WinePrefixHealthChecker.inspectPrefix(at: bottle)
    #expect(report.issues.contains(.modifiedBridgeDLL("xinput1_4.dll")))
  }

  @Test("Missing bridge DLL is detected")
  func missingBridgeDLL() throws {
    let bottle = try createBottle()
    defer { try? fm.removeItem(at: bottle) }
    try installLayout(at: bottle, mode: "symlink")

    try fm.removeItem(at: system32(bottle).appendingPathComponent("xinput1_3.dll"))

    let report = WinePrefixHealthChecker.inspectPrefix(at: bottle)
    #expect(report.issues.contains(.missingBridgeDLL("xinput1_3.dll")))
  }

  @Test("Broken fallback symlink is detected")
  func brokenFallbackSymlink() throws {
    let bottle = try createBottle()
    defer { try? fm.removeItem(at: bottle) }
    try installLayout(at: bottle, mode: "symlink")

    try fm.removeItem(at: bottle.appendingPathComponent("wine-xinput1_4.dll"))

    let report = WinePrefixHealthChecker.inspectPrefix(at: bottle)
    #expect(report.issues.contains(.brokenFallbackSymlink(WinePrefixHealthChecker.fallbackDLLName)))
  }

  @Test("Missing fallback DLL is detected")
  func missingFallbackDLL() throws {
    let bottle = try createBottle()
    defer { try? fm.removeItem(at: bottle) }
    try installLayout(at: bottle, mode: "symlink")

    try fm.removeItem(
      at: system32(bottle).appendingPathComponent(WinePrefixHealthChecker.fallbackDLLName)
    )

    let report = WinePrefixHealthChecker.inspectPrefix(at: bottle)
    #expect(report.issues.contains(.missingFallbackDLL(WinePrefixHealthChecker.fallbackDLLName)))
  }

  @Test("Missing user.reg DllOverride is detected")
  func missingDllOverride() throws {
    let bottle = try createBottle()
    defer { try? fm.removeItem(at: bottle) }
    try installLayout(at: bottle, mode: "symlink")
    try writeUserReg(at: bottle, overrides: ["xinput1_4", "xinput1_3"])

    let report = WinePrefixHealthChecker.inspectPrefix(at: bottle)
    #expect(report.issues.contains(.missingDllOverride("xinput9_1_0")))
    #expect(!report.issues.contains(.missingDllOverride("xinput1_4")))
  }

  @Test("Invalid metadata JSON is reported as an issue")
  func invalidMetadataJSON() throws {
    let bottle = try createBottle()
    defer { try? fm.removeItem(at: bottle) }
    try "{ not valid json".write(
      to: bottle.appendingPathComponent(WinePrefixHealthChecker.manifestName),
      atomically: true,
      encoding: .utf8
    )

    let report = WinePrefixHealthChecker.inspectPrefix(at: bottle)
    #expect(report.isInstalled)
    #expect(!report.isHealthy)
    #expect(report.issues.contains { issue in
      if case .invalidMetadata = issue { return true }
      return false
    })
  }

  @Test("inspectAllInstalledBottles reports only bottles with metadata")
  func inspectAllInstalledPrefixes() throws {
    let root = fm.temporaryDirectory
      .appendingPathComponent("MacXInputBottleRoot-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: root) }

    let installed = root.appendingPathComponent("Installed", isDirectory: true)
    try prepareBottle(at: installed)
    try installLayout(at: installed, mode: "copy")

    let notInstalled = root.appendingPathComponent("NotInstalled", isDirectory: true)
    try prepareBottle(at: notInstalled)

    let registryURL = root.appendingPathComponent("registry.json")
    let reports = WinePrefixHealthChecker.inspectAllInstalledPrefixes(
      crossOverBottlesDirectory: root,
      registryURL: registryURL
    )
    #expect(reports.count == 1)
    #expect(reports.first?.prefixName == "Installed")
    #expect(reports.first?.status == .healthy)
  }
}

@Suite("ControllerSettings & PlayerSlotAllocator Extended Tests")
struct PlayerSlotAndPersistenceTests {
  @Test("Persists enabledStates and preferredPlayerSlots with legacy JSON compatibility")
  func persistsEnabledAndPreferredSlot() throws {
    // Legacy JSON without new keys must still decode cleanly
    let legacyJSON = Data(#"{"defaultOutputMode":"keyboard","outputModes":{"3507:000B:if=0":"wineXInput"}}"#.utf8)
    let legacy = try JSONDecoder().decode(ControllerSettings.self, from: legacyJSON)
    #expect(legacy.isEnabled(forPersistenceKey: "3507:000B:if=0") == true)
    #expect(legacy.preferredPlayerSlot(forPersistenceKey: "3507:000B:if=0") == nil)

    // Roundtrip with enabledStates and preferredPlayerSlots + boundary sanitization
    let tmpURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("macxinput-settings-test-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tmpURL) }

    var settings = ControllerSettings()
    settings.setOutputMode(.wineXInput, forPersistenceKey: "38D2:1013:if=3")
    settings.setEnabled(false, forPersistenceKey: "38D2:1013:if=3")
    settings.setPreferredPlayerSlot(0, forPersistenceKey: "38D2:1013:if=3")
    settings.setPreferredPlayerSlot(3, forPersistenceKey: "3507:000B:if=0")
    // Out-of-range boundaries must clear to Auto (nil)
    settings.setPreferredPlayerSlot(-1, forPersistenceKey: "bad-low")
    settings.setPreferredPlayerSlot(4, forPersistenceKey: "bad-high")
    try settings.save(to: tmpURL)

    let loaded = try ControllerSettings.load(from: tmpURL)
    #expect(loaded.isEnabled(forPersistenceKey: "38D2:1013:if=3") == false)
    #expect(loaded.isEnabled(forPersistenceKey: "3507:000B:if=0") == true)
    #expect(loaded.preferredPlayerSlot(forPersistenceKey: "38D2:1013:if=3") == 0)
    #expect(loaded.preferredPlayerSlot(forPersistenceKey: "3507:000B:if=0") == 3)
    #expect(loaded.preferredPlayerSlot(forPersistenceKey: "bad-low") == nil)
    #expect(loaded.preferredPlayerSlot(forPersistenceKey: "bad-high") == nil)
  }

  @Test("PlayerSlotAllocator supports disabled release, swap, push-to-free, and eviction when full")
  func slotAllocatorPreferredAndDisabled() {
    var allocator = PlayerSlotAllocator()
    let c0 = ControllerID(locationID: 1, interfaceNumber: 0)
    let c1 = ControllerID(locationID: 2, interfaceNumber: 3)
    let c2 = ControllerID(locationID: 3, interfaceNumber: 0)
    let c3 = ControllerID(locationID: 4, interfaceNumber: 0)
    let c4 = ControllerID(locationID: 5, interfaceNumber: 0)

    // Auto assigns 0 then 1
    #expect(allocator.assign(c0, mode: .wineXInput, enabled: true, preferredSlot: nil) == (0, nil))
    #expect(allocator.assign(c1, mode: .wineXInput, enabled: true, preferredSlot: nil) == (1, nil))

    // c1 requests P1 (slot 0) -> swaps with c0
    let swapResult = allocator.assign(c1, mode: .wineXInput, enabled: true, preferredSlot: 0)
    #expect(swapResult.slot == 0)
    #expect(swapResult.displacedID == c0)
    #expect(allocator.assignedSlot(for: c1) == 0)
    #expect(allocator.assignedSlot(for: c0) == 1)

    // Disabling c1 releases slot 0 immediately
    let disableResult = allocator.assign(c1, mode: .wineXInput, enabled: false, preferredSlot: 0)
    #expect(disableResult.slot == nil)
    #expect(allocator.assignedSlot(for: c1) == nil)
    #expect(allocator.assignedSlot(for: c0) == 1)

    // New controller c2 takes free slot 0
    #expect(allocator.assign(c2, mode: .wineXInput, enabled: true, preferredSlot: 0) == (0, nil))

    // c3 (no previous slot) requests slot 0 -> pushes c2 to lowest free slot (2)
    let pushResult = allocator.assign(c3, mode: .wineXInput, enabled: true, preferredSlot: 0)
    #expect(pushResult.slot == 0)
    #expect(pushResult.displacedID == c2)
    #expect(allocator.assignedSlot(for: c3) == 0)
    #expect(allocator.assignedSlot(for: c2) == 2)

    // Fill remaining slot 3 with c1
    #expect(allocator.assign(c1, mode: .wineXInput, enabled: true, preferredSlot: nil) == (3, nil))

    // All 4 slots full: Auto for c4 returns nil
    #expect(allocator.assign(c4, mode: .wineXInput, enabled: true, preferredSlot: nil) == (nil, nil))

    // Preferred slot 0 for c4 when full evicts c3
    let evictResult = allocator.assign(c4, mode: .wineXInput, enabled: true, preferredSlot: 0)
    #expect(evictResult.slot == 0)
    #expect(evictResult.displacedID == c3)
    #expect(allocator.assignedSlot(for: c4) == 0)
    #expect(allocator.assignedSlot(for: c3) == nil)
  }
}


@Suite("Shared Memory Routing ABI Tests")
struct SharedMemoryRoutingABITests {
  private func makeBridge() throws -> (SharedMemoryBridge, String) {
    let path = "/tmp/macxinput-test-\(UUID().uuidString).shm"
    return (try SharedMemoryBridge(path: path), path)
  }

  private func writeRawUInt32(_ value: UInt32, at offset: UInt64, path: String) throws {
    guard let handle = FileHandle(forWritingAtPath: path) else {
      throw POSIXError(.EIO)
    }
    defer { try? handle.close() }
    var littleEndian = value.littleEndian
    let data = withUnsafeBytes(of: &littleEndian) { Data($0) }
    handle.seek(toFileOffset: offset)
    handle.write(data)
    try handle.synchronize()
  }

  @Test("Flags and all route specs round-trip within the version-1 layout")
  func flagsAndRouteSpecsRoundTrip() throws {
    let (bridge, path) = try makeBridge()
    defer { unlink(path) }

    bridge.flags = SharedMemoryLayout.winePriorityFlag
    #expect(bridge.readFlags() == SharedMemoryLayout.winePriorityFlag)
    bridge.setFlags(0)
    #expect(bridge.flags == 0)

    let routes: [SharedSlotRouteSpec] = [.auto, .none, .shm(3), .wine(2)]
    for (slot, route) in routes.enumerated() {
      bridge.setRouteSpec(route, for: slot)
      #expect(bridge.routeSpec(for: slot) == route)
    }

    let attributes = try FileManager.default.attributesOfItem(atPath: path)
    let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
    #expect(permissions & 0o777 == 0o666)
  }

  @Test("Controller writes preserve route specs and DLL-owned Wine feedback")
  func stateWritesPreserveRoutingAndWineFeedback() throws {
    let (bridge, path) = try makeBridge()
    defer { unlink(path) }

    bridge.setRouteSpec(.wine(1), for: 0)
    bridge.setRouteSpec(.shm(2), for: 1)
    try writeRawUInt32(0b1010, at: UInt64(SharedMemoryLayout.wineConnectedMaskOffset), path: path)
    try writeRawUInt32(37, at: UInt64(SharedMemoryLayout.wineHeartbeatOffset), path: path)

    bridge.write(slot: 0, state: XInputState(buttons: [.a]), connected: true)
    bridge.write(slot: 1, state: XInputState(buttons: [.b]), connected: true)

    let feedback = bridge.wineFeedback()
    #expect(feedback.connectedMask == 0b1010)
    #expect(feedback.heartbeat == 37)
    #expect(feedback.isConnected(wineSlot: 1))
    #expect(!feedback.isConnected(wineSlot: 0))
    #expect(feedback.isConnected(wineSlot: 3))
    #expect(!feedback.isConnected(wineSlot: -1))
    #expect(!feedback.isConnected(wineSlot: 4))
    #expect(bridge.routeSpec(for: 0) == .wine(1))
    #expect(bridge.routeSpec(for: 1) == .shm(2))
  }

  @Test("Route APIs safely ignore out-of-range player slots")
  func routeSlotBoundaries() throws {
    let (bridge, path) = try makeBridge()
    defer { unlink(path) }

    bridge.setRouteSpec(.none, for: -1)
    bridge.setRouteSpec(.wine(0), for: 4)
    #expect(bridge.routeSpec(for: -1) == nil)
    #expect(bridge.routeSpec(for: 4) == nil)
  }
}

@Suite("Player Slot Route Settings & Swap Tests")
struct PlayerSlotRouteSettingsTests {
  private let keyA = "045E:028E:if=0:sn=A"
  private let keyB = "045E:028E:if=0:sn=B"

  @Test("Slot priority and string-keyed player routes round-trip through JSON")
  func routeSettingsJSONRoundTrip() throws {
    var settings = ControllerSettings(slotPriority: .wineNativeFirst)
    settings.setPlayerSlotRoute(.macXInput(persistenceKey: keyA), forPlayerSlot: 0)
    settings.setPlayerSlotRoute(.wineNative(3), forPlayerSlot: 1)
    settings.setPlayerSlotRoute(.none, forPlayerSlot: 2)
    settings.setPlayerSlotRoute(.auto, forPlayerSlot: 3)

    let data = try JSONEncoder().encode(settings)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let routes = try #require(object["playerSlotRoutes"] as? [String: Any])
    #expect(Set(routes.keys) == ["0", "1", "2"])
    #expect(object["slotPriority"] as? String == "wineNativeFirst")

    let decoded = try JSONDecoder().decode(ControllerSettings.self, from: data)
    #expect(decoded == settings)
    #expect(decoded.slotPriority == .wineNativeFirst)
    #expect(decoded.playerSlotRoute(forPlayerSlot: 0) == .macXInput(persistenceKey: keyA))
    #expect(decoded.playerSlotRoute(forPlayerSlot: 1) == .wineNative(3))
    #expect(decoded.playerSlotRoute(forPlayerSlot: 2) == .none)
    #expect(decoded.playerSlotRoute(forPlayerSlot: 3) == .auto)
  }

  @Test("Legacy empty JSON and preferences retain safe defaults and migrate")
  func legacySettingsRemainCompatible() throws {
    let empty = try JSONDecoder().decode(ControllerSettings.self, from: Data("{}".utf8))
    #expect(empty.slotPriority == .macXInputFirst)
    #expect(empty.playerSlotRoutes.isEmpty)
    #expect(empty.preferredPlayerSlots.isEmpty)

    var legacy = try JSONDecoder().decode(
      ControllerSettings.self,
      from: Data(#"{"preferredPlayerSlots":{"045E:028E:if=0:sn=B":1,"045E:028E:if=0:sn=A":0}}"#.utf8)
    )
    #expect(legacy.playerSlotRoutes.isEmpty)
    legacy.migrateLegacyPreferredPlayerSlots()
    #expect(legacy.playerSlotRoute(forPlayerSlot: 0) == .macXInput(persistenceKey: keyA))
    #expect(legacy.playerSlotRoute(forPlayerSlot: 1) == .macXInput(persistenceKey: keyB))
  }

  @Test("Out-of-range player and Wine slots are sanitized on decode and assignment")
  func routeSettingsSanitizeBoundaries() throws {
    let json = #"""
    {
      "playerSlotRoutes": {
        "0": {"type":"wineNative","wineSlot":4},
        "1": {"type":"wineNative","wineSlot":-1},
        "2": {"type":"wineNative","wineSlot":2},
        "4": {"type":"wineNative","wineSlot":0},
        "-1": {"type":"none"}
      }
    }
    """#
    let decoded = try JSONDecoder().decode(ControllerSettings.self, from: Data(json.utf8))
    #expect(decoded.playerSlotRoutes == [2: .wineNative(2)])
    #expect(decoded.playerSlotRoute(forPlayerSlot: -1) == .auto)
    #expect(decoded.playerSlotRoute(forPlayerSlot: 4) == .auto)

    var settings = ControllerSettings()
    for wineSlot in 0..<SharedMemoryLayout.maxSlots {
      settings.setPlayerSlotRoute(.wineNative(wineSlot), forPlayerSlot: wineSlot)
      #expect(settings.playerSlotRoute(forPlayerSlot: wineSlot) == .wineNative(wineSlot))
    }
    settings.setPlayerSlotRoute(.wineNative(4), forPlayerSlot: 0)
    settings.setPlayerSlotRoute(.wineNative(-1), forPlayerSlot: 1)
    settings.setPlayerSlotRoute(.none, forPlayerSlot: -1)
    settings.setPlayerSlotRoute(.none, forPlayerSlot: 4)
    #expect(settings.playerSlotRoutes == [2: .wineNative(2), 3: .wineNative(3)])
  }

  @Test("Mac and Wine assignments swap sources and clear preferred-slot conflicts")
  func routeAssignmentSwapAndConflictResolution() {
    var settings = ControllerSettings()
    settings.setPreferredPlayerSlot(0, forPersistenceKey: keyA)
    settings.setPreferredPlayerSlot(1, forPersistenceKey: keyB)
    #expect(settings.playerSlotRoute(forPlayerSlot: 0) == .macXInput(persistenceKey: keyA))
    #expect(settings.playerSlotRoute(forPlayerSlot: 1) == .macXInput(persistenceKey: keyB))

    // Moving B onto A's slot swaps the two controller routes and preferences.
    settings.setPreferredPlayerSlot(0, forPersistenceKey: keyB)
    #expect(settings.playerSlotRoute(forPlayerSlot: 0) == .macXInput(persistenceKey: keyB))
    #expect(settings.playerSlotRoute(forPlayerSlot: 1) == .macXInput(persistenceKey: keyA))
    #expect(settings.preferredPlayerSlot(forPersistenceKey: keyA) == 1)
    #expect(settings.preferredPlayerSlot(forPersistenceKey: keyB) == 0)

    // A Wine assignment evicts B and clears B's legacy preference.
    settings.setPlayerSlotRoute(.wineNative(2), forPlayerSlot: 0)
    #expect(settings.preferredPlayerSlot(forPersistenceKey: keyB) == nil)
    #expect(settings.preferredPlayerSlot(forPersistenceKey: keyA) == 1)

    // Moving Wine 2 to P3 clears its old Auto slot rather than duplicating the source.
    settings.setPlayerSlotRoute(.wineNative(2), forPlayerSlot: 2)
    #expect(settings.playerSlotRoute(forPlayerSlot: 0) == .auto)
    #expect(settings.playerSlotRoute(forPlayerSlot: 2) == .wineNative(2))

    // Moving A onto Wine 2 swaps unlike source kinds and updates A's preference.
    settings.setPlayerSlotRoute(.macXInput(persistenceKey: keyA), forPlayerSlot: 2)
    #expect(settings.playerSlotRoute(forPlayerSlot: 1) == .wineNative(2))
    #expect(settings.playerSlotRoute(forPlayerSlot: 2) == .macXInput(persistenceKey: keyA))
    #expect(settings.preferredPlayerSlot(forPersistenceKey: keyA) == 2)

    settings.setPlayerSlotRoute(.none, forPlayerSlot: 2)
    #expect(settings.preferredPlayerSlot(forPersistenceKey: keyA) == nil)
    settings.setPlayerSlotRoute(.auto, forPlayerSlot: 1)
    #expect(settings.playerSlotRoutes == [2: .none])
    #expect(settings.preferredPlayerSlots.isEmpty)
  }
}

@Suite("Shared Memory Host Heartbeat & Reset Epoch Tests")
struct SharedMemoryHostHeartbeatTests {
  private func makeBridge() throws -> (SharedMemoryBridge, String) {
    let path = "/tmp/macxinput-test-\(UUID().uuidString).shm"
    return (try SharedMemoryBridge(path: path), path)
  }

  /// Writes a raw little-endian UInt32 directly into the backing file (simulates the DLL).
  private func writeRawUInt32(_ value: UInt32, at offset: UInt64, path: String) throws {
    guard let handle = FileHandle(forWritingAtPath: path) else {
      throw POSIXError(.EIO)
    }
    defer { try? handle.close() }
    var littleEndian = value.littleEndian
    let data = withUnsafeBytes(of: &littleEndian) { Data($0) }
    handle.seek(toFileOffset: offset)
    handle.write(data)
    try handle.synchronize()
  }

  @Test("Reused wineFeedback fields stay inside the 144-byte version-1 layout")
  func hostFieldsFitVersion1Layout() {
    #expect(SharedMemoryLayout.hostHeartbeatOffset == 108)
    #expect(SharedMemoryLayout.slotResetEpochOffset == 140)
    #expect(SharedMemoryLayout.slotResetEpochOffset + 4 == SharedMemoryLayout.totalSize)
    #expect(SharedMemoryLayout.totalSize == 144)
    #expect(SharedMemoryLayout.autoReassignFlag == 0x0000_0002)
    #expect(SharedMemoryLayout.autoReassignFlag & SharedMemoryLayout.winePriorityFlag == 0)
  }

  @Test("bumpHostHeartbeat is monotonic and never stores zero, including wraparound")
  func hostHeartbeatNeverStoresZero() throws {
    let (bridge, path) = try makeBridge()
    defer { unlink(path) }

    #expect(bridge.readHostHeartbeat() == 0)
    bridge.bumpHostHeartbeat()
    #expect(bridge.readHostHeartbeat() == 1)
    bridge.bumpHostHeartbeat()
    #expect(bridge.readHostHeartbeat() == 2)

    // Seeding the raw field at UInt32.max wraps back to 1, never 0.
    try writeRawUInt32(
      UInt32.max, at: UInt64(SharedMemoryLayout.hostHeartbeatOffset), path: path
    )
    #expect(bridge.readHostHeartbeat() == UInt32.max)
    bridge.bumpHostHeartbeat()
    #expect(bridge.readHostHeartbeat() == 1)

    // One below the boundary increments to the maximum value.
    try writeRawUInt32(
      UInt32.max - 1, at: UInt64(SharedMemoryLayout.hostHeartbeatOffset), path: path
    )
    bridge.bumpHostHeartbeat()
    #expect(bridge.readHostHeartbeat() == UInt32.max)
  }

  @Test("bumpSlotResetEpoch increments monotonically")
  func slotResetEpochIncrements() throws {
    let (bridge, path) = try makeBridge()
    defer { unlink(path) }

    #expect(bridge.readSlotResetEpoch() == 0)
    bridge.bumpSlotResetEpoch()
    #expect(bridge.readSlotResetEpoch() == 1)
    bridge.bumpSlotResetEpoch()
    #expect(bridge.readSlotResetEpoch() == 2)
  }

  @Test("autoReassign flag is independent of the Wine priority flag")
  func autoReassignFlagIndependence() throws {
    let (bridge, path) = try makeBridge()
    defer { unlink(path) }

    bridge.setFlags(SharedMemoryLayout.winePriorityFlag)
    #expect(bridge.readFlags() == SharedMemoryLayout.winePriorityFlag)
    #expect(bridge.readFlags() & SharedMemoryLayout.autoReassignFlag == 0)

    bridge.setFlags(SharedMemoryLayout.winePriorityFlag | SharedMemoryLayout.autoReassignFlag)
    #expect(bridge.readFlags() == (SharedMemoryLayout.winePriorityFlag | SharedMemoryLayout.autoReassignFlag))

    bridge.setFlags(SharedMemoryLayout.autoReassignFlag)
    #expect(bridge.readFlags() == SharedMemoryLayout.autoReassignFlag)
    #expect(bridge.readFlags() & SharedMemoryLayout.winePriorityFlag == 0)
  }

  @Test("Controller writes preserve heartbeat, epoch, route specs, and Wine feedback")
  func writesPreserveHostOwnedFields() throws {
    let (bridge, path) = try makeBridge()
    defer { unlink(path) }

    bridge.bumpHostHeartbeat()
    bridge.bumpHostHeartbeat()
    bridge.bumpSlotResetEpoch()
    bridge.setRouteSpec(.shm(2), for: 0)
    bridge.setRouteSpec(.wine(1), for: 1)
    try writeRawUInt32(0b0101, at: UInt64(SharedMemoryLayout.wineConnectedMaskOffset), path: path)
    try writeRawUInt32(77, at: UInt64(SharedMemoryLayout.wineHeartbeatOffset), path: path)

    for slot in 0..<SharedMemoryLayout.maxSlots {
      bridge.write(slot: slot, state: XInputState(buttons: [.a], leftTrigger: 128), connected: true)
    }
    bridge.disconnect(slot: 0)

    #expect(bridge.readHostHeartbeat() == 2)
    #expect(bridge.readSlotResetEpoch() == 1)
    #expect(bridge.routeSpec(for: 0) == .shm(2))
    #expect(bridge.routeSpec(for: 1) == .wine(1))
    let feedback = bridge.wineFeedback()
    #expect(feedback.connectedMask == 0b0101)
    #expect(feedback.heartbeat == 77)
    #expect(bridge.read(slot: 0)?.connected == false)
    #expect(bridge.read(slot: 1)?.state == XInputState(buttons: [.a], leftTrigger: 128))
  }
}

@Suite("Auto-Reassign Settings Tests")
struct AutoReassignSettingsTests {
  @Test("autoReassignSlots round-trips through JSON in both states")
  func autoReassignSlotsRoundTrip() throws {
    for value in [true, false] {
      let settings = ControllerSettings(autoReassignSlots: value)
      #expect(settings.autoReassignSlots == value)
      let data = try JSONEncoder().encode(settings)
      let decoded = try JSONDecoder().decode(ControllerSettings.self, from: data)
      #expect(decoded.autoReassignSlots == value)
      #expect(decoded == settings)
    }
  }

  @Test("Legacy settings JSON without autoReassignSlots decodes to the sticky default")
  func legacyJsonDefaultsAutoReassignToFalse() throws {
    let legacy = try JSONDecoder().decode(
      ControllerSettings.self,
      from: Data(#"{"defaultOutputMode":"keyboard","slotPriority":"wineNativeFirst"}"#.utf8)
    )
    #expect(legacy.autoReassignSlots == false)

    let empty = try JSONDecoder().decode(ControllerSettings.self, from: Data("{}".utf8))
    #expect(empty.autoReassignSlots == false)

    let explicit = try JSONDecoder().decode(
      ControllerSettings.self,
      from: Data(#"{"autoReassignSlots":true}"#.utf8)
    )
    #expect(explicit.autoReassignSlots == true)
  }
}

@Suite("Sticky Player Slot Reservation Tests")
struct StickyPlayerSlotAllocatorTests {
  /// Two identical controllers without serial numbers share this persistence key.
  private let twinKey = "045E:028E:if=0"
  private let otherKey = "1234:5678:if=0:sn=Z"

  private func assign(
    _ allocator: inout PlayerSlotAllocator,
    id: ControllerID,
    key: String,
    allowDisplace: Bool = false
  ) -> (slot: Int?, displacedID: ControllerID?) {
    allocator.assignSticky(
      id,
      persistenceKey: key,
      mode: .wineXInput,
      enabled: true,
      allowDisplace: allowDisplace
    )
  }

  @Test("Sticky reservation preserves a disconnected controller's slot for the same key")
  func stickyReservationPreservesSlotForSameKey() {
    var allocator = PlayerSlotAllocator()
    let first = ControllerID(locationID: 1, interfaceNumber: 0)
    let second = ControllerID(locationID: 2, interfaceNumber: 0)
    let third = ControllerID(locationID: 3, interfaceNumber: 0)

    // Two identical-key controllers (no serial numbers) occupy slots 0 and 1.
    #expect(assign(&allocator, id: first, key: twinKey).slot == 0)
    #expect(assign(&allocator, id: second, key: twinKey).slot == 1)
    #expect(allocator.stickyReservations[0] == twinKey)
    #expect(allocator.stickyReservations[1] == twinKey)

    // One twin unplugs: its slot stays reserved for the shared key.
    allocator.releaseLeavingReservation(second)
    #expect(allocator.assignedSlot(for: second) == nil)
    #expect(allocator.stickyReservations[1] == twinKey)

    // A different controller cannot steal the reserved slot.
    #expect(assign(&allocator, id: third, key: otherKey).slot == 2)

    // The same-key controller reclaims its original slot on reconnect.
    #expect(assign(&allocator, id: second, key: twinKey).slot == 1)
  }

  @Test("A different persistence key routes to the next unreserved slot")
  func differentKeyRoutesToNextUnreservedSlot() {
    var allocator = PlayerSlotAllocator()
    let resident = ControllerID(locationID: 1, interfaceNumber: 0)
    #expect(assign(&allocator, id: resident, key: twinKey).slot == 0)

    // Slot 1 becomes reserved when its identical-key controller unplugs.
    let twin = ControllerID(locationID: 2, interfaceNumber: 0)
    #expect(assign(&allocator, id: twin, key: twinKey).slot == 1)
    allocator.releaseLeavingReservation(twin)

    let newcomer = ControllerID(locationID: 3, interfaceNumber: 0)
    let result = assign(&allocator, id: newcomer, key: otherKey)
    #expect(result.slot == 2)
    #expect(result.displacedID == nil)
    #expect(allocator.assignedSlot(for: resident) == 0)
  }

  @Test("allowDisplace false never evicts an active occupant")
  func allowDisplaceFalseKeepsActiveOccupant() {
    var allocator = PlayerSlotAllocator()
    let resident = ControllerID(locationID: 1, interfaceNumber: 0)
    let newcomer = ControllerID(locationID: 2, interfaceNumber: 0)

    #expect(assign(&allocator, id: resident, key: twinKey, allowDisplace: true).slot == 0)
    // The newcomer must never displace the resident while sticky assignment is on.
    let result = assign(&allocator, id: newcomer, key: otherKey, allowDisplace: false)
    #expect(result.slot == 1)
    #expect(result.displacedID == nil)
    #expect(allocator.assignedSlot(for: resident) == 0)
    #expect(allocator.assignedSlot(for: newcomer) == 1)
  }

  @Test("clearDisconnectedReservations frees only disconnected slots")
  func clearDisconnectedReservationsFreesOnlyDisconnected() {
    var allocator = PlayerSlotAllocator()
    let ids = (0..<4).map { ControllerID(locationID: UInt32($0 + 1), interfaceNumber: 0) }
    for index in 0..<4 {
      #expect(assign(&allocator, id: ids[index], key: "key\(index)").slot == index)
    }

    // Two controllers unplug, keeping their slots reserved.
    allocator.releaseLeavingReservation(ids[2])
    allocator.releaseLeavingReservation(ids[3])
    #expect(allocator.stickyReservations[2] == "key2")
    #expect(allocator.stickyReservations[3] == "key3")

    // Clearing frees only the disconnected reservations; active owners stay put.
    allocator.clearDisconnectedReservations()
    #expect(allocator.stickyReservations[0] == "key0")
    #expect(allocator.stickyReservations[1] == "key1")
    #expect(allocator.stickyReservations[2] == nil)
    #expect(allocator.stickyReservations[3] == nil)

    // A new controller can now reuse the freed slot.
    let newcomer = ControllerID(locationID: 99, interfaceNumber: 0)
    #expect(assign(&allocator, id: newcomer, key: "newkey").slot == 2)
  }

  @Test("All four slots active or reserved leave no room for a new controller")
  func allSlotsActiveOrReservedReturnsNil() {
    var allocator = PlayerSlotAllocator()
    let ids = (0..<4).map { ControllerID(locationID: UInt32($0 + 1), interfaceNumber: 0) }
    for index in 0..<4 {
      #expect(assign(&allocator, id: ids[index], key: "key\(index)").slot == index)
    }

    // Boundary: no free SHM slot exists for a 5th controller.
    let fifth = ControllerID(locationID: 50, interfaceNumber: 0)
    #expect(assign(&allocator, id: fifth, key: "key4").slot == nil)
    #expect(allocator.assignedSlot(for: fifth) == nil)

    // Even after one controller unplugs (slot stays reserved), a different
    // controller still cannot join.
    allocator.releaseLeavingReservation(ids[3])
    #expect(assign(&allocator, id: fifth, key: "key4").slot == nil)

    // The same key reclaims its own reserved slot.
    #expect(assign(&allocator, id: ids[3], key: "key3").slot == 3)
  }

  @Test("Plain release frees the slot and its reservation for dynamic reuse")
  func plainReleaseDropsReservation() {
    var allocator = PlayerSlotAllocator()
    let first = ControllerID(locationID: 1, interfaceNumber: 0)
    let second = ControllerID(locationID: 2, interfaceNumber: 0)
    #expect(assign(&allocator, id: first, key: twinKey).slot == 0)

    // A mode switch or disable performs a plain release: no sticky reservation.
    allocator.release(first)
    #expect(allocator.stickyReservations.isEmpty)
    #expect(assign(&allocator, id: second, key: otherKey).slot == 0)
  }

  @Test("replaceReservations installs active ownership for sticky mode")
  func replaceReservationsRebuildsOwnership() {
    var allocator = PlayerSlotAllocator()
    allocator.replaceReservations([0: twinKey, 2: otherKey])
    #expect(allocator.stickyReservations == [0: twinKey, 2: otherKey])

    // Empty keys and negative slots are ignored.
    allocator.replaceReservations([-1: twinKey, 3: ""])
    #expect(allocator.stickyReservations.isEmpty)

    // A same-key controller reclaims the installed reservation.
    allocator.replaceReservations([1: twinKey])
    let controller = ControllerID(locationID: 7, interfaceNumber: 0)
    #expect(assign(&allocator, id: controller, key: twinKey).slot == 1)
  }
}

@Suite("Wine Session Activity Tracker Tests")
struct WineSessionActivityTrackerTests {
  @Test("Triggers one reset after 3s of inactivity and re-arms on a new heartbeat")
  func inactivityThresholdBoundaries() {
    var tracker = WineSessionActivityTracker(inactivityThreshold: 3.0)
    let base = Date(timeIntervalSinceReferenceDate: 1_000)

    // No Wine session yet: a zero heartbeat never triggers a reset.
    #expect(tracker.observe(heartbeat: 0, now: base) == false)
    #expect(tracker.observe(heartbeat: 0, now: base.addingTimeInterval(120)) == false)

    // The Wine session becomes active.
    #expect(tracker.observe(heartbeat: 5, now: base.addingTimeInterval(200)) == false)

    // 2.9 s of unchanged heartbeat: below the threshold, no reset.
    #expect(tracker.observe(heartbeat: 5, now: base.addingTimeInterval(202.9)) == false)

    // 3.0 s: the session is considered ended and the reset fires exactly once.
    #expect(tracker.observe(heartbeat: 5, now: base.addingTimeInterval(203.0)) == true)

    // Staying inactive must not repeat the reset.
    #expect(tracker.observe(heartbeat: 5, now: base.addingTimeInterval(204.0)) == false)
    #expect(tracker.observe(heartbeat: 5, now: base.addingTimeInterval(300.0)) == false)

    // A new heartbeat re-arms the tracker for the next session.
    #expect(tracker.observe(heartbeat: 6, now: base.addingTimeInterval(301.0)) == false)
    #expect(tracker.observe(heartbeat: 6, now: base.addingTimeInterval(303.9)) == false)
    #expect(tracker.observe(heartbeat: 6, now: base.addingTimeInterval(304.0)) == true)
  }
}

@Suite("Bottle Outdated Bridge Detection Tests")
struct BottleOutdatedBridgeDetectionTests {
  private var fm: FileManager { .default }

  private func sha256(_ string: String) -> String {
    SHA256.hash(data: Data(string.utf8))
      .map { String(format: "%02x", $0) }
      .joined()
  }

  private func makeBottle(name: String = "Bottle") throws -> URL {
    let bottle = fm.temporaryDirectory
      .appendingPathComponent("MacXInputOutdatedTests-\(UUID().uuidString)", isDirectory: true)
      .appendingPathComponent(name, isDirectory: true)
    try fm.createDirectory(
      at: bottle.appendingPathComponent("drive_c/windows/system32", isDirectory: true),
      withIntermediateDirectories: true
    )
    let dosdevices = bottle.appendingPathComponent("dosdevices", isDirectory: true)
    try fm.createDirectory(at: dosdevices, withIntermediateDirectories: true)
    try fm.createSymbolicLink(
      atPath: dosdevices.appendingPathComponent("z:").path,
      withDestinationPath: "/"
    )
    return bottle
  }

  private func system32(_ bottle: URL) -> URL {
    bottle.appendingPathComponent("drive_c/windows/system32", isDirectory: true)
  }

  @discardableResult
  private func installBridgeLayout(
    at bottle: URL,
    bridgeContents: String = "BRIDGE",
    mode: String = "none"
  ) throws -> String {
    let bridgeSHA = sha256(bridgeContents)
    for name in WinePrefixHealthChecker.bridgeDLLNames {
      try bridgeContents.write(
        to: system32(bottle).appendingPathComponent(name),
        atomically: true,
        encoding: .utf8
      )
    }

    var fallbackTarget: String?
    var fallbackSHA: String?
    if mode == "copy" {
      let contents = "WINE_FALLBACK"
      let fallbackURL = system32(bottle).appendingPathComponent(WinePrefixHealthChecker.fallbackDLLName)
      try contents.write(to: fallbackURL, atomically: true, encoding: .utf8)
      fallbackSHA = sha256(contents)
    } else if mode == "symlink" {
      let contents = "WINE_FALLBACK"
      let source = bottle.appendingPathComponent("wine-fallback.dll")
      try contents.write(to: source, atomically: true, encoding: .utf8)
      try fm.createSymbolicLink(
        atPath: system32(bottle).appendingPathComponent(WinePrefixHealthChecker.fallbackDLLName).path,
        withDestinationPath: source.path
      )
      fallbackTarget = source.path
      fallbackSHA = sha256(contents)
    }

    let object: [String: Any] = [
      "version": 1,
      "bridgeDllSha256": bridgeSHA,
      "fallbackMode": mode,
      "fallbackTarget": fallbackTarget.map { $0 as Any } ?? NSNull(),
      "fallbackSha256": fallbackSHA.map { $0 as Any } ?? NSNull(),
    ]
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    try data.write(to: bottle.appendingPathComponent(WinePrefixHealthChecker.manifestName))

    var lines = [
      "WINE REGISTRY Version 2",
      "",
      #"[Software\\Wine\\DllOverrides] 1700000000"#,
    ]
    lines.append(contentsOf: WinePrefixHealthChecker.dllOverrideNames.map {
      "\"\($0)\"=\"native,builtin\""
    })
    try (lines.joined(separator: "\n") + "\n").write(
      to: bottle.appendingPathComponent("user.reg"),
      atomically: true,
      encoding: .utf8
    )
    return bridgeSHA
  }

  @Test("Nil expected hash leaves an older manifest-installed bottle healthy")
  func nilExpectedHashStaysHealthy() throws {
    let bottle = try makeBottle()
    defer { try? fm.removeItem(at: bottle.deletingLastPathComponent()) }
    try installBridgeLayout(at: bottle, bridgeContents: "OLD_BRIDGE", mode: "symlink")

    let implicit = WinePrefixHealthChecker.inspectPrefix(at: bottle)
    let explicit = WinePrefixHealthChecker.inspectPrefix(at: bottle, expectedBridgeSha256: nil)
    #expect(implicit.status == .healthy)
    #expect(explicit.status == .healthy)
  }

  @Test("Uppercase expected hash matching manifest is healthy")
  func matchingUppercaseExpectedHashIsHealthy() throws {
    let bottle = try makeBottle()
    defer { try? fm.removeItem(at: bottle.deletingLastPathComponent()) }
    let bridgeSHA = try installBridgeLayout(at: bottle, bridgeContents: "BRIDGE", mode: "copy")

    let report = WinePrefixHealthChecker.inspectPrefix(
      at: bottle,
      expectedBridgeSha256: bridgeSHA.uppercased()
    )
    #expect(report.status == .healthy)
  }

  @Test("Different expected hash reports outdated bridge DLL")
  func outdatedBridgeIsReported() throws {
    let bottle = try makeBottle()
    defer { try? fm.removeItem(at: bottle.deletingLastPathComponent()) }
    let oldSHA = try installBridgeLayout(at: bottle, bridgeContents: "OLD_BRIDGE", mode: "none")
    let newSHA = sha256("NEW_BRIDGE")
    #expect(oldSHA != newSHA)

    let report = WinePrefixHealthChecker.inspectPrefix(
      at: bottle,
      expectedBridgeSha256: newSHA
    )
    #expect(
      report.issues.contains(
        .outdatedBridgeDLL(installedSha256: oldSHA, expectedSha256: newSHA)
      )
    )
    #expect(
      WinePrefixIssue.outdatedBridgeDLL(installedSha256: oldSHA, expectedSha256: newSHA)
        .description == "outdated bridge DLL (update available)"
    )
  }

  @Test("Malformed expected hash is ignored")
  func malformedExpectedHashIsIgnored() throws {
    let bottle = try makeBottle()
    defer { try? fm.removeItem(at: bottle.deletingLastPathComponent()) }
    try installBridgeLayout(at: bottle, bridgeContents: "OLD_BRIDGE", mode: "none")

    let report = WinePrefixHealthChecker.inspectPrefix(at: bottle, expectedBridgeSha256: "not-a-hash")
    #expect(report.status == .healthy)
  }

  @Test("Overwritten DLL and outdated manifest report both issues")
  func modifiedAndOutdatedBothReported() throws {
    let bottle = try makeBottle()
    defer { try? fm.removeItem(at: bottle.deletingLastPathComponent()) }
    let oldSHA = try installBridgeLayout(at: bottle, bridgeContents: "OLD_BRIDGE", mode: "none")
    let newSHA = sha256("NEW_BRIDGE")

    try "TAMPERED".write(
      to: system32(bottle).appendingPathComponent("xinput1_3.dll"),
      atomically: true,
      encoding: .utf8
    )

    let report = WinePrefixHealthChecker.inspectPrefix(
      at: bottle,
      expectedBridgeSha256: newSHA
    )
    #expect(report.issues.contains(.modifiedBridgeDLL("xinput1_3.dll")))
    #expect(
      report.issues.contains(
        .outdatedBridgeDLL(installedSha256: oldSHA, expectedSha256: newSHA)
      )
    )
  }

  @Test("Not-installed bottle stays notInstalled even with expected hash")
  func notInstalledBottleRemainsNotInstalled() throws {
    let bottle = try makeBottle()
    defer { try? fm.removeItem(at: bottle.deletingLastPathComponent()) }

    let report = WinePrefixHealthChecker.inspectPrefix(
      at: bottle,
      expectedBridgeSha256: sha256("NEW_BRIDGE")
    )
    #expect(report.status == .notInstalled)
    #expect(!report.isInstalled)
    #expect(report.issues.isEmpty)
  }

  @Test("inspectAllInstalledBottles propagates expected bridge hash")
  func inspectAllPropagatesExpectedHash() throws {
    let root = fm.temporaryDirectory
      .appendingPathComponent("MacXInputOutdatedRoot-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: root) }

    let installed = root.appendingPathComponent("Installed", isDirectory: true)
    try fm.createDirectory(
      at: installed.appendingPathComponent("drive_c/windows/system32", isDirectory: true),
      withIntermediateDirectories: true
    )
    let dosdevices = installed.appendingPathComponent("dosdevices", isDirectory: true)
    try fm.createDirectory(at: dosdevices, withIntermediateDirectories: true)
    try fm.createSymbolicLink(
      atPath: dosdevices.appendingPathComponent("z:").path,
      withDestinationPath: "/"
    )
    let oldSHA = try installBridgeLayout(at: installed, bridgeContents: "OLD_BRIDGE", mode: "none")
    let newSHA = sha256("NEW_BRIDGE")
    let registryURL = root.appendingPathComponent("registry.json")

    let oldReports = WinePrefixHealthChecker.inspectAllInstalledPrefixes(
      crossOverBottlesDirectory: root,
      registryURL: registryURL,
      expectedBridgeSha256: oldSHA
    )
    #expect(oldReports.count == 1)
    #expect(oldReports.first?.status == .healthy)

    let newReports = WinePrefixHealthChecker.inspectAllInstalledPrefixes(
      crossOverBottlesDirectory: root,
      registryURL: registryURL,
      expectedBridgeSha256: newSHA
    )
    #expect(newReports.count == 1)
    #expect(
      newReports.first?.issues.contains(
        .outdatedBridgeDLL(installedSha256: oldSHA, expectedSha256: newSHA)
      ) == true
    )
  }
}

@Suite("Bundled Bridge DLL Source Tests")
struct BundledBridgeDLLSourceTests {
  private var fm: FileManager { .default }

  private func makeDirectory() throws -> URL {
    let directory = fm.temporaryDirectory
      .appendingPathComponent("MacXInputBundledBridgeTests-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }

  private func writeDLLs(at directory: URL, contents: [String: String]) throws {
    for (name, content) in contents {
      try content.write(
        to: directory.appendingPathComponent(name),
        atomically: true,
        encoding: .utf8
      )
    }
  }

  private func sha256(_ string: String) -> String {
    SHA256.hash(data: Data(string.utf8))
      .map { String(format: "%02x", $0) }
      .joined()
  }

  @Test("Valid directory with three identical DLLs loads with matching SHA-256")
  func loadsValidDirectory() throws {
    let directory = try makeDirectory()
    defer { try? fm.removeItem(at: directory) }
    let contents = "IDENTICAL_BRIDGE"
    try writeDLLs(
      at: directory,
      contents: Dictionary(
        uniqueKeysWithValues: WinePrefixHealthChecker.bridgeDLLNames.map { ($0, contents) }
      )
    )

    let source = try #require(BundledBridgeDLLSource.load(from: directory))
    #expect(source.directoryURL == directory)
    #expect(source.bridgeDllSha256 == sha256(contents))
    #expect(Set(source.dllURLs.keys) == Set(WinePrefixHealthChecker.bridgeDLLNames))
    for name in WinePrefixHealthChecker.bridgeDLLNames {
      #expect(source.dllURLs[name] == directory.appendingPathComponent(name))
    }
  }

  @Test("Missing one DLL returns nil")
  func missingDLLReturnsNil() throws {
    let directory = try makeDirectory()
    defer { try? fm.removeItem(at: directory) }
    var contents: [String: String] = [:]
    for name in WinePrefixHealthChecker.bridgeDLLNames.dropLast() {
      contents[name] = "IDENTICAL_BRIDGE"
    }
    try writeDLLs(at: directory, contents: contents)

    #expect(BundledBridgeDLLSource.load(from: directory) == nil)
  }

  @Test("Mismatched DLL contents return nil")
  func mismatchedDLLsReturnNil() throws {
    let directory = try makeDirectory()
    defer { try? fm.removeItem(at: directory) }
    var contents: [String: String] = [:]
    for (index, name) in WinePrefixHealthChecker.bridgeDLLNames.enumerated() {
      contents[name] = "BRIDGE_VARIANT_\(index)"
    }
    try writeDLLs(at: directory, contents: contents)

    #expect(BundledBridgeDLLSource.load(from: directory) == nil)
  }
}

@Suite("Bottle Bridge Installer Tests")
struct WinePrefixBridgeInstallerTests {
  private var fm: FileManager { .default }

  private func sha256(_ string: String) -> String {
    SHA256.hash(data: Data(string.utf8))
      .map { String(format: "%02x", $0) }
      .joined()
  }

  private func makeRoot() throws -> URL {
    let root = fm.temporaryDirectory
      .appendingPathComponent("MacXInputInstallerTests-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  private func makeBottle(named name: String = "TestBottle", under root: URL) throws -> URL {
    let bottle = root.appendingPathComponent(name, isDirectory: true)
    try fm.createDirectory(
      at: bottle.appendingPathComponent("drive_c/windows/system32", isDirectory: true),
      withIntermediateDirectories: true
    )
    let dosdevices = bottle.appendingPathComponent("dosdevices", isDirectory: true)
    try fm.createDirectory(at: dosdevices, withIntermediateDirectories: true)
    try fm.createSymbolicLink(
      atPath: dosdevices.appendingPathComponent("z:").path,
      withDestinationPath: "/"
    )
    return bottle
  }

  private func system32(_ bottle: URL) -> URL {
    bottle.appendingPathComponent("drive_c/windows/system32", isDirectory: true)
  }

  private func makeSource(
    under root: URL,
    contents: String = "NEW_BRIDGE"
  ) throws -> BundledBridgeDLLSource {
    let directory = root.appendingPathComponent("wine-dll", isDirectory: true)
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    for name in WinePrefixHealthChecker.bridgeDLLNames {
      try contents.write(
        to: directory.appendingPathComponent(name),
        atomically: true,
        encoding: .utf8
      )
    }
    return try #require(BundledBridgeDLLSource.load(from: directory))
  }

  private func writeFile(_ contents: String, to url: URL) throws {
    try contents.write(to: url, atomically: true, encoding: .utf8)
  }

  private func readFile(_ url: URL) throws -> String {
    try String(contentsOf: url, encoding: .utf8)
  }

  private func readManifest(_ bottle: URL) throws -> [String: Any] {
    let data = try Data(
      contentsOf: bottle.appendingPathComponent(WinePrefixHealthChecker.manifestName)
    )
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  @Test("makeInstallPlan rejects bottle missing system32 directory")
  func invalidBottleDirectory() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let source = try makeSource(under: root)
    let bottle = root.appendingPathComponent("BrokenBottle", isDirectory: true)
    try fm.createDirectory(at: bottle, withIntermediateDirectories: true)

    #expect(throws: WinePrefixBridgeInstallerError.invalidPrefixDirectory(bottle.path)) {
      _ = try WinePrefixBridgeInstaller.makeInstallPlan(
        prefixURL: bottle,
        source: source,
        explicitFallbackPath: nil,
        environment: [:],
        homeDirectory: root
      )
    }
  }

  @Test("Confirmation summary lists every target, source, and metadata path")
  func confirmationSummaryListsPaths() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let bottle = try makeBottle(named: "SummaryBottle", under: root)
    let source = try makeSource(under: root, contents: "SUMMARY_BRIDGE")
    let fallbackSource = root.appendingPathComponent("CrossOver/xinput1_4.dll")
    try fm.createDirectory(
      at: fallbackSource.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try writeFile("WINE_XINPUT14", to: fallbackSource)

    let plan = try WinePrefixBridgeInstaller.makeInstallPlan(
      prefixURL: bottle,
      source: source,
      explicitFallbackPath: fallbackSource.path,
      environment: [:],
      homeDirectory: root
    )
    let summary = plan.confirmationSummary

    #expect(summary.contains("SummaryBottle"))
    #expect(summary.contains(bottle.path))
    #expect(summary.contains(source.directoryURL.path))
    #expect(summary.contains(String(source.bridgeDllSha256.prefix(12))))
    for target in plan.bridgeTargets {
      #expect(summary.contains(target.path))
    }
    #expect(summary.contains(plan.fallbackDestinationURL.path))
    #expect(summary.contains(fallbackSource.path))
    #expect(summary.contains(plan.userRegURL.path))
    #expect(summary.contains(plan.manifestURL.path))
    #expect(summary.contains(".macxinput.bak"))
    #expect(summary.contains("Generic Wine Prefix"))
    #expect(summary.contains("Restart Wine/CrossOver"))
  }

  @Test("Repair preserves existing backup byte-for-byte, preserves unrelated overrides, and reports healthy")
  func repairPreservesBackupsAndUnrelatedOverrides() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let bottle = try makeBottle(under: root)
    let source = try makeSource(under: root, contents: "NEW_BRIDGE")
    let sys32 = system32(bottle)

    // Original DLLs and a pre-existing backup for xinput1_3.dll.
    try writeFile("OLD_XINPUT14", to: sys32.appendingPathComponent("xinput1_4.dll"))
    try writeFile("OVERWRITTEN_XINPUT13", to: sys32.appendingPathComponent("xinput1_3.dll"))
    try writeFile("OLD_XINPUT910", to: sys32.appendingPathComponent("xinput9_1_0.dll"))
    let existingBackup = sys32.appendingPathComponent("xinput1_3.dll.macxinput.bak")
    try writeFile("ORIGINAL_BACKUP_BYTES", to: existingBackup)

    let userReg = bottle.appendingPathComponent("user.reg")
    let originalUserReg =
      "WINE REGISTRY Version 2\n\n"
      + "[Software\\\\Wine\\\\DllOverrides] 1700000000\n"
      + "\"foo\"=\"native\"\n"
      + "\"xinput1_4\"=\"native,builtin\"\n"
      + "\"xinput1_3\"=\"builtin\"\n"
      + "\"xinput9_1_0\"=\"native,builtin\"\n"
      + "\"bar\"=\"disabled\"\n\n"
      + "[Software\\\\Wine\\\\Other]\n"
      + "\"xinput1_4\"=\"keepme\"\n"
    try writeFile(originalUserReg, to: userReg)

    let fallbackSource = root.appendingPathComponent("wine-xinput1_4.dll")
    try writeFile("WINE_FALLBACK", to: fallbackSource)

    let plan = try WinePrefixBridgeInstaller.makeInstallPlan(
      prefixURL: bottle,
      source: source,
      explicitFallbackPath: fallbackSource.path,
      environment: [:],
      homeDirectory: root
    )
    let report = try WinePrefixBridgeInstaller.apply(plan, registryURL: nil)
    #expect(report.status == .healthy)

    // Every bridge DLL is replaced with the bundled source.
    for name in WinePrefixHealthChecker.bridgeDLLNames {
      #expect(try readFile(sys32.appendingPathComponent(name)) == "NEW_BRIDGE")
    }

    // Existing backup is untouched; new backups are created for the other DLLs.
    #expect(try readFile(existingBackup) == "ORIGINAL_BACKUP_BYTES")
    #expect(
      try readFile(sys32.appendingPathComponent("xinput1_4.dll.macxinput.bak"))
        == "OLD_XINPUT14"
    )
    #expect(
      try readFile(sys32.appendingPathComponent("xinput9_1_0.dll.macxinput.bak"))
        == "OLD_XINPUT910"
    )

    // Manifest matches the install script schema.
    let manifest = try readManifest(bottle)
    #expect(manifest["version"] as? Int == 1)
    #expect(manifest["bridgeDllSha256"] as? String == sha256("NEW_BRIDGE"))
    #expect(manifest["fallbackMode"] as? String == "symlink")
    #expect(manifest["fallbackTarget"] as? String == fallbackSource.path)
    #expect(manifest["fallbackSha256"] as? String == sha256("WINE_FALLBACK"))

    // user.reg keeps unrelated entries and sections while updating the overrides.
    let updatedUserReg = try readFile(userReg)
    #expect(updatedUserReg.contains(#"[Software\\Wine\\DllOverrides] 1700000000"#))
    #expect(updatedUserReg.contains(#""foo"="native""#))
    #expect(updatedUserReg.contains(#""bar"="disabled""#))
    #expect(updatedUserReg.contains(#"[Software\\Wine\\Other]"#))
    #expect(updatedUserReg.contains(#""xinput1_4"="keepme""#))
    for name in WinePrefixHealthChecker.dllOverrideNames {
      #expect(
        updatedUserReg.components(separatedBy: "\"\(name)\"=\"native,builtin\"").count - 1 == 1
      )
    }
    #expect(!updatedUserReg.contains(#""xinput1_3"="builtin""#))
    #expect(
      try readFile(bottle.appendingPathComponent("user.reg.macxinput.bak")) == originalUserReg
    )
  }

  @Test("Fresh install creates absent markers, user.reg, none fallback, and reports healthy")
  func freshInstallCreatesMarkersAndUserReg() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let bottle = try makeBottle(named: "FreshBottle", under: root)
    let source = try makeSource(under: root, contents: "FRESH_BRIDGE")
    let sys32 = system32(bottle)

    let plan = try WinePrefixBridgeInstaller.makeInstallPlan(
      prefixURL: bottle,
      source: source,
      explicitFallbackPath: nil,
      environment: [:],
      homeDirectory: root
    )
    #expect(plan.fallbackAction == .none)

    let report = try WinePrefixBridgeInstaller.apply(plan, registryURL: nil)
    #expect(report.status == .healthy)

    for name in WinePrefixHealthChecker.bridgeDLLNames {
      #expect(try readFile(sys32.appendingPathComponent(name)) == "FRESH_BRIDGE")
      let absent = sys32.appendingPathComponent("\(name).macxinput.absent")
      #expect(fm.fileExists(atPath: absent.path))
      #expect(try Data(contentsOf: absent).isEmpty)
      #expect(!fm.fileExists(atPath: sys32.appendingPathComponent("\(name).macxinput.bak").path))
    }

    let fallbackURL = sys32.appendingPathComponent(WinePrefixHealthChecker.fallbackDLLName)
    #expect(!fm.fileExists(atPath: fallbackURL.path))

    let userReg = bottle.appendingPathComponent("user.reg")
    let userRegContents = try readFile(userReg)
    let expectedOverrides = WinePrefixHealthChecker.dllOverrideNames
      .map { "\"\($0)\"=\"native,builtin\"" }
      .joined(separator: "\n")
    #expect(
      userRegContents
        == "WINE REGISTRY Version 2\n\n[Software\\\\Wine\\\\DllOverrides]\n\(expectedOverrides)\n"
    )
    #expect(
      !fm.fileExists(atPath: bottle.appendingPathComponent("user.reg.macxinput.bak").path)
    )

    let expectedManifest =
      "{\n"
      + "  \"bridgeDllSha256\": \"\(sha256("FRESH_BRIDGE"))\",\n"
      + "  \"fallbackMode\": \"none\",\n"
      + "  \"fallbackSha256\": null,\n"
      + "  \"fallbackTarget\": null,\n"
      + "  \"version\": 1\n"
      + "}\n"
    #expect(
      try readFile(bottle.appendingPathComponent(WinePrefixHealthChecker.manifestName))
        == expectedManifest
    )

    // Re-applying keeps absent markers and never creates backups over them.
    let secondReport = try WinePrefixBridgeInstaller.apply(plan, registryURL: nil)
    #expect(secondReport.status == .healthy)
    for name in WinePrefixHealthChecker.bridgeDLLNames {
      #expect(fm.fileExists(
        atPath: sys32.appendingPathComponent("\(name).macxinput.absent").path
      ))
      #expect(!fm.fileExists(
        atPath: sys32.appendingPathComponent("\(name).macxinput.bak").path
      ))
    }
  }

  @Test("Fallback action symlinks provided Wine DLL and reports healthy")
  func fallbackSymlinkMode() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let bottle = try makeBottle(under: root)
    let source = try makeSource(under: root)
    let fallbackSource = root.appendingPathComponent("wine/xinput1_4.dll")
    try fm.createDirectory(
      at: fallbackSource.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try writeFile("WINE_SYMLINK_TARGET", to: fallbackSource)

    let plan = try WinePrefixBridgeInstaller.makeInstallPlan(
      prefixURL: bottle,
      source: source,
      explicitFallbackPath: fallbackSource.path,
      environment: [:],
      homeDirectory: root
    )
    #expect(plan.fallbackAction == .symlink(target: fallbackSource))

    let report = try WinePrefixBridgeInstaller.apply(plan, registryURL: nil)
    #expect(report.status == .healthy)

    let fallbackURL = system32(bottle).appendingPathComponent(WinePrefixHealthChecker.fallbackDLLName)
    #expect(
      try fm.destinationOfSymbolicLink(atPath: fallbackURL.path) == fallbackSource.path
    )
    let manifest = try readManifest(bottle)
    #expect(manifest["fallbackMode"] as? String == "symlink")
    #expect(manifest["fallbackTarget"] as? String == fallbackSource.path)
    #expect(manifest["fallbackSha256"] as? String == sha256("WINE_SYMLINK_TARGET"))
  }

  @Test("Fallback action copies xinput1_4 backup when no fallback source exists")
  func fallbackCopyFromBackupMode() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let bottle = try makeBottle(under: root)
    let source = try makeSource(under: root)
    let backupURL = system32(bottle).appendingPathComponent("xinput1_4.dll.macxinput.bak")
    try writeFile("BACKUP_WINE_DLL", to: backupURL)

    let plan = try WinePrefixBridgeInstaller.makeInstallPlan(
      prefixURL: bottle,
      source: source,
      explicitFallbackPath: nil,
      environment: [:],
      homeDirectory: root
    )
    #expect(plan.fallbackAction == .copyFromFile(sourceURL: backupURL))

    let report = try WinePrefixBridgeInstaller.apply(plan, registryURL: nil)
    #expect(report.status == .healthy)

    let fallbackURL = system32(bottle).appendingPathComponent(WinePrefixHealthChecker.fallbackDLLName)
    #expect(try readFile(fallbackURL) == "BACKUP_WINE_DLL")
    let manifest = try readManifest(bottle)
    #expect(manifest["fallbackMode"] as? String == "copy")
    #expect(manifest["fallbackTarget"] is NSNull)
    #expect(manifest["fallbackSha256"] as? String == sha256("BACKUP_WINE_DLL"))
  }

  @Test("Fallback action none when neither fallback source nor backup exists")
  func fallbackNoneMode() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let bottle = try makeBottle(under: root)
    let source = try makeSource(under: root)

    let plan = try WinePrefixBridgeInstaller.makeInstallPlan(
      prefixURL: bottle,
      source: source,
      explicitFallbackPath: nil,
      environment: [:],
      homeDirectory: root
    )
    #expect(plan.fallbackAction == .none)

    let report = try WinePrefixBridgeInstaller.apply(plan, registryURL: nil)
    #expect(report.status == .healthy)

    let fallbackURL = system32(bottle).appendingPathComponent(WinePrefixHealthChecker.fallbackDLLName)
    #expect(!fm.fileExists(atPath: fallbackURL.path))
    let manifest = try readManifest(bottle)
    #expect(manifest["fallbackMode"] as? String == "none")
    #expect(manifest["fallbackTarget"] is NSNull)
    #expect(manifest["fallbackSha256"] is NSNull)
  }

  @Test("resolveFallbackAction honors explicit and environment precedence")
  func resolveFallbackActionPrecedence() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let prefix = try makeBottle(under: root)

    let explicit = root.appendingPathComponent("explicit.dll")
    let envFile = root.appendingPathComponent("env.dll")
    try writeFile("EXPLICIT", to: explicit)
    try writeFile("ENV", to: envFile)

    #expect(
      WinePrefixBridgeInstaller.resolveFallbackAction(
        for: prefix,
        kind: .genericWinePrefix,
        explicitFallbackPath: explicit.path,
        environment: ["MACXINPUT_WINE_XINPUT14": envFile.path],
        homeDirectory: root
      ) == .symlink(target: explicit)
    )
    #expect(
      WinePrefixBridgeInstaller.resolveFallbackAction(
        for: prefix,
        kind: .genericWinePrefix,
        explicitFallbackPath: root.appendingPathComponent("missing.dll").path,
        environment: ["MACXINPUT_WINE_XINPUT14": envFile.path],
        homeDirectory: root
      ) == .symlink(target: envFile)
    )
  }

  @Test("resolveCrossOverFallbackSource checks the user Applications CrossOver install")
  func resolveCrossOverFallbackSourceFindsHomeInstall() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let home = root.appendingPathComponent("home", isDirectory: true)
    let homeCandidate = home.appendingPathComponent(
      "Applications/CrossOver.app/Contents/SharedSupport/CrossOver/lib/wine/x86_64-windows/xinput1_4.dll"
    )
    try fm.createDirectory(
      at: homeCandidate.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try writeFile("HOME_CROSSOVER", to: homeCandidate)

    #expect(
      WinePrefixBridgeInstaller.resolveCrossOverFallbackSource(
        environment: [:],
        homeDirectory: home
      ) == homeCandidate
    )
  }
}

@Suite("WinePrefixRegistry Tests")
struct WinePrefixRegistryTests {
  private var fm: FileManager { .default }

  private func makeRoot() throws -> URL {
    let root = fm.temporaryDirectory
      .appendingPathComponent("MacXInputRegistryTests-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  @Test("defaultRegistryURL honors environment override and default home path")
  func defaultRegistryURL() {
    let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
    #expect(
      WinePrefixRegistry.defaultRegistryURL(environment: [:], homeDirectory: home).path
        == home.appendingPathComponent(".config/macxinput/wine-prefixes.json").path
    )
    #expect(
      WinePrefixRegistry.defaultRegistryURL(
        environment: ["MACXINPUT_WINE_PREFIXES_FILE": "/tmp/custom-prefixes.json"],
        homeDirectory: home
      ).path == "/tmp/custom-prefixes.json"
    )
    #expect(
      WinePrefixRegistry.defaultRegistryURL(
        environment: ["MACXINPUT_WINE_PREFIXES_FILE": "~/custom.json"],
        homeDirectory: home
      ).path == home.appendingPathComponent("custom.json").path
    )
  }

  @Test("load on missing or malformed registry returns empty")
  func loadMissingOrMalformedReturnsEmpty() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let missing = root.appendingPathComponent("missing.json")
    #expect(WinePrefixRegistry.load(from: missing).isEmpty)

    let malformed = root.appendingPathComponent("malformed.json")
    try Data("{ not valid json".utf8).write(to: malformed)
    #expect(WinePrefixRegistry.load(from: malformed).isEmpty)
  }

  @Test("register deduplicates, normalizes, sorts, and writes versioned JSON")
  func registerDeduplicatesAndSorts() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let alpha = root.appendingPathComponent("Alpha", isDirectory: true)
    let zeta = root.appendingPathComponent("Zeta", isDirectory: true)
    try fm.createDirectory(at: alpha, withIntermediateDirectories: true)
    try fm.createDirectory(at: zeta, withIntermediateDirectories: true)
    let alias = root.appendingPathComponent("AlphaAlias", isDirectory: true)
    try fm.createSymbolicLink(atPath: alias.path, withDestinationPath: alpha.path)

    let registryURL = root.appendingPathComponent("config/wine-prefixes.json")
    try WinePrefixRegistry.register(zeta, registryURL: registryURL)
    try WinePrefixRegistry.register(alpha, registryURL: registryURL)
    try WinePrefixRegistry.register(alias, registryURL: registryURL)

    let normalizedAlpha = alpha.standardizedFileURL.resolvingSymlinksInPath()
    let normalizedZeta = zeta.standardizedFileURL.resolvingSymlinksInPath()
    let loaded = WinePrefixRegistry.load(from: registryURL)
    #expect(loaded == [normalizedAlpha, normalizedZeta].sorted { $0.path < $1.path })

    let data = try Data(contentsOf: registryURL)
    #expect(data.last == UInt8(ascii: "\n"))
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["version"] as? Int == 1)
    #expect(object["prefixes"] as? [String] == loaded.map(\.path))
  }

  @Test("unregister removes normalized path and missing registry file is a no-op")
  func unregisterRemovesAndMissingIsNoOp() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let alpha = root.appendingPathComponent("Alpha", isDirectory: true)
    let zeta = root.appendingPathComponent("Zeta", isDirectory: true)
    try fm.createDirectory(at: alpha, withIntermediateDirectories: true)
    try fm.createDirectory(at: zeta, withIntermediateDirectories: true)
    let registryURL = root.appendingPathComponent("registry.json")
    try WinePrefixRegistry.register(alpha, registryURL: registryURL)
    try WinePrefixRegistry.register(zeta, registryURL: registryURL)

    try WinePrefixRegistry.unregister(alpha, registryURL: registryURL)
    let loaded = WinePrefixRegistry.load(from: registryURL)
    #expect(loaded == [zeta.standardizedFileURL.resolvingSymlinksInPath()])

    let missingRegistry = root.appendingPathComponent("missing/registry.json")
    try WinePrefixRegistry.unregister(alpha, registryURL: missingRegistry)
    #expect(!fm.fileExists(atPath: missingRegistry.path))
  }
}

@Suite("WinePrefixHealthChecker Extended Tests")
struct WinePrefixHealthCheckerExtendedTests {
  private var fm: FileManager { .default }

  private func makeRoot() throws -> URL {
    let root = fm.temporaryDirectory
      .appendingPathComponent("MacXInputPrefixHealthTests-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  @discardableResult
  private func makePrefix(at prefix: URL, zDestination: String? = "/") throws -> URL {
    try fm.createDirectory(
      at: prefix.appendingPathComponent("drive_c/windows/system32", isDirectory: true),
      withIntermediateDirectories: true
    )
    let dosdevices = prefix.appendingPathComponent("dosdevices", isDirectory: true)
    try fm.createDirectory(at: dosdevices, withIntermediateDirectories: true)
    if let zDestination {
      try fm.createSymbolicLink(
        atPath: dosdevices.appendingPathComponent("z:").path,
        withDestinationPath: zDestination
      )
    }
    return prefix
  }

  private func system32(_ prefix: URL) -> URL {
    prefix.appendingPathComponent("drive_c/windows/system32", isDirectory: true)
  }

  private func sha256(_ string: String) -> String {
    SHA256.hash(data: Data(string.utf8))
      .map { String(format: "%02x", $0) }
      .joined()
  }

  private func installLayout(at prefix: URL, bridgeContents: String = "BRIDGE") throws {
    let bridgeSHA = sha256(bridgeContents)
    for name in WinePrefixHealthChecker.bridgeDLLNames {
      try bridgeContents.write(
        to: system32(prefix).appendingPathComponent(name),
        atomically: true,
        encoding: .utf8
      )
    }
    let manifest: [String: Any] = [
      "version": 1,
      "bridgeDllSha256": bridgeSHA,
      "fallbackMode": "none",
      "fallbackTarget": NSNull(),
      "fallbackSha256": NSNull(),
    ]
    let data = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
    try data.write(to: prefix.appendingPathComponent(WinePrefixHealthChecker.manifestName))

    let lines = [
      "WINE REGISTRY Version 2",
      "",
      #"[Software\\Wine\\DllOverrides] 1700000000"#,
    ] + WinePrefixHealthChecker.dllOverrideNames.map { "\"\($0)\"=\"native,builtin\"" }
    try (lines.joined(separator: "\n") + "\n").write(
      to: prefix.appendingPathComponent("user.reg"),
      atomically: true,
      encoding: .utf8
    )
  }

  @Test("prefixKind detects cxbottle.conf, bottles parent, and generic prefixes")
  func prefixKindDetection() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let bottlesDirectory = root.appendingPathComponent("Bottles", isDirectory: true)

    let byParent = try makePrefix(at: bottlesDirectory.appendingPathComponent("ByParent", isDirectory: true))
    #expect(
      WinePrefixHealthChecker.prefixKind(at: byParent, crossOverBottlesDirectory: bottlesDirectory)
        == .crossoverBottle
    )

    let byConfig = try makePrefix(at: root.appendingPathComponent("ByConfig", isDirectory: true))
    try Data("<cxbottle/>".utf8).write(to: byConfig.appendingPathComponent("cxbottle.conf"))
    #expect(
      WinePrefixHealthChecker.prefixKind(at: byConfig, crossOverBottlesDirectory: bottlesDirectory)
        == .crossoverBottle
    )

    let generic = try makePrefix(at: root.appendingPathComponent("Generic", isDirectory: true))
    #expect(
      WinePrefixHealthChecker.prefixKind(at: generic, crossOverBottlesDirectory: bottlesDirectory)
        == .genericWinePrefix
    )
  }

  @Test("Valid dosdevices/z: symlink to / is healthy")
  func validZDriveAbsolute() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let prefix = try makePrefix(at: root.appendingPathComponent("Prefix", isDirectory: true))
    try installLayout(at: prefix)

    let report = WinePrefixHealthChecker.inspectPrefix(
      at: prefix,
      crossOverBottlesDirectory: root
    )
    #expect(report.status == .healthy)
  }

  @Test("Relative dosdevices/z: target ../../.. resolving to / is healthy")
  func validZDriveRelativeToRoot() throws {
    let prefix = URL(
      fileURLWithPath: "/tmp/macxinput-zrel-\(UUID().uuidString)",
      isDirectory: true
    )
    defer { try? fm.removeItem(at: prefix) }
    _ = try makePrefix(at: prefix, zDestination: "../../..")
    try installLayout(at: prefix)

    let report = WinePrefixHealthChecker.inspectPrefix(at: prefix)
    #expect(report.status == .healthy)
  }

  @Test("Missing dosdevices/z: symlink is reported")
  func missingZDriveSymlink() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let prefix = try makePrefix(
      at: root.appendingPathComponent("Prefix", isDirectory: true),
      zDestination: nil
    )
    try installLayout(at: prefix)

    let report = WinePrefixHealthChecker.inspectPrefix(at: prefix)
    #expect(
      report.issues.contains(
        .invalidZDriveMapping("missing dosdevices/z: symlink (expected /)")
      )
    )
    #expect(!report.isHealthy)
  }

  @Test("Wrong dosdevices/z: target is reported")
  func wrongZDriveTarget() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let prefix = try makePrefix(
      at: root.appendingPathComponent("Prefix", isDirectory: true),
      zDestination: "/tmp"
    )
    try installLayout(at: prefix)

    let report = WinePrefixHealthChecker.inspectPrefix(at: prefix)
    #expect(
      report.issues.contains(
        .invalidZDriveMapping("points to /tmp (expected /)")
      )
    )
    #expect(!report.isHealthy)
  }

  @Test("discoverAllPrefixURLs merges CrossOver bottles and registered prefixes with dedup")
  func discoverAllPrefixURLsMergesAndDeduplicates() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let bottlesDirectory = root.appendingPathComponent("Bottles", isDirectory: true)
    let alpha = try makePrefix(at: bottlesDirectory.appendingPathComponent("Alpha", isDirectory: true))
    let generic = try makePrefix(at: root.appendingPathComponent("Zeta", isDirectory: true))
    try fm.createDirectory(
      at: bottlesDirectory.appendingPathComponent("NotAPrefix", isDirectory: true),
      withIntermediateDirectories: true
    )

    let registryURL = root.appendingPathComponent("registry.json")
    try WinePrefixRegistry.register(alpha, registryURL: registryURL)
    try WinePrefixRegistry.register(generic, registryURL: registryURL)

    let urls = WinePrefixHealthChecker.discoverAllPrefixURLs(
      crossOverBottlesDirectory: bottlesDirectory,
      registryURL: registryURL
    )
    #expect(urls.map(\.lastPathComponent) == ["Alpha", "Zeta"])
    #expect(urls.count == 2)
  }

  @Test("inspectAllDiscoveredPrefixes includes notInstalled bottles while installed filters them")
  func inspectAllDiscoveredAndInstalled() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let bottlesDirectory = root.appendingPathComponent("Bottles", isDirectory: true)
    let alpha = try makePrefix(at: bottlesDirectory.appendingPathComponent("Alpha", isDirectory: true))
    try installLayout(at: alpha)
    _ = try makePrefix(at: bottlesDirectory.appendingPathComponent("Beta", isDirectory: true))
    let registryURL = root.appendingPathComponent("missing-registry.json")

    let discovered = WinePrefixHealthChecker.inspectAllDiscoveredPrefixes(
      crossOverBottlesDirectory: bottlesDirectory,
      registryURL: registryURL
    )
    #expect(discovered.map(\.prefixName) == ["Alpha", "Beta"])
    #expect(discovered[0].isHealthy)
    #expect(discovered[0].kind == .crossoverBottle)
    #expect(discovered[1].status == .notInstalled)

    let installed = WinePrefixHealthChecker.inspectAllInstalledPrefixes(
      crossOverBottlesDirectory: bottlesDirectory,
      registryURL: registryURL
    )
    #expect(installed.map(\.prefixName) == ["Alpha"])
  }
}

@Suite("WinePrefixBridgeInstaller Generic & Uninstall Tests")
struct WinePrefixBridgeInstallerExtendedTests {
  private var fm: FileManager { .default }

  private func sha256(_ string: String) -> String {
    SHA256.hash(data: Data(string.utf8))
      .map { String(format: "%02x", $0) }
      .joined()
  }

  private func makeRoot() throws -> URL {
    let root = fm.temporaryDirectory
      .appendingPathComponent("MacXInputPrefixInstallerTests-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  @discardableResult
  private func makePrefix(at prefix: URL) throws -> URL {
    try fm.createDirectory(
      at: prefix.appendingPathComponent("drive_c/windows/system32", isDirectory: true),
      withIntermediateDirectories: true
    )
    let dosdevices = prefix.appendingPathComponent("dosdevices", isDirectory: true)
    try fm.createDirectory(at: dosdevices, withIntermediateDirectories: true)
    let zDrive = dosdevices.appendingPathComponent("z:")
    if !fm.fileExists(atPath: zDrive.path) && (try? fm.destinationOfSymbolicLink(atPath: zDrive.path)) == nil {
      try fm.createSymbolicLink(atPath: zDrive.path, withDestinationPath: "/")
    }
    return prefix
  }

  private func system32(_ prefix: URL) -> URL {
    prefix.appendingPathComponent("drive_c/windows/system32", isDirectory: true)
  }

  private func makeSource(
    under root: URL,
    contents: String = "NEW_BRIDGE"
  ) throws -> BundledBridgeDLLSource {
    let directory = root.appendingPathComponent("wine-dll", isDirectory: true)
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    for name in WinePrefixHealthChecker.bridgeDLLNames {
      try contents.write(
        to: directory.appendingPathComponent(name),
        atomically: true,
        encoding: .utf8
      )
    }
    return try #require(BundledBridgeDLLSource.load(from: directory))
  }

  private func writeFile(_ contents: String, to url: URL) throws {
    try contents.write(to: url, atomically: true, encoding: .utf8)
  }

  private func readFile(_ url: URL) throws -> String {
    try String(contentsOf: url, encoding: .utf8)
  }

  private func makeFakeCrossOverHome(under root: URL) throws -> (home: URL, dllURL: URL) {
    let home = root.appendingPathComponent("home", isDirectory: true)
    let dllURL = home.appendingPathComponent(
      "Applications/CrossOver.app/Contents/SharedSupport/CrossOver/lib/wine/x86_64-windows/xinput1_4.dll"
    )
    try fm.createDirectory(
      at: dllURL.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try writeFile("CROSSOVER_XINPUT14", to: dllURL)
    return (home, dllURL)
  }

  @Test("Generic Wine prefix never auto-symlinks CrossOver.app even when it exists")
  func genericPrefixNeverAutoLinksCrossOver() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let prefix = try makePrefix(at: root.appendingPathComponent("Generic", isDirectory: true))
    let source = try makeSource(under: root)
    let (home, crossOverDLL) = try makeFakeCrossOverHome(under: root)
    let bottlesDirectory = root.appendingPathComponent("Bottles", isDirectory: true)
    let registryURL = root.appendingPathComponent("registry.json")

    let plan = try WinePrefixBridgeInstaller.makeInstallPlan(
      prefixURL: prefix,
      source: source,
      explicitFallbackPath: nil,
      environment: [:],
      homeDirectory: home,
      crossOverBottlesDirectory: bottlesDirectory
    )
    #expect(plan.kind == .genericWinePrefix)
    #expect(plan.fallbackAction == .none)

    let report = try WinePrefixBridgeInstaller.apply(
      plan,
      registryURL: registryURL,
      crossOverBottlesDirectory: bottlesDirectory
    )
    #expect(report.status == .healthy)
    let fallbackURL = system32(prefix).appendingPathComponent(
      WinePrefixHealthChecker.fallbackDLLName
    )
    #expect(!fm.fileExists(atPath: fallbackURL.path))
    #expect((try? fm.destinationOfSymbolicLink(atPath: fallbackURL.path)) == nil)
    #expect(fm.fileExists(atPath: crossOverDLL.path))
  }

  @Test("Generic Wine prefix with symlinked original DLL links fallback to resolved target")
  func genericPrefixSymlinkedOriginal() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let prefix = try makePrefix(at: root.appendingPathComponent("Generic", isDirectory: true))
    let source = try makeSource(under: root)
    let target = root.appendingPathComponent("linked-xinput1_4.dll")
    try writeFile("LINKED_ORIGINAL", to: target)
    try fm.createSymbolicLink(
      atPath: system32(prefix).appendingPathComponent("xinput1_4.dll").path,
      withDestinationPath: target.path
    )
    let bottlesDirectory = root.appendingPathComponent("Bottles", isDirectory: true)
    let registryURL = root.appendingPathComponent("registry.json")
    let resolvedTarget = target.standardizedFileURL.resolvingSymlinksInPath()

    let plan = try WinePrefixBridgeInstaller.makeInstallPlan(
      prefixURL: prefix,
      source: source,
      explicitFallbackPath: nil,
      environment: [:],
      homeDirectory: root,
      crossOverBottlesDirectory: bottlesDirectory
    )
    #expect(plan.kind == .genericWinePrefix)
    #expect(plan.fallbackAction == .symlink(target: resolvedTarget))

    let report = try WinePrefixBridgeInstaller.apply(
      plan,
      registryURL: registryURL,
      crossOverBottlesDirectory: bottlesDirectory
    )
    #expect(report.status == .healthy)
    let fallbackURL = system32(prefix).appendingPathComponent(
      WinePrefixHealthChecker.fallbackDLLName
    )
    #expect(
      try fm.destinationOfSymbolicLink(atPath: fallbackURL.path) == resolvedTarget.path
    )
  }

  @Test("Generic Wine prefix with regular original DLL copies its backup to fallback")
  func genericPrefixRegularOriginal() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let prefix = try makePrefix(at: root.appendingPathComponent("Generic", isDirectory: true))
    let source = try makeSource(under: root)
    let originalURL = system32(prefix).appendingPathComponent("xinput1_4.dll")
    let backupURL = system32(prefix).appendingPathComponent("xinput1_4.dll.macxinput.bak")
    try writeFile("ORIGINAL_XINPUT14", to: originalURL)
    let bottlesDirectory = root.appendingPathComponent("Bottles", isDirectory: true)
    let registryURL = root.appendingPathComponent("registry.json")

    let plan = try WinePrefixBridgeInstaller.makeInstallPlan(
      prefixURL: prefix,
      source: source,
      explicitFallbackPath: nil,
      environment: [:],
      homeDirectory: root,
      crossOverBottlesDirectory: bottlesDirectory
    )
    #expect(plan.fallbackAction == .copyFromFile(sourceURL: backupURL))

    let report = try WinePrefixBridgeInstaller.apply(
      plan,
      registryURL: registryURL,
      crossOverBottlesDirectory: bottlesDirectory
    )
    #expect(report.status == .healthy)
    let fallbackURL = system32(prefix).appendingPathComponent(
      WinePrefixHealthChecker.fallbackDLLName
    )
    #expect(try readFile(fallbackURL) == "ORIGINAL_XINPUT14")
    #expect(try readFile(backupURL) == "ORIGINAL_XINPUT14")
    let manifestData = try Data(
      contentsOf: prefix.appendingPathComponent(WinePrefixHealthChecker.manifestName)
    )
    let manifest = try #require(
      JSONSerialization.jsonObject(with: manifestData) as? [String: Any]
    )
    #expect(manifest["fallbackMode"] as? String == "copy")
    #expect(manifest["fallbackSha256"] as? String == sha256("ORIGINAL_XINPUT14"))
  }

  @Test("CrossOver bottle auto-symlinks CrossOver.app xinput1_4.dll")
  func crossoverBottleAutoLinksCrossOver() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let bottlesDirectory = root.appendingPathComponent("Bottles", isDirectory: true)
    let prefix = try makePrefix(
      at: bottlesDirectory.appendingPathComponent("GameBottle", isDirectory: true)
    )
    let source = try makeSource(under: root)
    let (home, crossOverDLL) = try makeFakeCrossOverHome(under: root)
    let registryURL = root.appendingPathComponent("registry.json")

    let plan = try WinePrefixBridgeInstaller.makeInstallPlan(
      prefixURL: prefix,
      source: source,
      explicitFallbackPath: nil,
      environment: [:],
      homeDirectory: home,
      crossOverBottlesDirectory: bottlesDirectory
    )
    #expect(plan.kind == .crossoverBottle)
    #expect(plan.fallbackAction == .symlink(target: crossOverDLL))

    let report = try WinePrefixBridgeInstaller.apply(
      plan,
      registryURL: registryURL,
      crossOverBottlesDirectory: bottlesDirectory
    )
    #expect(report.status == .healthy)
    let fallbackURL = system32(prefix).appendingPathComponent(
      WinePrefixHealthChecker.fallbackDLLName
    )
    #expect(
      try fm.destinationOfSymbolicLink(atPath: fallbackURL.path) == crossOverDLL.path
    )
  }

  @Test("resolvePrefixURL resolves direct prefixes and wrapper app bundles")
  func resolvePrefixURLCases() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }

    let direct = try makePrefix(at: root.appendingPathComponent("Direct", isDirectory: true))
    #expect(WinePrefixBridgeInstaller.resolvePrefixURL(from: direct) == direct)

    let wrapper = root.appendingPathComponent("Game.app", isDirectory: true)
    let inner = try makePrefix(
      at: wrapper.appendingPathComponent("Contents/SharedSupport/prefix", isDirectory: true)
    )
    #expect(WinePrefixBridgeInstaller.resolvePrefixURL(from: wrapper) == inner)

    let plain = root.appendingPathComponent("Plain", isDirectory: true)
    try fm.createDirectory(at: plain, withIntermediateDirectories: true)
    #expect(WinePrefixBridgeInstaller.resolvePrefixURL(from: plain) == nil)
  }

  @Test("Uninstall restores backups, removes markers/files, strips overrides, unregisters")
  func uninstallRestoresAndCleansUp() throws {
    let root = try makeRoot()
    defer { try? fm.removeItem(at: root) }
    let bottlesDirectory = root.appendingPathComponent("Bottles", isDirectory: true)
    let prefix = try makePrefix(
      at: bottlesDirectory.appendingPathComponent("UninstallBottle", isDirectory: true)
    )
    let source = try makeSource(under: root)
    let sys32 = system32(prefix)
    try writeFile("ORIGINAL_14", to: sys32.appendingPathComponent("xinput1_4.dll"))

    let userReg = prefix.appendingPathComponent("user.reg")
    let originalUserReg = [
      "WINE REGISTRY Version 2",
      "",
      #"[Software\\Wine\\DllOverrides] 1700000000"#,
      #""foo"="native""#,
      #""oldgame"="native,builtin""#,
      "",
      #"[Software\\Wine\\Other]"#,
      #""xinput1_4"="keepme""#,
    ].joined(separator: "\n") + "\n"
    try writeFile(originalUserReg, to: userReg)

    let fallbackSource = root.appendingPathComponent("wine-xinput1_4.dll")
    try writeFile("WINE_FALLBACK", to: fallbackSource)
    let registryURL = root.appendingPathComponent("registry.json")

    let installPlan = try WinePrefixBridgeInstaller.makeInstallPlan(
      prefixURL: prefix,
      source: source,
      explicitFallbackPath: fallbackSource.path,
      environment: [:],
      homeDirectory: root,
      crossOverBottlesDirectory: bottlesDirectory
    )
    #expect(installPlan.kind == .crossoverBottle)
    let installReport = try WinePrefixBridgeInstaller.apply(
      installPlan,
      registryURL: registryURL,
      crossOverBottlesDirectory: bottlesDirectory
    )
    #expect(installReport.status == .healthy)
    let normalizedPrefix = prefix.standardizedFileURL.resolvingSymlinksInPath().path
    #expect(
      WinePrefixRegistry.load(from: registryURL).contains {
        $0.standardizedFileURL.resolvingSymlinksInPath().path == normalizedPrefix
      }
    )

    let uninstallPlan = try WinePrefixBridgeInstaller.makeUninstallPlan(
      prefixURL: prefix,
      crossOverBottlesDirectory: bottlesDirectory
    )
    #expect(uninstallPlan.prefixName == "UninstallBottle")
    #expect(uninstallPlan.kind == .crossoverBottle)
    let byName = Dictionary(
      uniqueKeysWithValues: uninstallPlan.dllActions.map { ($0.name, $0) }
    )
    #expect(
      byName["xinput1_4.dll"]?.kind
        == .restoreBackup(
          backupURL: sys32.appendingPathComponent("xinput1_4.dll.macxinput.bak")
        )
    )
    #expect(
      byName["xinput1_3.dll"]?.kind
        == .removeInstalled(
          absentMarkerURL: sys32.appendingPathComponent("xinput1_3.dll.macxinput.absent")
        )
    )
    #expect(
      byName["xinput9_1_0.dll"]?.kind
        == .removeInstalled(
          absentMarkerURL: sys32.appendingPathComponent("xinput9_1_0.dll.macxinput.absent")
        )
    )
    let summary = uninstallPlan.confirmationSummary
    #expect(summary.contains("UninstallBottle"))
    #expect(summary.contains(prefix.path))
    #expect(summary.contains(installPlan.fallbackDestinationURL.path))
    #expect(summary.contains(uninstallPlan.manifestURL.path))
    #expect(summary.contains(userReg.path))

    let uninstallReport = try WinePrefixBridgeInstaller.apply(
      uninstallPlan,
      registryURL: registryURL,
      crossOverBottlesDirectory: bottlesDirectory
    )
    #expect(uninstallReport.status == .notInstalled)
    #expect(!uninstallReport.isInstalled)

    #expect(try readFile(sys32.appendingPathComponent("xinput1_4.dll")) == "ORIGINAL_14")
    #expect(
      !fm.fileExists(
        atPath: sys32.appendingPathComponent("xinput1_4.dll.macxinput.bak").path
      )
    )
    #expect(!fm.fileExists(atPath: sys32.appendingPathComponent("xinput1_3.dll").path))
    #expect(
      !fm.fileExists(
        atPath: sys32.appendingPathComponent("xinput1_3.dll.macxinput.absent").path
      )
    )
    #expect(!fm.fileExists(atPath: sys32.appendingPathComponent("xinput9_1_0.dll").path))
    #expect(
      !fm.fileExists(
        atPath: sys32.appendingPathComponent("xinput9_1_0.dll.macxinput.absent").path
      )
    )
    #expect(!fm.fileExists(atPath: installPlan.fallbackDestinationURL.path))
    #expect(!fm.fileExists(atPath: uninstallPlan.manifestURL.path))

    let updatedReg = try readFile(userReg)
    #expect(updatedReg.contains(#""foo"="native""#))
    #expect(updatedReg.contains(#""oldgame"="native,builtin""#))
    #expect(updatedReg.contains(#"[Software\\Wine\\Other]"#))
    #expect(updatedReg.contains(#""xinput1_4"="keepme""#))
    for name in WinePrefixHealthChecker.dllOverrideNames {
      #expect(!updatedReg.contains("\"\(name)\"=\"native,builtin\""))
    }
    #expect(WinePrefixRegistry.load(from: registryURL).isEmpty)
  }
}



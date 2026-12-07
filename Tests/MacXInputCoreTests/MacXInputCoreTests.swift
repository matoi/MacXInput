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
        "045E:028E:if=0:sn=ABC123": .crossoverXInput,
        "045E:028E:if=0:sn=DEF456": .keyboard,
        "045E:028E:if=0": .crossoverXInput,
      ]
    )

    try settings.save(to: url)
    let loaded = try ControllerSettings.load(from: url)
    #expect(loaded == settings)
    #expect(loaded.outputMode(forPersistenceKey: "045E:028E:if=0:sn=ABC123") == .crossoverXInput)
    #expect(loaded.outputMode(forPersistenceKey: "045E:028E:if=0:sn=DEF456") == .keyboard)
  }

  @Test("Decodes minimal and partial JSON using defaults")
  func decodesLegacyOrMinimalJson() throws {
    let empty = try JSONDecoder().decode(ControllerSettings.self, from: Data("{}".utf8))
    #expect(empty.defaultOutputMode == .keyboard)
    #expect(empty.outputModes.isEmpty)

    let partial = try JSONDecoder().decode(
      ControllerSettings.self,
      from: Data(#"{"outputModes":{"045E:028E:if=0":"crossoverXInput"}}"#.utf8)
    )
    #expect(partial.defaultOutputMode == .keyboard)
    #expect(partial.outputModes["045E:028E:if=0"] == .crossoverXInput)

    let missingOutputModes = try JSONDecoder().decode(
      ControllerSettings.self,
      from: Data(#"{"defaultOutputMode":"crossoverXInput"}"#.utf8)
    )
    #expect(missingOutputModes.defaultOutputMode == .crossoverXInput)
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
      outputModes: [key: .crossoverXInput]
    )
    #expect(
      XUSBControllerManager.resolveOutputMode(
        for: device,
        settings: persisted,
        sessionOverrides: [:]
      ) == .crossoverXInput
    )

    let defaultOnly = ControllerSettings(defaultOutputMode: .crossoverXInput)
    #expect(
      XUSBControllerManager.resolveOutputMode(
        for: device,
        settings: defaultOnly,
        sessionOverrides: [:]
      ) == .crossoverXInput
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
      outputModes: [first.persistenceKey: .crossoverXInput]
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
      ) == .crossoverXInput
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
      #expect(allocator.assign(ids[index], mode: .crossoverXInput) == index)
    }
    #expect(allocator.usedSlots == Set(0..<4))

    // Boundary: a 5th crossover controller cannot be assigned.
    #expect(allocator.assign(ids[4], mode: .crossoverXInput) == nil)
    #expect(allocator.assignedSlot(for: ids[4]) == nil)

    // Switching one controller to keyboard frees its slot.
    #expect(allocator.assign(ids[0], mode: .keyboard) == nil)
    #expect(allocator.assignedSlot(for: ids[0]) == nil)
    #expect(allocator.usedSlots == Set(1..<4))

    // The waiting 5th controller can now reuse the freed slot.
    #expect(allocator.assign(ids[4], mode: .crossoverXInput) == 0)
    #expect(allocator.usedSlots == Set(0..<4))
  }

  @Test("Keyboard controllers never consume player slots")
  func keyboardDoesNotConsumeSlots() {
    var allocator = PlayerSlotAllocator()
    let keyboardID = ControllerID(locationID: 10, interfaceNumber: 0)
    let crossoverID = ControllerID(locationID: 11, interfaceNumber: 0)

    #expect(allocator.assign(keyboardID, mode: .keyboard) == nil)
    #expect(allocator.usedSlots.isEmpty)
    #expect(allocator.assign(crossoverID, mode: .crossoverXInput) == 0)
    #expect(allocator.assignedSlot(for: keyboardID) == nil)
  }

  @Test("Reassigning an already allocated crossover controller is idempotent")
  func repeatedAssignmentIsStable() {
    var allocator = PlayerSlotAllocator()
    let id = ControllerID(locationID: 20, interfaceNumber: 0)

    #expect(allocator.assign(id, mode: .crossoverXInput) == 0)
    #expect(allocator.assign(id, mode: .crossoverXInput) == 0)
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
}

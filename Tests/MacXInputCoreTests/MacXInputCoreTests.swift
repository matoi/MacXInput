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

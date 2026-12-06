import Foundation

/// Compact bitmask representing all digital controls (buttons + LT/RT) for single-instruction diffing.
public struct DigitalState: OptionSet, Hashable, Sendable {
  public let rawValue: UInt32

  @inlinable
  public init(rawValue: UInt32) {
    self.rawValue = rawValue
  }

  @inlinable
  public static func from(
    state: XInputState,
    triggerThreshold: UInt8 = 32,
    leftStickAsDpad: Bool = true,
    stickDeadzone: Int16 = 16384
  ) -> DigitalState {
    var bits = UInt32(state.buttons.rawValue)
    if state.leftTrigger >= triggerThreshold {
      bits |= (1 << 16)
    }
    if state.rightTrigger >= triggerThreshold {
      bits |= (1 << 17)
    }
    if leftStickAsDpad {
      let threshold = Int32(max(1, stickDeadzone))
      let lx = Int32(state.leftStickX)
      let ly = Int32(state.leftStickY)
      if ly >= threshold { bits |= (1 << 0) }       // Up (+Y in XUSB)
      if ly <= -threshold { bits |= (1 << 1) }      // Down (-Y in XUSB)
      if lx <= -threshold { bits |= (1 << 2) }      // Left (-X)
      if lx >= threshold { bits |= (1 << 3) }       // Right (+X)
    }
    return DigitalState(rawValue: bits)
  }

  @inlinable
  public static func bit(for control: DigitalControl) -> UInt32 {
    switch control {
    case .dpadUp: return 1 << 0
    case .dpadDown: return 1 << 1
    case .dpadLeft: return 1 << 2
    case .dpadRight: return 1 << 3
    case .start: return 1 << 4
    case .back: return 1 << 5
    case .leftThumb: return 1 << 6
    case .rightThumb: return 1 << 7
    case .leftShoulder: return 1 << 8
    case .rightShoulder: return 1 << 9
    case .guide: return 1 << 10
    case .a: return 1 << 12
    case .b: return 1 << 13
    case .x: return 1 << 14
    case .y: return 1 << 15
    case .leftTrigger: return 1 << 16
    case .rightTrigger: return 1 << 17
    }
  }
}

/// Precompiled binding entry for zero-allocation hot-path keyboard dispatch.
public struct CompiledKeyBinding: Equatable, Sendable {
  public let bitMask: UInt32
  public let keyCode: UInt16

  @inlinable
  public init(bitMask: UInt32, keyCode: UInt16) {
    self.bitMask = bitMask
    self.keyCode = keyCode
  }
}

/// Keyboard mapping configuration (human-readable JSON -> precompiled bitmask array).
public struct KeyboardProfile: Codable, Equatable, Sendable {
  public var triggerThreshold: UInt8
  public var leftStickAsDpad: Bool
  public var stickDeadzone: Int16
  public var bindings: [String: String]

  public init(
    triggerThreshold: UInt8 = 32,
    leftStickAsDpad: Bool = true,
    stickDeadzone: Int16 = 16384,
    bindings: [String: String]
  ) {
    self.triggerThreshold = triggerThreshold
    self.leftStickAsDpad = leftStickAsDpad
    self.stickDeadzone = stickDeadzone
    self.bindings = bindings
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.triggerThreshold = try container.decodeIfPresent(UInt8.self, forKey: .triggerThreshold) ?? 32
    self.leftStickAsDpad = try container.decodeIfPresent(Bool.self, forKey: .leftStickAsDpad) ?? true
    self.stickDeadzone = try container.decodeIfPresent(Int16.self, forKey: .stickDeadzone) ?? 16384
    self.bindings = try container.decode([String: String].self, forKey: .bindings)
  }

  /// Fighting-game default aligned 1:1 with Street Fighter 6 PC default keyboard bindings
  /// (WASD + U/I/O/Y & J/K/L/H, all ASCII letters so both US and JIS keyboards match identically).
  public static let fightingDefault = KeyboardProfile(
    triggerThreshold: 32,
    bindings: [
      "up": "w",
      "down": "s",
      "left": "a",
      "right": "d",
      "x": "u",       // LP / Light
      "y": "i",       // MP / Special
      "rb": "o",      // HP / Drive Parry
      "lb": "y",      // Drive Impact
      "a": "j",       // LK / Medium
      "b": "k",       // MK / Heavy
      "rt": "l",      // HK / Auto-Assist
      "lt": "h",      // Throw
      "start": "tab",
      "back": "space",
      "guide": "escape",
      "l3": "n",
      "r3": "m",
    ]
  )

  /// Compiles the profile into a flat array for zero-allocation hot-path lookups.
  public func compile() throws -> [CompiledKeyBinding] {
    var result: [CompiledKeyBinding] = []
    result.reserveCapacity(bindings.count)

    for (controlName, keyName) in bindings {
      guard let control = DigitalControl(rawValue: controlName.lowercased()) else {
        throw KeyMapError.unknownControl(controlName)
      }
      guard let keyCode = MacKeyCode.resolve(keyName) else {
        throw KeyMapError.unknownKey(keyName)
      }
      result.append(CompiledKeyBinding(bitMask: DigitalState.bit(for: control), keyCode: keyCode))
    }

    return result
  }

  public static func load(from url: URL) throws -> KeyboardProfile {
    let data = try Data(contentsOf: url)
    return try JSONDecoder().decode(KeyboardProfile.self, from: data)
  }
}

public enum KeyMapError: Error, Equatable, CustomStringConvertible {
  case unknownControl(String)
  case unknownKey(String)

  public var description: String {
    switch self {
    case .unknownControl(let name): return "Unknown controller input: '\(name)'"
    case .unknownKey(let name): return "Unknown macOS key name: '\(name)'"
    }
  }
}

/// Standard US ANSI macOS virtual keycodes (Carbon HIToolbox Events.h).
public enum MacKeyCode {
  private static let table: [String: UInt16] = [
    "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05,
    "z": 0x06, "x": 0x07, "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C,
    "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10, "t": 0x11,
    "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17,
    "equal": 0x18, "9": 0x19, "7": 0x1A, "minus": 0x1B, "8": 0x1C, "0": 0x1D,
    "rightbracket": 0x1E, "o": 0x1F, "u": 0x20, "leftbracket": 0x21,
    "i": 0x22, "p": 0x23, "return": 0x24, "enter": 0x24,
    "l": 0x25, "j": 0x26, "quote": 0x27, "k": 0x28, "semicolon": 0x29,
    "backslash": 0x2A, "comma": 0x2B, "slash": 0x2C, "n": 0x2D, "m": 0x2E,
    "period": 0x2F, "tab": 0x30, "space": 0x31, "grave": 0x32,
    "delete": 0x33, "backspace": 0x33, "escape": 0x35, "esc": 0x35,
    "left": 0x7B, "right": 0x7C, "down": 0x7D, "up": 0x7E,
    "lshift": 0x38, "rshift": 0x3C, "lctrl": 0x3B, "lalt": 0x3A,
  ]

  public static func resolve(_ name: String) -> UInt16? {
    let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if let code = table[normalized] {
      return code
    }
    if normalized.hasPrefix("0x"), let hex = UInt16(normalized.dropFirst(2), radix: 16) {
      return hex
    }
    return nil
  }
}

/// Bitmask matching the standard Xbox 360 XUSB 16-bit button field (bytes 2..3, little-endian).
public struct XInputButtons: OptionSet, Hashable, Sendable {
  public let rawValue: UInt16

  @inlinable
  public init(rawValue: UInt16) {
    self.rawValue = rawValue
  }

  public static let dpadUp        = XInputButtons(rawValue: 1 << 0)
  public static let dpadDown      = XInputButtons(rawValue: 1 << 1)
  public static let dpadLeft      = XInputButtons(rawValue: 1 << 2)
  public static let dpadRight     = XInputButtons(rawValue: 1 << 3)
  public static let start         = XInputButtons(rawValue: 1 << 4)
  public static let back          = XInputButtons(rawValue: 1 << 5)
  public static let leftThumb     = XInputButtons(rawValue: 1 << 6)
  public static let rightThumb    = XInputButtons(rawValue: 1 << 7)
  public static let leftShoulder  = XInputButtons(rawValue: 1 << 8)
  public static let rightShoulder = XInputButtons(rawValue: 1 << 9)
  public static let guide         = XInputButtons(rawValue: 1 << 10)
  // Bit 11 is reserved in XUSB.
  public static let a             = XInputButtons(rawValue: 1 << 12)
  public static let b             = XInputButtons(rawValue: 1 << 13)
  public static let x             = XInputButtons(rawValue: 1 << 14)
  public static let y             = XInputButtons(rawValue: 1 << 15)

  /// Ordered list of named buttons for diagnostics and mapping.
  public static let allNamed: [(name: String, button: XInputButtons)] = [
    ("UP", .dpadUp),
    ("DOWN", .dpadDown),
    ("LEFT", .dpadLeft),
    ("RIGHT", .dpadRight),
    ("START", .start),
    ("BACK", .back),
    ("L3", .leftThumb),
    ("R3", .rightThumb),
    ("LB", .leftShoulder),
    ("RB", .rightShoulder),
    ("GUIDE", .guide),
    ("A", .a),
    ("B", .b),
    ("X", .x),
    ("Y", .y),
  ]

  public var activeNames: [String] {
    Self.allNamed.compactMap { contains($0.button) ? $0.name : nil }
  }
}

/// Zero-allocation snapshot of a standard XInput controller report.
public struct XInputState: Equatable, Sendable {
  public var buttons: XInputButtons
  public var leftTrigger: UInt8
  public var rightTrigger: UInt8
  public var leftStickX: Int16
  public var leftStickY: Int16
  public var rightStickX: Int16
  public var rightStickY: Int16

  @inlinable
  public init(
    buttons: XInputButtons = [],
    leftTrigger: UInt8 = 0,
    rightTrigger: UInt8 = 0,
    leftStickX: Int16 = 0,
    leftStickY: Int16 = 0,
    rightStickX: Int16 = 0,
    rightStickY: Int16 = 0
  ) {
    self.buttons = buttons
    self.leftTrigger = leftTrigger
    self.rightTrigger = rightTrigger
    self.leftStickX = leftStickX
    self.leftStickY = leftStickY
    self.rightStickX = rightStickX
    self.rightStickY = rightStickY
  }

  public static let neutral = XInputState()
}

/// Digital control identifiers including analog triggers treated as digital thresholds.
public enum DigitalControl: String, CaseIterable, Codable, Hashable, Sendable {
  case dpadUp = "up"
  case dpadDown = "down"
  case dpadLeft = "left"
  case dpadRight = "right"
  case start = "start"
  case back = "back"
  case leftThumb = "l3"
  case rightThumb = "r3"
  case leftShoulder = "lb"
  case rightShoulder = "rb"
  case guide = "guide"
  case a = "a"
  case b = "b"
  case x = "x"
  case y = "y"
  case leftTrigger = "lt"
  case rightTrigger = "rt"
}

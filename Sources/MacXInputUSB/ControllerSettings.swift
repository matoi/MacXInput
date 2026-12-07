import Foundation

/// Per-controller output mode selection persisted to `~/.config/macxinput/settings.json`.
///
/// Modes are keyed by `XUSBDeviceInfo.persistenceKey`, which combines VID/PID, interface number,
/// and an optional USB serial number. When multiple controllers share the same persistence key
/// (for example identical pads without serial numbers), the on-disk value is shared while
/// in-session overrides remain independent per `ControllerID`.
public struct ControllerSettings: Codable, Equatable, Sendable {
  /// Fallback mode used when no per-controller entry is stored.
  public var defaultOutputMode: OutputMode

  /// Persisted output mode per `XUSBDeviceInfo.persistenceKey`.
  public var outputModes: [String: OutputMode]

  /// Persisted enabled/disabled state per `XUSBDeviceInfo.persistenceKey` (default: `true`).
  public var enabledStates: [String: Bool]

  /// Persisted preferred XInput player slot (`0..<4`) per `XUSBDeviceInfo.persistenceKey`.
  /// Absence means automatic slot assignment.
  public var preferredPlayerSlots: [String: Int]

  public init(
    defaultOutputMode: OutputMode = .keyboard,
    outputModes: [String: OutputMode] = [:],
    enabledStates: [String: Bool] = [:],
    preferredPlayerSlots: [String: Int] = [:]
  ) {
    self.defaultOutputMode = defaultOutputMode
    self.outputModes = outputModes
    self.enabledStates = enabledStates
    self.preferredPlayerSlots = preferredPlayerSlots
  }

  private enum CodingKeys: String, CodingKey {
    case defaultOutputMode
    case outputModes
    case enabledStates
    case preferredPlayerSlots
  }

  /// Decodes legacy or minimal JSON (`{}` / missing fields) using safe defaults.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.defaultOutputMode =
      try container.decodeIfPresent(OutputMode.self, forKey: .defaultOutputMode) ?? .keyboard
    self.outputModes =
      try container.decodeIfPresent([String: OutputMode].self, forKey: .outputModes) ?? [:]
    self.enabledStates =
      try container.decodeIfPresent([String: Bool].self, forKey: .enabledStates) ?? [:]
    self.preferredPlayerSlots =
      try container.decodeIfPresent([String: Int].self, forKey: .preferredPlayerSlots) ?? [:]
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(defaultOutputMode, forKey: .defaultOutputMode)
    try container.encode(outputModes, forKey: .outputModes)
    if !enabledStates.isEmpty {
      try container.encode(enabledStates, forKey: .enabledStates)
    }
    if !preferredPlayerSlots.isEmpty {
      try container.encode(preferredPlayerSlots, forKey: .preferredPlayerSlots)
    }
  }

  /// Default on-disk location: `~/.config/macxinput/settings.json`.
  public static var defaultURL: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".config/macxinput/settings.json")
  }

  /// Resolves the mode for a persisted device key, falling back to `defaultOutputMode`.
  public func outputMode(forPersistenceKey key: String) -> OutputMode {
    outputModes[key] ?? defaultOutputMode
  }

  /// Records the mode for a persisted device key.
  public mutating func setOutputMode(_ mode: OutputMode, forPersistenceKey key: String) {
    outputModes[key] = mode
  }

  /// Resolves the enabled state for a persisted device key, defaulting to `true`.
  public func isEnabled(forPersistenceKey key: String) -> Bool {
    enabledStates[key] ?? true
  }

  /// Records the enabled state for a persisted device key.
  public mutating func setEnabled(_ enabled: Bool, forPersistenceKey key: String) {
    enabledStates[key] = enabled
  }

  /// Resolves the preferred XInput slot (`0..<maxSlots`) for a persisted device key, or `nil` for Auto.
  public func preferredPlayerSlot(
    forPersistenceKey key: String,
    capacity: Int = SharedMemoryLayout.maxSlots
  ) -> Int? {
    guard let slot = preferredPlayerSlots[key], slot >= 0, slot < capacity else {
      return nil
    }
    return slot
  }

  /// Records or clears (`nil` / out-of-range) the preferred XInput slot for a persisted device key.
  public mutating func setPreferredPlayerSlot(
    _ slot: Int?,
    forPersistenceKey key: String,
    capacity: Int = SharedMemoryLayout.maxSlots
  ) {
    if let slot, slot >= 0, slot < capacity {
      preferredPlayerSlots[key] = slot
    } else {
      preferredPlayerSlots.removeValue(forKey: key)
    }
  }

  /// Loads settings from disk.
  public static func load(from url: URL = defaultURL) throws -> ControllerSettings {
    let data = try Data(contentsOf: url)
    return try JSONDecoder().decode(ControllerSettings.self, from: data)
  }

  /// Writes settings to disk, creating the parent directory when necessary.
  public func save(to url: URL = defaultURL) throws {
    let directory = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(self).write(to: url, options: .atomic)
  }
}

/// Assigns CrossOver XInput shared-memory player slots (0..3) to controllers.
///
/// Only `.crossoverXInput` controllers consume a slot. Switching a controller to `.keyboard`
/// releases its slot so another controller can reuse it.
public struct PlayerSlotAllocator: Equatable, Sendable {
  public private(set) var assignments: [ControllerID: Int]

  public init(assignments: [ControllerID: Int] = [:]) {
    self.assignments = assignments
  }

  public var usedSlots: Set<Int> {
    Set(assignments.values)
  }

  public func assignedSlot(for id: ControllerID) -> Int? {
    assignments[id]
  }

  /// Returns the slot for `id`, allocating the lowest free slot when needed.
  ///
  /// Passing `.keyboard` releases any existing assignment and returns `nil`.
  /// Returns `nil` when all `capacity` slots are occupied.
  @discardableResult
  public mutating func assign(
    _ id: ControllerID,
    mode: OutputMode,
    capacity: Int = SharedMemoryLayout.maxSlots
  ) -> Int? {
    assign(id, mode: mode, enabled: true, preferredSlot: nil, capacity: capacity).slot
  }

  /// Assigns a slot for `id` with support for disabled release and preferred slot (`0..<capacity`).
  ///
  /// - When `mode != .crossoverXInput` or `!enabled`, releases `id` and returns `(nil, nil)`.
  /// - When `preferredSlot` is valid and occupied by another controller `other`:
  ///   - Swaps slots if `id` already held one.
  ///   - Otherwise moves `other` to the lowest free slot (or evicts `other` if full).
  ///   Returns `(preferredSlot, other)`.
  @discardableResult
  public mutating func assign(
    _ id: ControllerID,
    mode: OutputMode,
    enabled: Bool,
    preferredSlot: Int?,
    capacity: Int = SharedMemoryLayout.maxSlots
  ) -> (slot: Int?, displacedID: ControllerID?) {
    guard mode == .crossoverXInput && enabled else {
      assignments.removeValue(forKey: id)
      return (nil, nil)
    }

    if let preferredSlot, preferredSlot >= 0, preferredSlot < capacity {
      if assignments[id] == preferredSlot {
        return (preferredSlot, nil)
      }

      let previousSlot = assignments[id]
      let occupant = assignments.first(where: { $0.key != id && $0.value == preferredSlot })?.key
      assignments[id] = preferredSlot

      if let occupant {
        if let previousSlot {
          assignments[occupant] = previousSlot
        } else if let freeSlot = (0..<capacity).first(where: {
          $0 != preferredSlot && !Set(assignments.values).contains($0)
        }) {
          assignments[occupant] = freeSlot
        } else {
          assignments.removeValue(forKey: occupant)
        }
        return (preferredSlot, occupant)
      }
      return (preferredSlot, nil)
    }

    if let existing = assignments[id] {
      return (existing, nil)
    }
    guard let slot = (0..<capacity).first(where: { !usedSlots.contains($0) }) else {
      return (nil, nil)
    }
    assignments[id] = slot
    return (slot, nil)
  }

  public mutating func release(_ id: ControllerID) {
    assignments.removeValue(forKey: id)
  }
}

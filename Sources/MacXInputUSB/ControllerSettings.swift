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

  public init(
    defaultOutputMode: OutputMode = .keyboard,
    outputModes: [String: OutputMode] = [:]
  ) {
    self.defaultOutputMode = defaultOutputMode
    self.outputModes = outputModes
  }

  private enum CodingKeys: String, CodingKey {
    case defaultOutputMode
    case outputModes
  }

  /// Decodes legacy or minimal JSON (`{}` / missing fields) using safe defaults.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.defaultOutputMode =
      try container.decodeIfPresent(OutputMode.self, forKey: .defaultOutputMode) ?? .keyboard
    self.outputModes =
      try container.decodeIfPresent([String: OutputMode].self, forKey: .outputModes) ?? [:]
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(defaultOutputMode, forKey: .defaultOutputMode)
    try container.encode(outputModes, forKey: .outputModes)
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
    guard mode == .crossoverXInput else {
      assignments.removeValue(forKey: id)
      return nil
    }
    if let existing = assignments[id] {
      return existing
    }
    guard let slot = (0..<capacity).first(where: { !usedSlots.contains($0) }) else {
      return nil
    }
    assignments[id] = slot
    return slot
  }

  public mutating func release(_ id: ControllerID) {
    assignments.removeValue(forKey: id)
  }
}

import Foundation

/// Source priority used to fill game-facing player slots configured as Auto.
public enum SlotPriority: String, Codable, Sendable, Equatable {
  case macXInputFirst
  case wineNativeFirst
}

/// Persisted route for one game-facing XInput player slot.
public enum PlayerSlotRoute: Codable, Equatable, Sendable {
  case auto
  case none
  case macXInput(persistenceKey: String)
  case wineNative(Int)

  private enum CodingKeys: String, CodingKey {
    case type
    case persistenceKey
    case wineSlot
  }

  private enum RouteType: String, Codable {
    case auto
    case none
    case macXInput
    case wineNative
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(RouteType.self, forKey: .type) {
    case .auto:
      self = .auto
    case .none:
      self = .none
    case .macXInput:
      self = .macXInput(persistenceKey: try container.decode(String.self, forKey: .persistenceKey))
    case .wineNative:
      self = .wineNative(try container.decode(Int.self, forKey: .wineSlot))
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .auto:
      try container.encode(RouteType.auto, forKey: .type)
    case .none:
      try container.encode(RouteType.none, forKey: .type)
    case .macXInput(let persistenceKey):
      try container.encode(RouteType.macXInput, forKey: .type)
      try container.encode(persistenceKey, forKey: .persistenceKey)
    case .wineNative(let wineSlot):
      try container.encode(RouteType.wineNative, forKey: .type)
      try container.encode(wineSlot, forKey: .wineSlot)
    }
  }

  fileprivate var isUniqueSource: Bool {
    switch self {
    case .macXInput, .wineNative:
      return true
    case .auto, .none:
      return false
    }
  }

  fileprivate func sanitized(capacity: Int) -> PlayerSlotRoute {
    switch self {
    case .auto, .none:
      return self
    case .macXInput(let persistenceKey):
      return persistenceKey.isEmpty ? .auto : self
    case .wineNative(let wineSlot):
      guard wineSlot >= 0 && wineSlot < capacity else { return .auto }
      return self
    }
  }
}

/// Per-controller and player-slot settings persisted to `~/.config/macxinput/settings.json`.
///
/// Controller modes are keyed by `XUSBDeviceInfo.persistenceKey`, which combines VID/PID,
/// interface number, and an optional USB serial number. Player routes use game-facing slots
/// `0..3`, independently of the shared-memory source slot assigned to each connected device.
public struct ControllerSettings: Codable, Equatable, Sendable {
  /// Fallback mode used when no per-controller entry is stored.
  public var defaultOutputMode: OutputMode

  /// Persisted output mode per `XUSBDeviceInfo.persistenceKey`.
  public var outputModes: [String: OutputMode]

  /// Persisted enabled/disabled state per `XUSBDeviceInfo.persistenceKey` (default: `true`).
  public var enabledStates: [String: Bool]

  /// Legacy per-controller preference, kept synchronized with explicit MacXInput routes.
  public var preferredPlayerSlots: [String: Int]

  /// Priority used for Auto routes (default: MacXInput first).
  public var slotPriority: SlotPriority

  /// Explicit game-facing player routes. Missing entries mean Auto.
  public var playerSlotRoutes: [Int: PlayerSlotRoute]

  /// When `false` (default), player slots stay latched to their controller across disconnects.
  public var autoReassignSlots: Bool

  public init(
    defaultOutputMode: OutputMode = .keyboard,
    outputModes: [String: OutputMode] = [:],
    enabledStates: [String: Bool] = [:],
    preferredPlayerSlots: [String: Int] = [:],
    slotPriority: SlotPriority = .macXInputFirst,
    playerSlotRoutes: [Int: PlayerSlotRoute] = [:],
    autoReassignSlots: Bool = false
  ) {
    self.defaultOutputMode = defaultOutputMode
    self.outputModes = outputModes
    self.enabledStates = enabledStates
    self.preferredPlayerSlots = preferredPlayerSlots
    self.slotPriority = slotPriority
    self.playerSlotRoutes = playerSlotRoutes.reduce(into: [:]) { result, entry in
      let route = entry.value.sanitized(capacity: SharedMemoryLayout.maxSlots)
      if entry.key >= 0 && entry.key < SharedMemoryLayout.maxSlots && route != .auto {
        result[entry.key] = route
      }
    }
    self.autoReassignSlots = autoReassignSlots
  }

  private enum CodingKeys: String, CodingKey {
    case defaultOutputMode
    case outputModes
    case enabledStates
    case preferredPlayerSlots
    case slotPriority
    case playerSlotRoutes
    case autoReassignSlots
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
    let decodedPreferences =
      try container.decodeIfPresent([String: Int].self, forKey: .preferredPlayerSlots) ?? [:]
    self.preferredPlayerSlots = decodedPreferences.filter {
      $0.value >= 0 && $0.value < SharedMemoryLayout.maxSlots
    }
    self.slotPriority =
      (try? container.decode(SlotPriority.self, forKey: .slotPriority)) ?? .macXInputFirst

    let stringKeyedRoutes =
      try container.decodeIfPresent([String: PlayerSlotRoute].self, forKey: .playerSlotRoutes) ?? [:]
    self.playerSlotRoutes = stringKeyedRoutes.reduce(into: [:]) { result, entry in
      guard let playerSlot = Int(entry.key),
            playerSlot >= 0 && playerSlot < SharedMemoryLayout.maxSlots else { return }
      let route = entry.value.sanitized(capacity: SharedMemoryLayout.maxSlots)
      if route != .auto {
        result[playerSlot] = route
      }
    }
    self.autoReassignSlots =
      try container.decodeIfPresent(Bool.self, forKey: .autoReassignSlots) ?? false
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
    try container.encode(slotPriority, forKey: .slotPriority)
    try container.encode(autoReassignSlots, forKey: .autoReassignSlots)
    if !playerSlotRoutes.isEmpty {
      let stringKeyedRoutes = playerSlotRoutes.reduce(into: [String: PlayerSlotRoute]()) { result, entry in
        guard entry.key >= 0 && entry.key < SharedMemoryLayout.maxSlots else { return }
        let route = entry.value.sanitized(capacity: SharedMemoryLayout.maxSlots)
        if route != .auto {
          result[String(entry.key)] = route
        }
      }
      try container.encode(stringKeyedRoutes, forKey: .playerSlotRoutes)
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

  /// Sets a preferred slot through the explicit-route model, including conflict swapping.
  public mutating func setPreferredPlayerSlot(
    _ slot: Int?,
    forPersistenceKey key: String,
    capacity: Int = SharedMemoryLayout.maxSlots
  ) {
    migrateLegacyPreferredPlayerSlots(capacity: capacity)
    if let slot, slot >= 0 && slot < capacity {
      setPlayerSlotRoute(.macXInput(persistenceKey: key), forPlayerSlot: slot, capacity: capacity)
    } else {
      let routedSlots = playerSlotRoutes.filter {
        $0.value == .macXInput(persistenceKey: key)
      }.map(\.key)
      for playerSlot in routedSlots {
        playerSlotRoutes.removeValue(forKey: playerSlot)
      }
      preferredPlayerSlots.removeValue(forKey: key)
      synchronizePreferredPlayerSlots(capacity: capacity)
    }
  }

  /// Returns the sanitized route for a game-facing player slot, or Auto when absent/invalid.
  public func playerSlotRoute(
    forPlayerSlot playerSlot: Int,
    capacity: Int = SharedMemoryLayout.maxSlots
  ) -> PlayerSlotRoute {
    guard playerSlot >= 0 && playerSlot < capacity,
          let route = playerSlotRoutes[playerSlot] else { return .auto }
    return route.sanitized(capacity: capacity)
  }

  /// Assigns a route and keeps source assignments unique.
  ///
  /// Moving a MacXInput or Wine source onto a slot occupied by another source swaps the two.
  /// Auto and None clear conflicts without creating an additional explicit source assignment.
  public mutating func setPlayerSlotRoute(
    _ route: PlayerSlotRoute,
    forPlayerSlot playerSlot: Int,
    capacity: Int = SharedMemoryLayout.maxSlots
  ) {
    guard playerSlot >= 0 && playerSlot < capacity else { return }
    migrateLegacyPreferredPlayerSlots(capacity: capacity)

    let newRoute = route.sanitized(capacity: capacity)
    let previousRoute = self.playerSlotRoute(forPlayerSlot: playerSlot, capacity: capacity)

    if newRoute.isUniqueSource {
      let duplicates = playerSlotRoutes.keys.filter {
        $0 != playerSlot && playerSlotRoutes[$0] == newRoute
      }.sorted()
      let previousSourceSlot = duplicates.first
      for duplicate in duplicates {
        playerSlotRoutes.removeValue(forKey: duplicate)
      }
      if let previousSourceSlot, previousRoute.isUniqueSource, previousRoute != newRoute {
        playerSlotRoutes[previousSourceSlot] = previousRoute
      }
    }

    if newRoute == .auto {
      playerSlotRoutes.removeValue(forKey: playerSlot)
    } else {
      playerSlotRoutes[playerSlot] = newRoute
    }
    synchronizePreferredPlayerSlots(capacity: capacity)
  }

  /// Migrates legacy `preferredPlayerSlots` into explicit routes once, deterministically.
  public mutating func migrateLegacyPreferredPlayerSlots(
    capacity: Int = SharedMemoryLayout.maxSlots
  ) {
    playerSlotRoutes = playerSlotRoutes.reduce(into: [:]) { result, entry in
      guard entry.key >= 0 && entry.key < capacity else { return }
      let route = entry.value.sanitized(capacity: capacity)
      if route != .auto {
        result[entry.key] = route
      }
    }

    let legacyPreferences = preferredPlayerSlots.sorted {
      if $0.value != $1.value { return $0.value < $1.value }
      return $0.key < $1.key
    }
    for (key, playerSlot) in legacyPreferences {
      guard playerSlot >= 0 && playerSlot < capacity,
            playerSlotRoutes[playerSlot] == nil,
            !playerSlotRoutes.values.contains(.macXInput(persistenceKey: key)) else { continue }
      playerSlotRoutes[playerSlot] = .macXInput(persistenceKey: key)
    }
    synchronizePreferredPlayerSlots(capacity: capacity)
  }

  private mutating func synchronizePreferredPlayerSlots(capacity: Int) {
    var synchronized: [String: Int] = [:]
    for playerSlot in playerSlotRoutes.keys.sorted() where playerSlot >= 0 && playerSlot < capacity {
      if case .macXInput(let key) = playerSlotRoutes[playerSlot], !key.isEmpty {
        synchronized[key] = playerSlot
      }
    }
    preferredPlayerSlots = synchronized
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

  /// Sticky reservation map: shared-memory source slot -> `XUSBDeviceInfo.persistenceKey`.
  ///
  /// Entries survive a controller disconnect so the same physical device reclaims its original
  /// source slot (and therefore its latched game-facing player slot) on reconnect.
  public private(set) var stickyReservations: [Int: String]

  public init(
    assignments: [ControllerID: Int] = [:],
    stickyReservations: [Int: String] = [:]
  ) {
    self.assignments = assignments
    self.stickyReservations = stickyReservations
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

  /// Sticky assignment used when `autoReassignSlots == false`.
  ///
  /// Reuses the controller's own reservation first, then the lowest slot that is either
  /// unreserved or reserved for the same `persistenceKey`. Slots reserved by *other* devices are
  /// never stolen, which keeps a disconnected controller's game-facing player slot warm.
  @discardableResult
  public mutating func assignSticky(
    _ id: ControllerID,
    persistenceKey: String,
    mode: OutputMode,
    enabled: Bool,
    allowDisplace: Bool,
    capacity: Int = SharedMemoryLayout.maxSlots
  ) -> (slot: Int?, displacedID: ControllerID?) {
    guard mode == .crossoverXInput && enabled else {
      release(id)
      return (nil, nil)
    }

    if let existing = assignments[id] {
      stickyReservations[existing] = persistenceKey
      return (existing, nil)
    }

    let occupied = usedSlots
    let preferredReservation = (0..<capacity).first { candidate in
      stickyReservations[candidate] == persistenceKey && !occupied.contains(candidate)
    }
    if let slot = preferredReservation {
      assignments[id] = slot
      stickyReservations[slot] = persistenceKey
      return (slot, nil)
    }

    guard let slot = (0..<capacity).first(where: { candidate in
      guard !occupied.contains(candidate) else { return false }
      guard let reservation = stickyReservations[candidate] else { return true }
      return reservation == persistenceKey
    }) else {
      return (nil, nil)
    }
    assignments[id] = slot
    stickyReservations[slot] = persistenceKey
    return (slot, nil)
  }

  /// Releases the active assignment while keeping its sticky reservation reserved for reconnect.
  public mutating func releaseLeavingReservation(_ id: ControllerID) {
    assignments.removeValue(forKey: id)
  }

  /// Frees reservations whose slot no longer has an active controller, preserving live ones.
  public mutating func clearDisconnectedReservations() {
    let activeSlots = Set(assignments.values)
    stickyReservations = stickyReservations.filter { activeSlots.contains($0.key) }
  }

  /// Drops every sticky reservation, restoring pure dynamic allocation.
  public mutating func clearAllReservations() {
    stickyReservations.removeAll()
  }

  /// Replaces the reservation map (source slot -> persistenceKey of its owner).
  public mutating func replaceReservations(_ map: [Int: String]) {
    stickyReservations = map.filter { $0.key >= 0 && !$0.value.isEmpty }
  }

  public mutating func release(_ id: ControllerID) {
    guard let slot = assignments.removeValue(forKey: id) else { return }
    // Keep the reservation only when another active controller still occupies the slot.
    if !assignments.values.contains(slot) {
      stickyReservations.removeValue(forKey: slot)
    }
  }
}

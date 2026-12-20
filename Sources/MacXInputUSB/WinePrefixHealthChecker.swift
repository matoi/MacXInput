import CryptoKit
import Foundation

/// The kind of Wine prefix discovered on disk.
public enum WinePrefixKind: String, Equatable, Sendable {
  case crossoverBottle
  case genericWinePrefix
}

/// Persistent registry of user-registered generic Wine prefixes.
///
/// The registry is a small JSON file so it can be inspected and edited by hand.
public enum WinePrefixRegistry {
  private struct RegistryFile: Codable {
    let version: Int
    let prefixes: [String]
  }

  private static func expandedPath(_ path: String, homeDirectory: URL) -> String {
    if path == "~" {
      return homeDirectory.path
    }
    if path.hasPrefix("~/") {
      return homeDirectory.appendingPathComponent(String(path.dropFirst(2))).path
    }
    return (path as NSString).expandingTildeInPath
  }

  public static func defaultRegistryURL(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
  ) -> URL {
    if let override = environment["MACXINPUT_WINE_PREFIXES_FILE"], !override.isEmpty {
      return URL(fileURLWithPath: expandedPath(override, homeDirectory: homeDirectory))
    }
    return homeDirectory
      .appendingPathComponent(".config/macxinput/wine-prefixes.json")
  }

  private static func normalizedURL(_ url: URL) -> URL {
    url.standardizedFileURL.resolvingSymlinksInPath()
  }

  private static func sortedUniqueURLs(_ urls: [URL]) -> [URL] {
    var seen = Set<String>()
    var unique: [URL] = []
    for url in urls {
      let normalized = normalizedURL(url)
      guard seen.insert(normalized.path).inserted else { continue }
      unique.append(normalized)
    }
    return unique.sorted { $0.path < $1.path }
  }

  /// Loads registered prefix URLs. Missing or malformed files yield an empty list.
  public static func load(from url: URL = defaultRegistryURL()) -> [URL] {
    guard let data = try? Data(contentsOf: url) else {
      return []
    }
    guard let registry = try? JSONDecoder().decode(RegistryFile.self, from: data),
          registry.version == 1 else {
      return []
    }
    return sortedUniqueURLs(registry.prefixes.map { URL(fileURLWithPath: $0) })
  }

  private static func write(_ urls: [URL], to url: URL) throws {
    let fileManager = FileManager.default
    let directory = url.deletingLastPathComponent()
    if !fileManager.fileExists(atPath: directory.path) {
      try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let registry = RegistryFile(
      version: 1,
      prefixes: sortedUniqueURLs(urls).map(\.path)
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var data = try encoder.encode(registry)
    if data.last != UInt8(ascii: "\n") {
      data.append(UInt8(ascii: "\n"))
    }
    try data.write(to: url, options: .atomic)
  }

  /// Adds `prefixURL` to the registry, normalizing, deduplicating, and sorting entries.
  public static func register(
    _ prefixURL: URL,
    registryURL: URL = defaultRegistryURL()
  ) throws {
    var urls = load(from: registryURL)
    urls.append(prefixURL)
    try write(urls, to: registryURL)
  }

  /// Removes `prefixURL` from the registry. A missing registry file is a no-op.
  public static func unregister(
    _ prefixURL: URL,
    registryURL: URL = defaultRegistryURL()
  ) throws {
    guard FileManager.default.fileExists(atPath: registryURL.path) else {
      return
    }
    let normalizedTarget = normalizedURL(prefixURL).path
    let remaining = load(from: registryURL).filter {
      normalizedURL($0).path != normalizedTarget
    }
    try write(remaining, to: registryURL)
  }
}

/// A single problem found in an installed Wine prefix's MacXInput bridge.
public enum WinePrefixIssue: Equatable, Sendable, CustomStringConvertible {
  case invalidMetadata(String)
  case missingBridgeDLL(String)
  case modifiedBridgeDLL(String)
  case missingFallbackDLL(String)
  case brokenFallbackSymlink(String)
  case missingDllOverride(String)
  case outdatedBridgeDLL(installedSha256: String, expectedSha256: String)
  case invalidZDriveMapping(String)

  public var description: String {
    switch self {
    case .invalidMetadata(let detail):
      return "invalid metadata: \(detail)"
    case .missingBridgeDLL(let name):
      return "missing bridge DLL: \(name)"
    case .modifiedBridgeDLL(let name):
      return "modified bridge DLL: \(name)"
    case .missingFallbackDLL(let name):
      return "missing fallback DLL: \(name)"
    case .brokenFallbackSymlink(let name):
      return "broken fallback symlink: \(name)"
    case .missingDllOverride(let name):
      return "missing DllOverride: \(name)"
    case .outdatedBridgeDLL:
      return "outdated bridge DLL (update available)"
    case .invalidZDriveMapping(let detail):
      return "invalid Z: drive mapping: \(detail)"
    }
  }
}

public enum WinePrefixHealthStatus: Equatable, Sendable {
  case healthy
  case notInstalled
  case issues([WinePrefixIssue])
}

/// Result of inspecting one Wine prefix for a usable MacXInput bridge.
public struct WinePrefixHealthReport: Equatable, Sendable {
  public let prefixPath: String
  public let prefixName: String
  public let kind: WinePrefixKind
  public let status: WinePrefixHealthStatus

  public init(
    prefixPath: String,
    prefixName: String,
    kind: WinePrefixKind,
    status: WinePrefixHealthStatus
  ) {
    self.prefixPath = prefixPath
    self.prefixName = prefixName
    self.kind = kind
    self.status = status
  }

  public var issues: [WinePrefixIssue] {
    if case .issues(let issues) = status {
      return issues
    }
    return []
  }

  public var isInstalled: Bool {
    if case .notInstalled = status {
      return false
    }
    return true
  }

  public var isHealthy: Bool {
    status == .healthy
  }

  public var summary: String {
    issues.map(\.description).joined(separator: "; ")
  }
}

/// Detects Wine/CrossOver updates and broken fallback links by re-hashing the
/// installed bridge DLLs and checking the bridge metadata and drive mappings.
///
/// Uses only Foundation and CryptoKit so the menu bar app stays dependency-free.
public enum WinePrefixHealthChecker {
  public static let manifestName = ".macxinput-bridge.json"
  public static let bridgeDLLNames = ["xinput1_4.dll", "xinput1_3.dll", "xinput9_1_0.dll"]
  public static let dllOverrideNames = ["xinput1_4", "xinput1_3", "xinput9_1_0"]
  public static let fallbackDLLName = "xinput1_4_wine.dll"

  private struct Manifest: Decodable {
    let version: Int?
    let bridgeDllSha256: String?
    let fallbackMode: String?
    let fallbackTarget: String?
    let fallbackSha256: String?
  }

  private enum FallbackMode: String {
    case symlink
    case copy
    case none
  }

  /// CrossOver's Bottles directory, honoring the same overrides as the install script.
  public static func defaultCrossOverBottlesDirectory() -> URL {
    if let override = ProcessInfo.processInfo.environment["MACXINPUT_BOTTLES_DIR"],
       !override.isEmpty {
      return URL(
        fileURLWithPath: (override as NSString).expandingTildeInPath,
        isDirectory: true
      )
    }

    if let configured = UserDefaults(suiteName: "com.codeweavers.CrossOver")?
      .string(forKey: "BottleDir"),
      !configured.isEmpty {
      return URL(
        fileURLWithPath: (configured as NSString).expandingTildeInPath,
        isDirectory: true
      )
    }

    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/CrossOver/Bottles", isDirectory: true)
  }

  public static func prefixKind(
    at prefixURL: URL,
    crossOverBottlesDirectory: URL? = defaultCrossOverBottlesDirectory()
  ) -> WinePrefixKind {
    let fileManager = FileManager.default
    let configURL = prefixURL.appendingPathComponent("cxbottle.conf")
    if fileManager.fileExists(atPath: configURL.path) {
      return .crossoverBottle
    }

    if let crossOverBottlesDirectory {
      let normalizedPrefix = prefixURL.standardizedFileURL.resolvingSymlinksInPath()
      let normalizedParent = normalizedPrefix.deletingLastPathComponent().path
      let normalizedBottles = crossOverBottlesDirectory
        .standardizedFileURL.resolvingSymlinksInPath().path
      if normalizedParent == normalizedBottles {
        return .crossoverBottle
      }
    }

    return .genericWinePrefix
  }

  /// A valid Wine prefix contains an initialized `drive_c/windows/system32` directory.
  public static func isValidWinePrefixDirectory(at url: URL) -> Bool {
    var isDirectory: ObjCBool = false
    let system32 = url.appendingPathComponent(
      "drive_c/windows/system32",
      isDirectory: true
    )
    let exists = FileManager.default.fileExists(
      atPath: system32.path,
      isDirectory: &isDirectory
    )
    return exists && isDirectory.boolValue
  }

  /// Discovers CrossOver bottles plus registry-registered generic prefixes.
  public static func discoverAllPrefixURLs(
    crossOverBottlesDirectory: URL? = defaultCrossOverBottlesDirectory(),
    registryURL: URL = WinePrefixRegistry.defaultRegistryURL()
  ) -> [URL] {
    let fileManager = FileManager.default
    var candidates: [URL] = []

    if let crossOverBottlesDirectory {
      if let entries = try? fileManager.contentsOfDirectory(
        at: crossOverBottlesDirectory,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
      ) {
        for entry in entries {
          let values = try? entry.resourceValues(forKeys: [.isDirectoryKey])
          guard values?.isDirectory == true else { continue }
          guard isValidWinePrefixDirectory(at: entry) else { continue }
          candidates.append(entry)
        }
      }
    }

    for registered in WinePrefixRegistry.load(from: registryURL) {
      guard isValidWinePrefixDirectory(at: registered) else { continue }
      candidates.append(registered)
    }

    var seen = Set<String>()
    var unique: [URL] = []
    for candidate in candidates {
      let key = candidate.standardizedFileURL.resolvingSymlinksInPath().path
      guard seen.insert(key).inserted else { continue }
      unique.append(candidate)
    }

    return unique.sorted { left, right in
      let comparison = left.lastPathComponent.localizedStandardCompare(right.lastPathComponent)
      if comparison != .orderedSame {
        return comparison == .orderedAscending
      }
      return left.path < right.path
    }
  }

  /// Inspects a single prefix. Returns `.notInstalled` when no bridge metadata exists.
  public static func inspectPrefix(
    at prefixURL: URL,
    expectedBridgeSha256: String? = nil,
    crossOverBottlesDirectory: URL? = defaultCrossOverBottlesDirectory()
  ) -> WinePrefixHealthReport {
    let fileManager = FileManager.default
    let prefixPath = prefixURL.path
    let prefixName = prefixURL.lastPathComponent
    let kind = prefixKind(
      at: prefixURL,
      crossOverBottlesDirectory: crossOverBottlesDirectory
    )
    let manifestURL = prefixURL.appendingPathComponent(manifestName)

    guard fileManager.fileExists(atPath: manifestURL.path) else {
      return WinePrefixHealthReport(
        prefixPath: prefixPath,
        prefixName: prefixName,
        kind: kind,
        status: .notInstalled
      )
    }

    let normalizedExpectedHash: String?
    if let rawExpected = expectedBridgeSha256,
       rawExpected.count == 64,
       rawExpected.allSatisfy(\.isHexDigit) {
      normalizedExpectedHash = rawExpected.lowercased()
    } else {
      normalizedExpectedHash = nil
    }

    let manifest: Manifest
    do {
      let data = try Data(contentsOf: manifestURL)
      manifest = try JSONDecoder().decode(Manifest.self, from: data)
    } catch {
      return WinePrefixHealthReport(
        prefixPath: prefixPath,
        prefixName: prefixName,
        kind: kind,
        status: .issues([
          .invalidMetadata("cannot decode \(manifestName): \(error.localizedDescription)")
        ])
      )
    }

    var issues: [WinePrefixIssue] = []

    if manifest.version != 1 {
      issues.append(
        .invalidMetadata("unsupported version \(manifest.version.map { String($0) } ?? "missing")")
      )
    }

    let expectedBridgeHash: String?
    let rawBridgeHash = manifest.bridgeDllSha256
    if let rawBridgeHash,
       rawBridgeHash.count == 64,
       rawBridgeHash.allSatisfy(\.isHexDigit) {
      expectedBridgeHash = rawBridgeHash.lowercased()
    } else {
      expectedBridgeHash = nil
      issues.append(.invalidMetadata("bridgeDllSha256 must be a 64-character hex string"))
    }

    let fallbackMode = manifest.fallbackMode.flatMap(FallbackMode.init(rawValue:))
    if fallbackMode == nil {
      issues.append(.invalidMetadata("fallbackMode must be one of symlink, copy, none"))
    }

    let system32 = prefixURL.appendingPathComponent(
      "drive_c/windows/system32",
      isDirectory: true
    )

    for name in bridgeDLLNames {
      let dllURL = system32.appendingPathComponent(name)
      guard fileManager.fileExists(atPath: dllURL.path) else {
        issues.append(.missingBridgeDLL(name))
        continue
      }
      if let expectedBridgeHash,
         sha256Hex(of: dllURL)?.lowercased() != expectedBridgeHash {
        issues.append(.modifiedBridgeDLL(name))
      }
    }

    if let expectedBridgeHash,
       let normalizedExpectedHash,
       normalizedExpectedHash != expectedBridgeHash {
      issues.append(
        .outdatedBridgeDLL(
          installedSha256: expectedBridgeHash,
          expectedSha256: normalizedExpectedHash
        )
      )
    }

    if let fallbackMode, fallbackMode != .none {
      let fallbackURL = system32.appendingPathComponent(fallbackDLLName)
      let exists = fileManager.fileExists(atPath: fallbackURL.path)
      if isSymbolicLink(at: fallbackURL) && !exists {
        issues.append(.brokenFallbackSymlink(fallbackDLLName))
      } else if !exists {
        issues.append(.missingFallbackDLL(fallbackDLLName))
      }
    }

    for name in missingDllOverrides(in: prefixURL) {
      issues.append(.missingDllOverride(name))
    }

    let dosdevicesURL = prefixURL.appendingPathComponent("dosdevices", isDirectory: true)
    let zDrivePath = dosdevicesURL.appendingPathComponent("z:").path
    if let destination = try? fileManager.destinationOfSymbolicLink(atPath: zDrivePath) {
      let resolvedPath = URL(fileURLWithPath: destination, relativeTo: dosdevicesURL)
        .standardizedFileURL
        .resolvingSymlinksInPath()
        .path
      if resolvedPath != "/" {
        issues.append(.invalidZDriveMapping("points to \(destination) (expected /)"))
      }
    } else {
      issues.append(.invalidZDriveMapping("missing dosdevices/z: symlink (expected /)"))
    }

    return WinePrefixHealthReport(
      prefixPath: prefixPath,
      prefixName: prefixName,
      kind: kind,
      status: issues.isEmpty ? .healthy : .issues(issues)
    )
  }

  /// Inspects every discovered prefix that has bridge metadata.
  public static func inspectAllInstalledPrefixes(
    crossOverBottlesDirectory: URL? = defaultCrossOverBottlesDirectory(),
    registryURL: URL = WinePrefixRegistry.defaultRegistryURL(),
    expectedBridgeSha256: String? = nil
  ) -> [WinePrefixHealthReport] {
    discoverAllPrefixURLs(
      crossOverBottlesDirectory: crossOverBottlesDirectory,
      registryURL: registryURL
    )
    .map {
      inspectPrefix(
        at: $0,
        expectedBridgeSha256: expectedBridgeSha256,
        crossOverBottlesDirectory: crossOverBottlesDirectory
      )
    }
    .filter(\.isInstalled)
  }

  /// Inspects every discovered prefix, including `.notInstalled` CrossOver bottles.
  public static func inspectAllDiscoveredPrefixes(
    crossOverBottlesDirectory: URL? = defaultCrossOverBottlesDirectory(),
    registryURL: URL = WinePrefixRegistry.defaultRegistryURL(),
    expectedBridgeSha256: String? = nil
  ) -> [WinePrefixHealthReport] {
    discoverAllPrefixURLs(
      crossOverBottlesDirectory: crossOverBottlesDirectory,
      registryURL: registryURL
    )
    .map {
      inspectPrefix(
        at: $0,
        expectedBridgeSha256: expectedBridgeSha256,
        crossOverBottlesDirectory: crossOverBottlesDirectory
      )
    }
  }

  private static func isSymbolicLink(at url: URL) -> Bool {
    (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
  }

  public static func sha256Hex(of url: URL) -> String? {
    guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else {
      return nil
    }
    return SHA256.hash(data: data)
      .map { String(format: "%02x", $0) }
      .joined()
  }

  private static func missingDllOverrides(in prefixURL: URL) -> [String] {
    let userRegURL = prefixURL.appendingPathComponent("user.reg")
    guard let data = try? Data(contentsOf: userRegURL) else {
      return dllOverrideNames
    }

    let content = String(decoding: data, as: UTF8.self)
    var inOverrideSection = false
    var found = Set<String>()

    for line in content.components(separatedBy: .newlines) {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix("[") {
        if trimmed.lowercased().hasPrefix("[software\\\\wine\\\\dlloverrides]") {
          inOverrideSection = true
          continue
        }
        if inOverrideSection {
          break
        }
      }
      guard inOverrideSection else { continue }

      for name in dllOverrideNames where !found.contains(name) {
        if trimmed.hasPrefix("\"\(name)\"=") && trimmed.contains("\"native,builtin\"") {
          found.insert(name)
        }
      }
    }

    return dllOverrideNames.filter { !found.contains($0) }
  }
}

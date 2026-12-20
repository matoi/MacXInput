import CryptoKit
import Foundation

/// A single problem found in an installed CrossOver MacXInput bridge.
public enum BottleHealthIssue: Equatable, Sendable, CustomStringConvertible {
  case invalidMetadata(String)
  case missingBridgeDLL(String)
  case modifiedBridgeDLL(String)
  case missingFallbackDLL(String)
  case brokenFallbackSymlink(String)
  case missingDllOverride(String)
  case outdatedBridgeDLL(installedSha256: String, expectedSha256: String)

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
    }
  }
}

public enum BottleHealthStatus: Equatable, Sendable {
  case healthy
  case notInstalled
  case issues([BottleHealthIssue])
}

/// Result of inspecting one CrossOver bottle for a usable MacXInput bridge.
public struct BottleHealthReport: Equatable, Sendable {
  public let bottlePath: String
  public let bottleName: String
  public let status: BottleHealthStatus

  public init(bottlePath: String, bottleName: String, status: BottleHealthStatus) {
    self.bottlePath = bottlePath
    self.bottleName = bottleName
    self.status = status
  }

  public var issues: [BottleHealthIssue] {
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

/// Detects CrossOver updates/overwrites and broken Wine fallback links by
/// re-hashing the installed bridge DLLs and checking the bridge metadata.
///
/// Uses only Foundation and CryptoKit so the menu bar app stays dependency-free.
public enum BottleHealthChecker {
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
  public static func defaultBottlesDirectory() -> URL {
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

  /// Inspects a single bottle. Returns `.notInstalled` when no bridge metadata exists.
  public static func inspectBottle(
    at bottleURL: URL,
    expectedBridgeSha256: String? = nil
  ) -> BottleHealthReport {
    let fileManager = FileManager.default
    let bottlePath = bottleURL.path
    let bottleName = bottleURL.lastPathComponent
    let manifestURL = bottleURL.appendingPathComponent(manifestName)

    guard fileManager.fileExists(atPath: manifestURL.path) else {
      return BottleHealthReport(
        bottlePath: bottlePath,
        bottleName: bottleName,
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
      return BottleHealthReport(
        bottlePath: bottlePath,
        bottleName: bottleName,
        status: .issues([
          .invalidMetadata("cannot decode \(manifestName): \(error.localizedDescription)")
        ])
      )
    }

    var issues: [BottleHealthIssue] = []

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

    let system32 = bottleURL.appendingPathComponent(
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

    for name in missingDllOverrides(in: bottleURL) {
      issues.append(.missingDllOverride(name))
    }

    return BottleHealthReport(
      bottlePath: bottlePath,
      bottleName: bottleName,
      status: issues.isEmpty ? .healthy : .issues(issues)
    )
  }

  /// Inspects every bottle under `bottlesDirectory` that has bridge metadata.
  public static func inspectAllInstalledBottles(
    in bottlesDirectory: URL,
    expectedBridgeSha256: String? = nil
  ) -> [BottleHealthReport] {
    let fileManager = FileManager.default
    guard let entries = try? fileManager.contentsOfDirectory(
      at: bottlesDirectory,
      includingPropertiesForKeys: [.isDirectoryKey],
      options: [.skipsHiddenFiles]
    ) else {
      return []
    }

    var reports: [BottleHealthReport] = []
    for entry in entries {
      let values = try? entry.resourceValues(forKeys: [.isDirectoryKey])
      guard values?.isDirectory == true else { continue }

      let manifestURL = entry.appendingPathComponent(manifestName)
      guard fileManager.fileExists(atPath: manifestURL.path) else { continue }
      reports.append(
        inspectBottle(at: entry, expectedBridgeSha256: expectedBridgeSha256)
      )
    }

    return reports.sorted {
      $0.bottleName.localizedStandardCompare($1.bottleName) == .orderedAscending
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

  private static func missingDllOverrides(in bottleURL: URL) -> [String] {
    let userRegURL = bottleURL.appendingPathComponent("user.reg")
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

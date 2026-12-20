import Foundation

/// The three MacXInput bridge DLLs bundled together in one directory.
public struct BundledBridgeDLLSource: Equatable, Sendable {
  public let directoryURL: URL
  public let dllURLs: [String: URL]
  public let bridgeDllSha256: String

  public init(directoryURL: URL, dllURLs: [String: URL], bridgeDllSha256: String) {
    self.directoryURL = directoryURL
    self.dllURLs = dllURLs
    self.bridgeDllSha256 = bridgeDllSha256
  }

  /// Loads the bridge DLLs from `directoryURL`, requiring all three DLLs to be
  /// readable regular files with identical contents.
  public static func load(from directoryURL: URL) -> BundledBridgeDLLSource? {
    var dllURLs: [String: URL] = [:]
    var hashes = Set<String>()

    for name in BottleHealthChecker.bridgeDLLNames {
      let url = directoryURL.appendingPathComponent(name)
      guard isReadableFile(at: url),
            let hash = BottleHealthChecker.sha256Hex(of: url) else {
        return nil
      }
      dllURLs[name] = url
      hashes.insert(hash.lowercased())
    }

    guard hashes.count == 1, let bridgeSHA = hashes.first else {
      return nil
    }

    return BundledBridgeDLLSource(
      directoryURL: directoryURL,
      dllURLs: dllURLs,
      bridgeDllSha256: bridgeSHA
    )
  }

  public static func fromBundle(_ bundle: Bundle = .main) -> BundledBridgeDLLSource? {
    guard let resourceURL = bundle.resourceURL else {
      return nil
    }
    return load(
      from: resourceURL.appendingPathComponent("wine-dll", isDirectory: true)
    )
  }

  private static func isReadableFile(at url: URL) -> Bool {
    var isDirectory: ObjCBool = false
    let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
    return exists && !isDirectory.boolValue
  }
}

/// How the Wine fallback DLL will be produced during installation.
public enum BottleBridgeFallbackAction: Equatable, Sendable {
  case symlink(target: URL)
  case copyFromBackup(backupURL: URL)
  case none
}

/// Errors thrown while planning or applying a bridge installation.
public enum BottleBridgeInstallerError: Error, LocalizedError, Equatable, Sendable {
  case invalidBottleDirectory(String)
  case sourceDLLMissing(String)
  case ioError(String)

  public var errorDescription: String? {
    switch self {
    case .invalidBottleDirectory(let path):
      return "Invalid bottle directory (missing drive_c/windows/system32): \(path)"
    case .sourceDLLMissing(let name):
      return "Source bridge DLL is missing: \(name)"
    case .ioError(let detail):
      return "I/O error: \(detail)"
    }
  }
}

/// Preview of every path and action a bridge installation will touch.
public struct BottleBridgeInstallPlan: Equatable, Sendable {
  public let bottleName: String
  public let bottleURL: URL
  public let sourceDirectoryURL: URL
  public let sourceDllURLs: [String: URL]
  public let bridgeDllSha256: String
  public let bridgeTargets: [URL]
  public let fallbackDestinationURL: URL
  public let fallbackAction: BottleBridgeFallbackAction
  public let userRegURL: URL
  public let manifestURL: URL

  public init(
    bottleName: String,
    bottleURL: URL,
    sourceDirectoryURL: URL,
    sourceDllURLs: [String: URL],
    bridgeDllSha256: String,
    bridgeTargets: [URL],
    fallbackDestinationURL: URL,
    fallbackAction: BottleBridgeFallbackAction,
    userRegURL: URL,
    manifestURL: URL
  ) {
    self.bottleName = bottleName
    self.bottleURL = bottleURL
    self.sourceDirectoryURL = sourceDirectoryURL
    self.sourceDllURLs = sourceDllURLs
    self.bridgeDllSha256 = bridgeDllSha256
    self.bridgeTargets = bridgeTargets
    self.fallbackDestinationURL = fallbackDestinationURL
    self.fallbackAction = fallbackAction
    self.userRegURL = userRegURL
    self.manifestURL = manifestURL
  }

  public var confirmationSummary: String {
    let shortSHA = String(bridgeDllSha256.prefix(12))
    var lines: [String] = [
      "MacXInput bridge installation plan",
      "Bottle: \(bottleName)",
      "Bottle path: \(bottleURL.path)",
      "Source directory: \(sourceDirectoryURL.path)",
      "Source bridge SHA-256: \(shortSHA)",
    ]

    for name in BottleHealthChecker.bridgeDLLNames {
      if let sourceURL = sourceDllURLs[name] {
        lines.append("Source DLL \(name): \(sourceURL.path)")
      }
    }

    lines.append("Target DLLs:")
    for target in bridgeTargets {
      lines.append("  - \(target.path)")
    }

    lines.append("Fallback DLL: \(fallbackDestinationURL.path)")
    switch fallbackAction {
    case .symlink(let target):
      lines.append("Fallback mode: symlink -> \(target.path)")
    case .copyFromBackup(let backupURL):
      lines.append("Fallback mode: copy from backup \(backupURL.path)")
    case .none:
      lines.append("Fallback mode: none (shared-memory-only mode)")
    }

    lines.append("Wine registry: \(userRegURL.path)")
    lines.append("Bridge manifest: \(manifestURL.path)")
    lines.append(
      "Note: existing .macxinput.bak backups are preserved and never overwritten."
    )
    lines.append(
      "Note: Restart CrossOver and any running games after applying this plan."
    )

    return lines.joined(separator: "\n")
  }
}

/// Pure-Swift, dependency-free bridge installer matching `Scripts/install-wine-dll.sh`.
public enum BottleBridgeInstaller {
  public static func resolveFallbackSource(
    explicitPath: String? = nil,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
  ) -> URL? {
    if let explicitPath, !explicitPath.isEmpty {
      let url = URL(fileURLWithPath: explicitPath)
      if isExistingFile(url) {
        return url
      }
    }

    if let environmentPath = environment["MACXINPUT_WINE_XINPUT14"], !environmentPath.isEmpty {
      let url = URL(fileURLWithPath: environmentPath)
      if isExistingFile(url) {
        return url
      }
    }

    let candidates = [
      homeDirectory.appendingPathComponent(
        "Applications/CrossOver.app/Contents/SharedSupport/CrossOver/lib/wine/x86_64-windows/xinput1_4.dll"
      ),
      URL(
        fileURLWithPath:
          "/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/lib/wine/x86_64-windows/xinput1_4.dll"
      ),
    ]

    for candidate in candidates where isExistingFile(candidate) {
      return candidate
    }

    return nil
  }

  public static func makeInstallPlan(
    bottleURL: URL,
    source: BundledBridgeDLLSource,
    fallbackSource: URL? = resolveFallbackSource()
  ) throws -> BottleBridgeInstallPlan {
    let fileManager = FileManager.default
    let system32 = bottleURL.appendingPathComponent(
      "drive_c/windows/system32",
      isDirectory: true
    )

    var isDirectory: ObjCBool = false
    let system32Exists = fileManager.fileExists(
      atPath: system32.path,
      isDirectory: &isDirectory
    )
    guard system32Exists, isDirectory.boolValue else {
      throw BottleBridgeInstallerError.invalidBottleDirectory(bottleURL.path)
    }

    var sourceDllURLs: [String: URL] = [:]
    for name in BottleHealthChecker.bridgeDLLNames {
      guard let sourceURL = source.dllURLs[name], isExistingFile(sourceURL) else {
        throw BottleBridgeInstallerError.sourceDLLMissing(name)
      }
      sourceDllURLs[name] = sourceURL
    }

    let fallbackAction: BottleBridgeFallbackAction
    let fallbackBackupURL = system32.appendingPathComponent(
      "xinput1_4.dll.macxinput.bak"
    )
    if let fallbackSource, isExistingFile(fallbackSource) {
      fallbackAction = .symlink(target: fallbackSource)
    } else if isExistingFile(fallbackBackupURL) {
      fallbackAction = .copyFromBackup(backupURL: fallbackBackupURL)
    } else {
      fallbackAction = .none
    }

    let bridgeTargets = BottleHealthChecker.bridgeDLLNames.map {
      system32.appendingPathComponent($0)
    }

    return BottleBridgeInstallPlan(
      bottleName: bottleURL.lastPathComponent,
      bottleURL: bottleURL,
      sourceDirectoryURL: source.directoryURL,
      sourceDllURLs: sourceDllURLs,
      bridgeDllSha256: source.bridgeDllSha256.lowercased(),
      bridgeTargets: bridgeTargets,
      fallbackDestinationURL: system32.appendingPathComponent(
        BottleHealthChecker.fallbackDLLName
      ),
      fallbackAction: fallbackAction,
      userRegURL: bottleURL.appendingPathComponent("user.reg"),
      manifestURL: bottleURL.appendingPathComponent(BottleHealthChecker.manifestName)
    )
  }

  @discardableResult
  public static func apply(_ plan: BottleBridgeInstallPlan) throws -> BottleHealthReport {
    do {
      let fileManager = FileManager.default
      let system32 = plan.bottleURL.appendingPathComponent(
        "drive_c/windows/system32",
        isDirectory: true
      )

      for name in BottleHealthChecker.bridgeDLLNames {
        let dest = system32.appendingPathComponent(name)
        let bak = URL(fileURLWithPath: dest.path + ".macxinput.bak")
        let absent = URL(fileURLWithPath: dest.path + ".macxinput.absent")

        let bakExists = fileManager.fileExists(atPath: bak.path)
        let absentExists = fileManager.fileExists(atPath: absent.path)
        if !bakExists && !absentExists {
          if fileManager.fileExists(atPath: dest.path) && !isDirectory(at: dest) {
            try copyFileContents(from: dest, to: bak)
          } else {
            try Data().write(to: absent, options: .atomic)
          }
        }

        guard let sourceURL = plan.sourceDllURLs[name], isExistingFile(sourceURL) else {
          throw BottleBridgeInstallerError.sourceDLLMissing(name)
        }

        try removeFileOrSymlink(at: dest)
        try copyFileContents(from: sourceURL, to: dest)
      }

      try removeFileOrSymlink(at: plan.fallbackDestinationURL)

      let fallbackMode: String
      var fallbackTarget: String?
      var fallbackSHA: String?

      switch plan.fallbackAction {
      case .symlink(let target):
        try fileManager.createSymbolicLink(
          atPath: plan.fallbackDestinationURL.path,
          withDestinationPath: target.path
        )
        fallbackMode = "symlink"
        fallbackTarget = target.path
        fallbackSHA = BottleHealthChecker.sha256Hex(of: target)
      case .copyFromBackup(let backupURL):
        try copyFileContents(from: backupURL, to: plan.fallbackDestinationURL)
        fallbackMode = "copy"
        fallbackTarget = nil
        fallbackSHA = BottleHealthChecker.sha256Hex(of: plan.fallbackDestinationURL)
      case .none:
        fallbackMode = "none"
        fallbackTarget = nil
        fallbackSHA = nil
      }

      try writeManifest(
        to: plan.manifestURL,
        bridgeDllSha256: plan.bridgeDllSha256.lowercased(),
        fallbackMode: fallbackMode,
        fallbackTarget: fallbackTarget,
        fallbackSha256: fallbackSHA
      )

      try updateUserReg(at: plan.userRegURL)
    } catch let error as BottleBridgeInstallerError {
      throw error
    } catch {
      throw BottleBridgeInstallerError.ioError(error.localizedDescription)
    }

    return BottleHealthChecker.inspectBottle(
      at: plan.bottleURL,
      expectedBridgeSha256: plan.bridgeDllSha256
    )
  }

  private static func isExistingFile(_ url: URL) -> Bool {
    var isDirectory: ObjCBool = false
    let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
    return exists && !isDirectory.boolValue
  }

  private static func isDirectory(at url: URL) -> Bool {
    var isDirectory: ObjCBool = false
    let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
    return exists && isDirectory.boolValue
  }

  private static func isSymbolicLink(at url: URL) -> Bool {
    (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
  }

  private static func removeFileOrSymlink(at url: URL) throws {
    let fileManager = FileManager.default
    if isSymbolicLink(at: url) {
      try fileManager.removeItem(at: url)
      return
    }
    guard fileManager.fileExists(atPath: url.path) else {
      return
    }
    if isDirectory(at: url) {
      throw BottleBridgeInstallerError.ioError(
        "refusing to replace directory at \(url.path)"
      )
    }
    try fileManager.removeItem(at: url)
  }

  private static func copyFileContents(from source: URL, to destination: URL) throws {
    let data = try Data(contentsOf: source)
    try data.write(to: destination, options: .atomic)
  }

  private static func writeManifest(
    to manifestURL: URL,
    bridgeDllSha256: String,
    fallbackMode: String,
    fallbackTarget: String?,
    fallbackSha256: String?
  ) throws {
    let targetJSON = fallbackTarget.map(jsonQuoted) ?? "null"
    let shaJSON = fallbackSha256.map(jsonQuoted) ?? "null"
    let manifest =
      "{\n"
      + "  \"bridgeDllSha256\": \(jsonQuoted(bridgeDllSha256)),\n"
      + "  \"fallbackMode\": \(jsonQuoted(fallbackMode)),\n"
      + "  \"fallbackSha256\": \(shaJSON),\n"
      + "  \"fallbackTarget\": \(targetJSON),\n"
      + "  \"version\": 1\n"
      + "}\n"
    try Data(manifest.utf8).write(to: manifestURL, options: .atomic)
  }

  private static func jsonQuoted(_ value: String) -> String {
    var result = "\""
    for scalar in value.unicodeScalars {
      switch scalar.value {
      case 0x22:
        result += "\\\""
      case 0x5C:
        result += "\\\\"
      case 0x08:
        result += "\\b"
      case 0x0C:
        result += "\\f"
      case 0x0A:
        result += "\\n"
      case 0x0D:
        result += "\\r"
      case 0x09:
        result += "\\t"
      case 0x00..<0x20:
        result += String(format: "\\u%04x", scalar.value)
      default:
        result.unicodeScalars.append(scalar)
      }
    }
    result += "\""
    return result
  }

  private static func updateUserReg(at userRegURL: URL) throws {
    let fileManager = FileManager.default
    let existed = fileManager.fileExists(atPath: userRegURL.path)
    let backupURL = URL(fileURLWithPath: userRegURL.path + ".macxinput.bak")

    let content: String
    if !existed {
      content = "WINE REGISTRY Version 2\n\n"
    } else {
      if !fileManager.fileExists(atPath: backupURL.path) {
        try copyFileContents(from: userRegURL, to: backupURL)
      }
      let data = try Data(contentsOf: userRegURL)
      content = String(decoding: data, as: UTF8.self)
    }

    let overrideLines = BottleHealthChecker.dllOverrideNames.map {
      "\"\($0)\"=\"native,builtin\""
    }

    let nsContent = content as NSString
    let fullRange = NSRange(location: 0, length: nsContent.length)
    let sectionRegex = try NSRegularExpression(
      pattern: #"^\[Software\\\\Wine\\\\DllOverrides\](?:\s+\d+)?\s*$"#,
      options: [.anchorsMatchLines, .caseInsensitive]
    )

    let newContent: String
    if let match = sectionRegex.firstMatch(in: content, options: [], range: fullRange) {
      let sectionStart = match.range.upperBound
      let nextSectionRegex = try NSRegularExpression(
        pattern: #"^\["#,
        options: [.anchorsMatchLines]
      )
      let remainingRange = NSRange(
        location: sectionStart,
        length: fullRange.length - sectionStart
      )
      let sectionEnd: Int
      if let nextMatch = nextSectionRegex.firstMatch(
        in: content,
        options: [],
        range: remainingRange
      ) {
        sectionEnd = nextMatch.range.location
      } else {
        sectionEnd = fullRange.length
      }

      let bodyRange = NSRange(location: sectionStart, length: sectionEnd - sectionStart)
      let body = nsContent.substring(with: bodyRange)
      let bodyLines = splitLines(body)
      var filtered: [String] = []
      for line in bodyLines {
        let stripped = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if BottleHealthChecker.dllOverrideNames.contains(where: {
          stripped.hasPrefix("\"\($0)\"=")
        }) {
          continue
        }
        filtered.append(line)
      }

      while let last = filtered.last,
            last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        filtered.removeLast()
      }
      filtered.append(contentsOf: overrideLines)
      filtered.append("")

      var newBody = filtered.joined(separator: "\n")
      if !newBody.hasPrefix("\n") {
        newBody = "\n" + newBody
      }
      if !newBody.hasSuffix("\n") {
        newBody += "\n"
      }

      let prefix = nsContent.substring(to: sectionStart)
      let suffix = nsContent.substring(from: sectionEnd)
      newContent = prefix + newBody + suffix
    } else {
      var trimmed = content
      while trimmed.hasSuffix("\n") {
        trimmed.removeLast()
      }
      let addition =
        "\n[Software\\\\Wine\\\\DllOverrides]\n" + overrideLines.joined(separator: "\n") + "\n"
      newContent = trimmed + "\n" + addition
    }

    try Data(newContent.utf8).write(to: userRegURL, options: .atomic)
  }

  /// Splits text into lines using the same line-boundary rules as Python's `str.splitlines()`.
  private static func splitLines(_ text: String) -> [String] {
    guard !text.isEmpty else {
      return []
    }

    var lines: [String] = []
    var current = ""
    var index = text.startIndex

    while index < text.endIndex {
      let character = text[index]
      if character == "\n" {
        lines.append(current)
        current = ""
        index = text.index(after: index)
      } else if character == "\r" {
        lines.append(current)
        current = ""
        let next = text.index(after: index)
        if next < text.endIndex && text[next] == "\n" {
          index = text.index(after: next)
        } else {
          index = next
        }
      } else {
        current.append(character)
        index = text.index(after: index)
      }
    }

    if !current.isEmpty {
      lines.append(current)
    }

    return lines
  }
}

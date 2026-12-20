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

    for name in WinePrefixHealthChecker.bridgeDLLNames {
      let url = directoryURL.appendingPathComponent(name)
      guard isReadableFile(at: url),
            let hash = WinePrefixHealthChecker.sha256Hex(of: url) else {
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
public enum WinePrefixFallbackAction: Equatable, Sendable {
  case symlink(target: URL)
  case copyFromFile(sourceURL: URL)
  case none
}

/// Errors thrown while planning or applying a bridge installation or uninstall.
public enum WinePrefixBridgeInstallerError: Error, LocalizedError, Equatable, Sendable {
  case invalidPrefixDirectory(String)
  case sourceDLLMissing(String)
  case ioError(String)

  public var errorDescription: String? {
    switch self {
    case .invalidPrefixDirectory(let path):
      return "Invalid Wine prefix directory (missing drive_c/windows/system32): \(path)"
    case .sourceDLLMissing(let name):
      return "Source bridge DLL is missing: \(name)"
    case .ioError(let detail):
      return "I/O error: \(detail)"
    }
  }
}

/// Preview of every path and action a bridge installation will touch.
public struct WinePrefixInstallPlan: Equatable, Sendable {
  public let prefixName: String
  public let prefixURL: URL
  public let kind: WinePrefixKind
  public let sourceDirectoryURL: URL
  public let sourceDllURLs: [String: URL]
  public let bridgeDllSha256: String
  public let bridgeTargets: [URL]
  public let fallbackDestinationURL: URL
  public let fallbackAction: WinePrefixFallbackAction
  public let userRegURL: URL
  public let manifestURL: URL

  public init(
    prefixName: String,
    prefixURL: URL,
    kind: WinePrefixKind,
    sourceDirectoryURL: URL,
    sourceDllURLs: [String: URL],
    bridgeDllSha256: String,
    bridgeTargets: [URL],
    fallbackDestinationURL: URL,
    fallbackAction: WinePrefixFallbackAction,
    userRegURL: URL,
    manifestURL: URL
  ) {
    self.prefixName = prefixName
    self.prefixURL = prefixURL
    self.kind = kind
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
    let kindDescription = kind == .crossoverBottle ? "CrossOver Bottle" : "Generic Wine Prefix"
    var lines: [String] = [
      "MacXInput bridge installation plan",
      "Wine prefix: \(prefixName)",
      "Kind: \(kindDescription)",
      "Wine prefix path: \(prefixURL.path)",
      "Source directory: \(sourceDirectoryURL.path)",
      "Source bridge SHA-256: \(shortSHA)",
    ]

    for name in WinePrefixHealthChecker.bridgeDLLNames {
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
    case .copyFromFile(let sourceURL):
      lines.append("Fallback mode: copy from file \(sourceURL.path)")
    case .none:
      lines.append("Fallback mode: none (shared-memory-only mode)")
    }

    lines.append("Wine registry: \(userRegURL.path)")
    lines.append("Bridge manifest: \(manifestURL.path)")
    lines.append(
      "Note: existing .macxinput.bak backups are preserved and never overwritten."
    )
    lines.append(
      "Note: Restart Wine/CrossOver and any running games after applying this plan."
    )

    return lines.joined(separator: "\n")
  }
}

/// Action planned for one bridge DLL during uninstall.
public struct WinePrefixUninstallDLLAction: Equatable, Sendable {
  public enum ActionKind: Equatable, Sendable {
    case restoreBackup(backupURL: URL)
    case removeInstalled(absentMarkerURL: URL?)
    case none
  }

  public let name: String
  public let targetURL: URL
  public let kind: ActionKind

  public init(name: String, targetURL: URL, kind: ActionKind) {
    self.name = name
    self.targetURL = targetURL
    self.kind = kind
  }

  public var actionDescription: String {
    switch kind {
    case .restoreBackup(let backupURL):
      return "restore \(backupURL.path) -> \(targetURL.path)"
    case .removeInstalled(let absentMarkerURL):
      if let absentMarkerURL {
        return "remove installed \(targetURL.path) and marker \(absentMarkerURL.path)"
      }
      return "remove installed \(targetURL.path)"
    case .none:
      return "leave untouched \(targetURL.path) (no backup or installed bridge found)"
    }
  }
}

/// Preview of every path and action a bridge uninstall will touch.
public struct WinePrefixUninstallPlan: Equatable, Sendable {
  public let prefixName: String
  public let prefixURL: URL
  public let kind: WinePrefixKind
  public let dllActions: [WinePrefixUninstallDLLAction]
  public let fallbackURL: URL
  public let manifestURL: URL
  public let userRegURL: URL

  public init(
    prefixName: String,
    prefixURL: URL,
    kind: WinePrefixKind,
    dllActions: [WinePrefixUninstallDLLAction],
    fallbackURL: URL,
    manifestURL: URL,
    userRegURL: URL
  ) {
    self.prefixName = prefixName
    self.prefixURL = prefixURL
    self.kind = kind
    self.dllActions = dllActions
    self.fallbackURL = fallbackURL
    self.manifestURL = manifestURL
    self.userRegURL = userRegURL
  }

  public var confirmationSummary: String {
    let kindDescription = kind == .crossoverBottle ? "CrossOver Bottle" : "Generic Wine Prefix"
    var lines: [String] = [
      "MacXInput bridge uninstall plan",
      "Wine prefix: \(prefixName)",
      "Kind: \(kindDescription)",
      "Wine prefix path: \(prefixURL.path)",
      "Bridge DLL actions:",
    ]
    for action in dllActions {
      lines.append("  - \(action.name): \(action.actionDescription)")
    }
    lines.append("Fallback DLL: \(fallbackURL.path) (remove if present)")
    lines.append("Bridge manifest: \(manifestURL.path) (remove if present)")
    lines.append(
      "Wine registry: \(userRegURL.path) (remove xinput DllOverrides entries)"
    )
    lines.append(
      "Registry: remove this prefix from the MacXInput Wine prefix registry if present"
    )
    lines.append(
      "Note: Restart Wine/CrossOver and any running games after applying this plan."
    )
    return lines.joined(separator: "\n")
  }
}

/// Pure-Swift, dependency-free bridge installer for generic Wine prefixes and CrossOver bottles.
public enum WinePrefixBridgeInstaller {
  public static func resolvePrefixURL(from selectedURL: URL) -> URL? {
    if WinePrefixHealthChecker.isValidWinePrefixDirectory(at: selectedURL) {
      return selectedURL
    }
    let wrapperPrefix = selectedURL.appendingPathComponent(
      "Contents/SharedSupport/prefix",
      isDirectory: true
    )
    if WinePrefixHealthChecker.isValidWinePrefixDirectory(at: wrapperPrefix) {
      return wrapperPrefix
    }
    return nil
  }

  public static func resolveCrossOverFallbackSource(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
  ) -> URL? {
    _ = environment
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

  /// Chooses the fallback DLL source, never linking a generic Wine prefix to CrossOver.app.
  public static func resolveFallbackAction(
    for prefixURL: URL,
    kind: WinePrefixKind,
    explicitFallbackPath: String? = nil,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
  ) -> WinePrefixFallbackAction {
    let fileManager = FileManager.default
    let system32 = prefixURL.appendingPathComponent(
      "drive_c/windows/system32",
      isDirectory: true
    )
    let originalURL = system32.appendingPathComponent("xinput1_4.dll")
    let backupURL = system32.appendingPathComponent("xinput1_4.dll.macxinput.bak")
    let absentURL = system32.appendingPathComponent("xinput1_4.dll.macxinput.absent")

    if let explicitFallbackPath, !explicitFallbackPath.isEmpty {
      let url = URL(fileURLWithPath: explicitFallbackPath)
      if isExistingFile(url) {
        return .symlink(target: url)
      }
    }

    if let environmentPath = environment["MACXINPUT_WINE_XINPUT14"], !environmentPath.isEmpty {
      let url = URL(fileURLWithPath: environmentPath)
      if isExistingFile(url) {
        return .symlink(target: url)
      }
    }

    let backupExists = fileManager.fileExists(atPath: backupURL.path)
    let absentExists = fileManager.fileExists(atPath: absentURL.path)

    if kind == .crossoverBottle {
      if let crossOverSource = resolveCrossOverFallbackSource(
        environment: environment,
        homeDirectory: homeDirectory
      ) {
        return .symlink(target: crossOverSource)
      }
      if isRegularFile(at: backupURL) {
        return .copyFromFile(sourceURL: backupURL)
      }
      if !backupExists && !absentExists {
        let originalExists = isSymbolicLink(at: originalURL)
          || fileManager.fileExists(atPath: originalURL.path)
        if originalExists {
          if let resolved = resolvedSymlinkTarget(at: originalURL),
             isRegularFile(at: resolved) {
            return .symlink(target: resolved)
          }
          return .copyFromFile(sourceURL: backupURL)
        }
      }
      return .none
    }

    // Generic Wine prefixes never automatically reference CrossOver.app's DLL.
    if isRegularFile(at: backupURL) {
      return .copyFromFile(sourceURL: backupURL)
    }
    if !backupExists && !absentExists {
      if isSymbolicLink(at: originalURL) {
        if let resolved = resolvedSymlinkTarget(at: originalURL),
           isRegularFile(at: resolved) {
          return .symlink(target: resolved)
        }
        return .none
      }
      if isRegularFile(at: originalURL) {
        return .copyFromFile(sourceURL: backupURL)
      }
    }
    return .none
  }

  public static func makeInstallPlan(
    prefixURL: URL,
    source: BundledBridgeDLLSource,
    explicitFallbackPath: String? = nil,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
    crossOverBottlesDirectory: URL? = WinePrefixHealthChecker.defaultCrossOverBottlesDirectory()
  ) throws -> WinePrefixInstallPlan {
    let fileManager = FileManager.default
    let system32 = prefixURL.appendingPathComponent(
      "drive_c/windows/system32",
      isDirectory: true
    )

    var isDirectory: ObjCBool = false
    let system32Exists = fileManager.fileExists(
      atPath: system32.path,
      isDirectory: &isDirectory
    )
    guard system32Exists, isDirectory.boolValue else {
      throw WinePrefixBridgeInstallerError.invalidPrefixDirectory(prefixURL.path)
    }

    var sourceDllURLs: [String: URL] = [:]
    for name in WinePrefixHealthChecker.bridgeDLLNames {
      guard let sourceURL = source.dllURLs[name], isExistingFile(sourceURL) else {
        throw WinePrefixBridgeInstallerError.sourceDLLMissing(name)
      }
      sourceDllURLs[name] = sourceURL
    }

    let kind = WinePrefixHealthChecker.prefixKind(
      at: prefixURL,
      crossOverBottlesDirectory: crossOverBottlesDirectory
    )
    let fallbackAction = resolveFallbackAction(
      for: prefixURL,
      kind: kind,
      explicitFallbackPath: explicitFallbackPath,
      environment: environment,
      homeDirectory: homeDirectory
    )

    let bridgeTargets = WinePrefixHealthChecker.bridgeDLLNames.map {
      system32.appendingPathComponent($0)
    }

    return WinePrefixInstallPlan(
      prefixName: prefixURL.lastPathComponent,
      prefixURL: prefixURL,
      kind: kind,
      sourceDirectoryURL: source.directoryURL,
      sourceDllURLs: sourceDllURLs,
      bridgeDllSha256: source.bridgeDllSha256.lowercased(),
      bridgeTargets: bridgeTargets,
      fallbackDestinationURL: system32.appendingPathComponent(
        WinePrefixHealthChecker.fallbackDLLName
      ),
      fallbackAction: fallbackAction,
      userRegURL: prefixURL.appendingPathComponent("user.reg"),
      manifestURL: prefixURL.appendingPathComponent(WinePrefixHealthChecker.manifestName)
    )
  }

  @discardableResult
  public static func apply(
    _ plan: WinePrefixInstallPlan,
    registryURL: URL? = WinePrefixRegistry.defaultRegistryURL(),
    crossOverBottlesDirectory: URL? = WinePrefixHealthChecker.defaultCrossOverBottlesDirectory()
  ) throws -> WinePrefixHealthReport {
    do {
      let fileManager = FileManager.default
      let system32 = plan.prefixURL.appendingPathComponent(
        "drive_c/windows/system32",
        isDirectory: true
      )

      for name in WinePrefixHealthChecker.bridgeDLLNames {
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
          throw WinePrefixBridgeInstallerError.sourceDLLMissing(name)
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
        fallbackSHA = WinePrefixHealthChecker.sha256Hex(of: target)
      case .copyFromFile(let sourceURL):
        try copyFileContents(from: sourceURL, to: plan.fallbackDestinationURL)
        fallbackMode = "copy"
        fallbackTarget = nil
        fallbackSHA = WinePrefixHealthChecker.sha256Hex(of: plan.fallbackDestinationURL)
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

      if let registryURL {
        try WinePrefixRegistry.register(plan.prefixURL, registryURL: registryURL)
      }
    } catch let error as WinePrefixBridgeInstallerError {
      throw error
    } catch {
      throw WinePrefixBridgeInstallerError.ioError(error.localizedDescription)
    }

    return WinePrefixHealthChecker.inspectPrefix(
      at: plan.prefixURL,
      expectedBridgeSha256: plan.bridgeDllSha256,
      crossOverBottlesDirectory: crossOverBottlesDirectory
    )
  }

  public static func makeUninstallPlan(
    prefixURL: URL,
    crossOverBottlesDirectory: URL? = WinePrefixHealthChecker.defaultCrossOverBottlesDirectory()
  ) throws -> WinePrefixUninstallPlan {
    guard WinePrefixHealthChecker.isValidWinePrefixDirectory(at: prefixURL) else {
      throw WinePrefixBridgeInstallerError.invalidPrefixDirectory(prefixURL.path)
    }

    let fileManager = FileManager.default
    let system32 = prefixURL.appendingPathComponent(
      "drive_c/windows/system32",
      isDirectory: true
    )

    var actions: [WinePrefixUninstallDLLAction] = []
    for name in WinePrefixHealthChecker.bridgeDLLNames {
      let targetURL = system32.appendingPathComponent(name)
      let backupURL = URL(fileURLWithPath: targetURL.path + ".macxinput.bak")
      let absentURL = URL(fileURLWithPath: targetURL.path + ".macxinput.absent")
      let absentExists = fileManager.fileExists(atPath: absentURL.path)
      let targetExists = isSymbolicLink(at: targetURL)
        || fileManager.fileExists(atPath: targetURL.path)

      let actionKind: WinePrefixUninstallDLLAction.ActionKind
      if isRegularFile(at: backupURL) {
        actionKind = .restoreBackup(backupURL: backupURL)
      } else if targetExists || absentExists {
        actionKind = .removeInstalled(absentMarkerURL: absentExists ? absentURL : nil)
      } else {
        actionKind = .none
      }
      actions.append(
        WinePrefixUninstallDLLAction(name: name, targetURL: targetURL, kind: actionKind)
      )
    }

    return WinePrefixUninstallPlan(
      prefixName: prefixURL.lastPathComponent,
      prefixURL: prefixURL,
      kind: WinePrefixHealthChecker.prefixKind(
        at: prefixURL,
        crossOverBottlesDirectory: crossOverBottlesDirectory
      ),
      dllActions: actions,
      fallbackURL: system32.appendingPathComponent(WinePrefixHealthChecker.fallbackDLLName),
      manifestURL: prefixURL.appendingPathComponent(WinePrefixHealthChecker.manifestName),
      userRegURL: prefixURL.appendingPathComponent("user.reg")
    )
  }

  @discardableResult
  public static func apply(
    _ plan: WinePrefixUninstallPlan,
    registryURL: URL? = WinePrefixRegistry.defaultRegistryURL(),
    crossOverBottlesDirectory: URL? = WinePrefixHealthChecker.defaultCrossOverBottlesDirectory()
  ) throws -> WinePrefixHealthReport {
    do {
      let fileManager = FileManager.default

      for action in plan.dllActions {
        switch action.kind {
        case .restoreBackup(let backupURL):
          try removeFileOrSymlink(at: action.targetURL)
          if fileManager.fileExists(atPath: backupURL.path) {
            try fileManager.moveItem(at: backupURL, to: action.targetURL)
          }
          let absentURL = URL(fileURLWithPath: action.targetURL.path + ".macxinput.absent")
          try removeFileOrSymlink(at: absentURL)
        case .removeInstalled(let absentMarkerURL):
          try removeFileOrSymlink(at: action.targetURL)
          if let absentMarkerURL {
            try removeFileOrSymlink(at: absentMarkerURL)
          }
          let absentURL = URL(fileURLWithPath: action.targetURL.path + ".macxinput.absent")
          try removeFileOrSymlink(at: absentURL)
        case .none:
          break
        }
      }

      try removeFileOrSymlink(at: plan.fallbackURL)
      try removeFileOrSymlink(at: plan.manifestURL)
      try removeDllOverrides(at: plan.userRegURL)

      if let registryURL {
        try WinePrefixRegistry.unregister(plan.prefixURL, registryURL: registryURL)
      }
    } catch let error as WinePrefixBridgeInstallerError {
      throw error
    } catch {
      throw WinePrefixBridgeInstallerError.ioError(error.localizedDescription)
    }

    return WinePrefixHealthChecker.inspectPrefix(
      at: plan.prefixURL,
      crossOverBottlesDirectory: crossOverBottlesDirectory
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

  private static func isRegularFile(at url: URL) -> Bool {
    !isSymbolicLink(at: url) && isExistingFile(url)
  }

  private static func resolvedSymlinkTarget(at url: URL) -> URL? {
    guard isSymbolicLink(at: url) else {
      return nil
    }
    return url.standardizedFileURL.resolvingSymlinksInPath()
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
      throw WinePrefixBridgeInstallerError.ioError(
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

    let overrideLines = WinePrefixHealthChecker.dllOverrideNames.map {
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
        if WinePrefixHealthChecker.dllOverrideNames.contains(where: {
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

  private static func removeDllOverrides(at userRegURL: URL) throws {
    guard let data = try? Data(contentsOf: userRegURL) else {
      return
    }
    let content = String(decoding: data, as: UTF8.self)
    var inOverrideSection = false
    var result = ""

    for line in splitLinesPreservingEndings(content) {
      let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.hasPrefix("[") {
        if trimmed.lowercased().hasPrefix("[software\\\\wine\\\\dlloverrides]") {
          inOverrideSection = true
        } else if inOverrideSection {
          inOverrideSection = false
        }
      }

      if inOverrideSection {
        let stripped = trimmed
        if WinePrefixHealthChecker.dllOverrideNames.contains(where: {
          stripped.hasPrefix("\"\($0)\"=")
        }) {
          continue
        }
      }
      result.append(line)
    }

    if result != content {
      try Data(result.utf8).write(to: userRegURL, options: .atomic)
    }
  }

  private static func splitLinesPreservingEndings(_ text: String) -> [String] {
    var lines: [String] = []
    var current = ""
    for character in text {
      current.append(character)
      if character == "\n" {
        lines.append(current)
        current = ""
      }
    }
    if !current.isEmpty {
      lines.append(current)
    }
    return lines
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

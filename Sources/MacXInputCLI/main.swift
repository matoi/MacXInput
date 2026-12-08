import ApplicationServices
import Foundation
import MacXInputCore
import MacXInputUSB

@main
enum MacXInputMain {
  static func main() {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let command = args.first else {
      printUsage()
      exit(0)
    }

    switch command {
    case "list":
      runList()
    case "monitor":
      let index = parseIntOption(args, flag: "--index") ?? 0
      runSession(index: index, mode: .monitor)
    case "keyboard":
      let index = parseIntOption(args, flag: "--index") ?? 0
      let configPath = parseStringOption(args, flag: "--config")
      runSession(index: index, mode: .keyboard(configPath: configPath))
    case "bridge":
      let index = parseIntOption(args, flag: "--index") ?? 0
      let slot = parseIntOption(args, flag: "--slot") ?? 0
      runSession(index: index, mode: .bridge(slot: slot))
    case "dump-default-config":
      runDumpDefaultConfig()
    case "-h", "--help", "help":
      printUsage()
    default:
      fputs("Unknown command: \(command)\n\n", stderr)
      printUsage()
      exit(2)
    }
  }

  private enum Mode {
    case monitor
    case keyboard(configPath: String?)
    case bridge(slot: Int)
  }

  private static func runList() {
    let devices = XUSBDeviceDiscovery.listDevices()
    if devices.isEmpty {
      print("No X-Input (XUSB FF/5D/01) controllers detected.")
      return
    }
    for device in devices {
      let owner = device.exclusiveOwner.map { " [exclusive owner: \($0)]" } ?? " [available]"
      print(
        String(
          format: "[%d] %@ - %@ (%@) loc=0x%08X if=%u%@",
          device.index,
          device.vendorName,
          device.productName,
          device.vidPidString,
          device.locationID,
          device.interfaceNumber,
          owner
        )
      )
    }
  }

  private static func runDumpDefaultConfig() {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(KeyboardProfile.fightingDefault),
      let text = String(data: data, encoding: .utf8)
    {
      print(text)
    }
  }

  private static func runSession(index: Int, mode: Mode) {
    let devices = XUSBDeviceDiscovery.listDevices()
    guard !devices.isEmpty else {
      fputs("\(XUSBTransportError.noDeviceFound)\n", stderr)
      exit(1)
    }
    guard devices.indices.contains(index) else {
      fputs("\(XUSBTransportError.invalidDeviceIndex(index, available: devices.count))\n", stderr)
      exit(1)
    }
    let device = devices[index]

    let output: any XInputOutput
    var heartbeatBridge: SharedMemoryBridge?
    switch mode {
    case .monitor:
      output = ConsoleMonitorOutput()
    case .keyboard(let configPath):
      if !AXIsProcessTrusted() {
        fputs(
          "Warning: Accessibility permission is not granted for this terminal/binary.\n"
            + "Grant access in System Settings > Privacy & Security > Accessibility to send key events.\n",
          stderr
        )
      }
      do {
        let profile: KeyboardProfile
        if let configPath {
          profile = try KeyboardProfile.load(from: URL(fileURLWithPath: configPath))
        } else {
          profile = .fightingDefault
        }
        output = try KeyboardOutput(profile: profile)
      } catch {
        fputs("Failed to load keyboard profile: \(error)\n", stderr)
        exit(1)
      }
    case .bridge(let slot):
      do {
        let bridge = try SharedMemoryBridge()
        bridge.bumpHostHeartbeat()
        heartbeatBridge = bridge
        output = SharedMemoryOutput(bridge: bridge, slot: slot)
        print("Shared memory bridge active at \(SharedMemoryLayout.defaultPath) (slot \(slot)).")
      } catch {
        fputs("Failed to initialize shared memory bridge: \(error)\n", stderr)
        exit(1)
      }
    }

    let stopSemaphore = DispatchSemaphore(value: 0)
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)

    let signalQueue = DispatchQueue(label: "com.macxinput.signal", qos: .userInteractive)
    let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
    sigIntSource.setEventHandler { stopSemaphore.signal() }
    sigIntSource.resume()

    let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
    sigTermSource.setEventHandler { stopSemaphore.signal() }
    sigTermSource.resume()

    var heartbeatTimer: DispatchSourceTimer?
    if let heartbeatBridge {
      let timer = DispatchSource.makeTimerSource(queue: signalQueue)
      timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
      timer.setEventHandler {
        heartbeatBridge.bumpHostHeartbeat()
      }
      timer.resume()
      heartbeatTimer = timer
    }
    defer { heartbeatTimer?.cancel() }

    do {
      let reader = try XUSBReader(
        device: device,
        onReport: { state, timestamp in
          output.handle(state, timestamp: timestamp)
        },
        onDisconnect: { status in
          fputs("\nController disconnected (IOReturn=0x\(String(UInt32(bitPattern: status), radix: 16))).\n", stderr)
          output.releaseAll()
          stopSemaphore.signal()
        }
      )

      print(
        String(
          format: "Connected: %@ %@ (%@) | EP=0x%02X interval=%ums | Press Ctrl+C to stop.",
          device.vendorName,
          device.productName,
          device.vidPidString,
          reader.endpointAddress,
          reader.pollingIntervalMs
        )
      )
      fflush(stdout)

      try reader.start(pipelineDepth: 4)
      stopSemaphore.wait()
      reader.stop()
      output.releaseAll()
    } catch {
      fputs("Error: \(error)\n", stderr)
      exit(1)
    }
  }

  private static func parseIntOption(_ args: [String], flag: String) -> Int? {
    guard let raw = parseStringOption(args, flag: flag) else { return nil }
    return Int(raw)
  }

  private static func parseStringOption(_ args: [String], flag: String) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
  }

  private static func printUsage() {
    print(
      """
      MacXInput - Low-latency macOS USB X-Input (XUSB) bridge

      Usage:
        macxinput list
        macxinput monitor [--index N]
        macxinput keyboard [--index N] [--config path.json]
        macxinput bridge [--index N] [--slot 0-3]
        macxinput dump-default-config
      """
    )
  }
}

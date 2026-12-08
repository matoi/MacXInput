import Foundation
import IOKit
import IOUSBHost
import MacXInputCore

/// Discovered USB X-Input (XUSB) interface metadata.
public struct XUSBDeviceInfo: Sendable {
  public let index: Int
  public let vendorID: UInt16
  public let productID: UInt16
  public let locationID: UInt32
  public let interfaceNumber: UInt8
  public let productName: String
  public let vendorName: String
  public let exclusiveOwner: String?
  /// Trimmed USB serial number, or `nil` when the device does not expose one.
  public let serialNumber: String?

  public init(
    index: Int,
    vendorID: UInt16,
    productID: UInt16,
    locationID: UInt32,
    interfaceNumber: UInt8,
    productName: String,
    vendorName: String,
    exclusiveOwner: String?,
    serialNumber: String?
  ) {
    self.index = index
    self.vendorID = vendorID
    self.productID = productID
    self.locationID = locationID
    self.interfaceNumber = interfaceNumber
    self.productName = productName
    self.vendorName = vendorName
    self.exclusiveOwner = exclusiveOwner
    self.serialNumber = Self.normalizedSerialNumber(serialNumber)
  }

  public var vidPidString: String {
    String(format: "%04X:%04X", vendorID, productID)
  }

  /// Stable key used to persist per-controller output modes.
  ///
  /// Serial numbers disambiguate otherwise identical controllers:
  /// - With serial: `VID:PID:if=<N>:sn=<serial>`
  /// - Without serial: `VID:PID:if=<N>`
  public var persistenceKey: String {
    let base = "\(vidPidString):if=\(interfaceNumber)"
    guard let serialNumber else { return base }
    return "\(base):sn=\(serialNumber)"
  }

  /// Trims surrounding whitespace and treats an empty result as no serial number.
  public static func normalizedSerialNumber(_ raw: String?) -> String? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
      !trimmed.isEmpty
    else { return nil }
    return trimmed
  }
}

public enum XUSBTransportError: Error, CustomStringConvertible {
  case noDeviceFound
  case invalidDeviceIndex(Int, available: Int)
  case serviceNotFound
  case interruptInEndpointNotFound
  case openFailed(String)

  public var description: String {
    switch self {
    case .noDeviceFound:
      return "No X-Input (XUSB class FF/5D/01) USB controller found."
    case .invalidDeviceIndex(let requested, let available):
      return "Device index \(requested) out of range (available: 0..<\(available))."
    case .serviceNotFound:
      return "Target USB interface service disappeared before opening."
    case .interruptInEndpointNotFound:
      return "No Interrupt IN endpoint found on the XUSB interface."
    case .openFailed(let message):
      return "Failed to open USB interface: \(message)"
    }
  }
}

/// Discovers standard XUSB interfaces (class 0xFF, subclass 0x5D, protocol 0x01) without hardcoding VID/PID.
public enum XUSBDeviceDiscovery {
  public static let xusbClass: Int = 0xFF
  public static let xusbSubClass: Int = 0x5D
  public static let xusbProtocol: Int = 0x01

  public static func listDevices() -> [XUSBDeviceInfo] {
    var result: [XUSBDeviceInfo] = []
    enumerateXUSBServices { service in
      let vendorID = UInt16(truncatingIfNeeded: intProperty(service, "idVendor") ?? 0)
      let productID = UInt16(truncatingIfNeeded: intProperty(service, "idProduct") ?? 0)
      let locationID = UInt32(truncatingIfNeeded: intProperty(service, "locationID") ?? 0)
      let interfaceNumber = UInt8(truncatingIfNeeded: intProperty(service, "bInterfaceNumber") ?? 0)
      let productName = stringProperty(service, "USB Product Name") ?? "Unknown X-Input Controller"
      let vendorName = stringProperty(service, "USB Vendor Name") ?? "Unknown Vendor"
      let exclusiveOwner = stringProperty(service, "UsbExclusiveOwner")
      let serialNumber = findSerialNumber(startingAt: service)

      result.append(
        XUSBDeviceInfo(
          index: result.count,
          vendorID: vendorID,
          productID: productID,
          locationID: locationID,
          interfaceNumber: interfaceNumber,
          productName: productName,
          vendorName: vendorName,
          exclusiveOwner: exclusiveOwner,
          serialNumber: serialNumber
        )
      )
    }
    return result
  }

  static func findService(for device: XUSBDeviceInfo) -> io_service_t? {
    var matched: io_service_t?
    enumerateXUSBServices { service in
      guard matched == nil else { return }
      let locationID = UInt32(truncatingIfNeeded: intProperty(service, "locationID") ?? 0)
      let interfaceNumber = UInt8(truncatingIfNeeded: intProperty(service, "bInterfaceNumber") ?? 0)
      if locationID == device.locationID && interfaceNumber == device.interfaceNumber {
        IOObjectRetain(service)
        matched = service
      }
    }
    return matched
  }

  private static func enumerateXUSBServices(_ body: (io_service_t) -> Void) {
    guard let matching = IOServiceMatching("IOUSBHostInterface") else { return }
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS
    else { return }
    defer { IOObjectRelease(iterator) }

    while case let service = IOIteratorNext(iterator), service != 0 {
      defer { IOObjectRelease(service) }
      guard
        intProperty(service, "bInterfaceClass") == xusbClass,
        intProperty(service, "bInterfaceSubClass") == xusbSubClass,
        intProperty(service, "bInterfaceProtocol") == xusbProtocol
      else { continue }
      body(service)
    }
  }

  private static func intProperty(_ service: io_service_t, _ key: String) -> Int? {
    IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
      .takeRetainedValue() as? Int
  }

  private static func stringProperty(_ service: io_service_t, _ key: String) -> String? {
    IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
      .takeRetainedValue() as? String
  }

  /// Searches the interface and its ancestors for `USB Serial Number`.
  ///
  /// USB serial numbers are usually published on the parent USB device node rather than the
  /// interface node, so a bounded recursive parent walk is required.
  private static func findSerialNumber(
    startingAt service: io_service_t,
    depth: Int = 0
  ) -> String? {
    if let raw = stringProperty(service, "USB Serial Number"),
      let normalized = XUSBDeviceInfo.normalizedSerialNumber(raw)
    {
      return normalized
    }
    guard depth < 8 else { return nil }

    var parent: io_registry_entry_t = 0
    guard IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS,
      parent != 0
    else { return nil }
    defer { IOObjectRelease(parent) }
    return findSerialNumber(startingAt: parent, depth: depth + 1)
  }
}

/// Low-latency pipelined Interrupt IN reader backed by Apple's IOUSBHost.
///
/// Design for minimal latency:
/// - Keeps `pipelineDepth` (4) DMA buffers permanently queued in the USB host controller so no
///   polling frame is ever missed between callbacks.
/// - Decodes the 20-byte XUSB report directly inside the `.userInteractive` callback without
///   actor hops, Task spawning, or heap allocations.
public final class XUSBReader: @unchecked Sendable {
  /// Single-shot bridge from the IOKit interest handler to the reader instance.
  ///
  /// The interest handler is passed to `IOUSBHostInterface` before every stored property is
  /// initialized, so it cannot capture `self` directly.
  private final class DisconnectSink: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((IOReturn) -> Void)?

    func install(_ handler: @escaping (IOReturn) -> Void) {
      lock.lock()
      self.handler = handler
      lock.unlock()
    }

    func fire(_ status: IOReturn) {
      let handler: ((IOReturn) -> Void)?
      lock.lock()
      handler = self.handler
      lock.unlock()
      handler?(status)
    }
  }

  /// `kIOMessageServiceIsTerminated` (`iokit_common_msg(0x010)`) is not importable into Swift.
  private static let serviceTerminatedMessage: UInt32 = 0xE000_0010

  private let interface: IOUSBHostInterface
  private let pipe: IOUSBHostPipe
  private let outPipe: IOUSBHostPipe?
  private let maxPacketSize: Int
  private let queue: DispatchQueue
  private let onReport: (XInputState, UInt64) -> Void
  private let onDisconnect: (IOReturn) -> Void
  private let disconnectSink: DisconnectSink
  private let lock = NSLock()
  private var isRunning = false
  private var isDestroyed = false
  private var buffers: [NSMutableData] = []
  private var activityToken: NSObjectProtocol?

  public let endpointAddress: UInt8
  public let pollingIntervalMs: UInt8

  /// Reports whether the Interrupt IN pipeline is still actively reading.
  public var isActive: Bool {
    lock.withLock { isRunning && !isDestroyed }
  }

  public init(
    device: XUSBDeviceInfo,
    onReport: @escaping (XInputState, UInt64) -> Void,
    onDisconnect: @escaping (IOReturn) -> Void
  ) throws {
    guard let service = XUSBDeviceDiscovery.findService(for: device) else {
      throw XUSBTransportError.serviceNotFound
    }
    defer { IOObjectRelease(service) }

    let queue = DispatchQueue(
      label: "com.macxinput.usb.\(device.locationID)",
      qos: .userInteractive
    )

    let sink = DisconnectSink()
    let usbInterface: IOUSBHostInterface
    do {
      usbInterface = try IOUSBHostInterface(
        __ioService: service,
        options: [],
        queue: queue,
        interestHandler: { _, messageType, _ in
          // Some hubs complete pending Interrupt IN transfers only with `kIOReturnAborted`,
          // so the termination message is the only reliable disconnect signal.
          if messageType == XUSBReader.serviceTerminatedMessage {
            sink.fire(kIOReturnAborted)
          }
        }
      )
    } catch {
      throw XUSBTransportError.openFailed(error.localizedDescription)
    }

    guard let endpoint = Self.findInterruptInEndpoint(on: usbInterface) else {
      usbInterface.destroy()
      throw XUSBTransportError.interruptInEndpointNotFound
    }

    let inPipe: IOUSBHostPipe
    do {
      inPipe = try usbInterface.copyPipe(withAddress: Int(endpoint.address))
    } catch {
      usbInterface.destroy()
      throw XUSBTransportError.openFailed("copyPipe failed: \(error.localizedDescription)")
    }

    let outPipe: IOUSBHostPipe?
    if let outEndpoint = Self.findInterruptEndpoint(on: usbInterface, isIn: false) {
      outPipe = try? usbInterface.copyPipe(withAddress: Int(outEndpoint.address))
    } else {
      outPipe = nil
    }

    self.interface = usbInterface
    self.pipe = inPipe
    self.outPipe = outPipe
    self.maxPacketSize = max(endpoint.maxPacketSize, XUSBParser.inputReportLength)
    self.endpointAddress = endpoint.address
    self.pollingIntervalMs = endpoint.interval
    self.queue = queue
    self.onReport = onReport
    self.onDisconnect = onDisconnect
    self.disconnectSink = sink

    sink.install { [weak self] status in
      self?.handleTransportFailure(status)
    }
  }

  deinit {
    stop()
  }

  /// Starts pipelined Interrupt IN reads and disables macOS App Nap / timer coalescing.
  public func start(pipelineDepth: Int = 4) throws {
    lock.lock()
    defer { lock.unlock() }
    guard !isRunning, !isDestroyed else { return }

    activityToken = ProcessInfo.processInfo.beginActivity(
      options: [.latencyCritical, .userInitiated],
      reason: "Low-latency USB X-Input controller polling"
    )

    buffers = try (0..<max(1, pipelineDepth)).map { _ in
      try interface.ioData(withCapacity: maxPacketSize)
    }
    isRunning = true

    for buffer in buffers {
      try enqueue(buffer)
    }

    // Best-effort XUSB Player 1 LED init packet (0x01 0x03 0x06) for fightsticks / clones
    // that expect a host LED command to stop blinking or begin streaming input reports.
    sendPlayerOneLEDInit()
  }

  private func sendPlayerOneLEDInit() {
    guard let outPipe else { return }
    let packet: [UInt8] = [0x01, 0x03, 0x06]
    guard let data = try? interface.ioData(withCapacity: packet.count) else { return }
    packet.withUnsafeBytes { src in
      if let base = src.baseAddress {
        memcpy(data.mutableBytes, base, packet.count)
      }
    }
    nonisolated(unsafe) let dmaOut = data
    try? outPipe.enqueueIORequest(with: dmaOut, completionTimeout: 0) { _, _ in
      _ = dmaOut
    }
  }

  public func stop() {
    lock.lock()
    // `isDestroyed` is the single-shot gate: a disconnect callback may already have cleared
    // `isRunning`, but the transport still needs to abort and destroy exactly once.
    let shouldTearDown = !isDestroyed
    isDestroyed = true
    isRunning = false
    let token = activityToken
    activityToken = nil
    buffers.removeAll()
    lock.unlock()

    if let token {
      ProcessInfo.processInfo.endActivity(token)
    }
    if shouldTearDown {
      try? pipe.__abort(with: .asynchronous)
      interface.destroy()
    }
  }

  private func handleTransportFailure(_ status: IOReturn) {
    let shouldNotify: Bool = lock.withLock {
      guard isRunning, !isDestroyed else { return false }
      isRunning = false
      return true
    }
    if shouldNotify {
      onDisconnect(status)
    }
  }

  private func enqueue(_ buffer: NSMutableData) throws {
    nonisolated(unsafe) let dmaBuffer = buffer
    try pipe.enqueueIORequest(with: dmaBuffer, completionTimeout: 0) {
      [weak self] status, bytesTransferred in
      guard let self else { return }
      let timestamp = mach_absolute_time()

      if status == kIOReturnSuccess {
        if bytesTransferred >= XUSBParser.inputReportLength {
          let raw = UnsafeRawBufferPointer(start: dmaBuffer.bytes, count: bytesTransferred)
          if let state = XUSBParser.parse(raw) {
            self.onReport(state, timestamp)
          }
        }
        self.requeueIfRunning(dmaBuffer)
      } else if status == kIOReturnAborted {
        return
      } else {
        self.handleTransportFailure(status)
      }
    }
  }

  private func requeueIfRunning(_ buffer: NSMutableData) {
    let active = lock.withLock { isRunning && !isDestroyed }
    guard active else { return }
    do {
      try enqueue(buffer)
    } catch {
      handleTransportFailure(kIOReturnError)
    }
  }

  private struct EndpointSpec {
    let address: UInt8
    let maxPacketSize: Int
    let interval: UInt8
  }

  private static func findInterruptInEndpoint(on usbInterface: IOUSBHostInterface) -> EndpointSpec? {
    findInterruptEndpoint(on: usbInterface, isIn: true)
  }

  private static func findInterruptEndpoint(
    on usbInterface: IOUSBHostInterface,
    isIn targetIsIn: Bool
  ) -> EndpointSpec? {
    let configDesc = usbInterface.configurationDescriptor
    let ifaceDesc = usbInterface.interfaceDescriptor
    var current: UnsafePointer<IOUSBDescriptorHeader>? = nil

    while let next = IOUSBGetNextEndpointDescriptor(configDesc, ifaceDesc, current) {
      current = UnsafeRawPointer(next).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
      let descriptor = next.pointee
      let transferType = descriptor.bmAttributes & 0x03
      let isIn = (descriptor.bEndpointAddress & 0x80) != 0
      // USB 2.0 spec Table 9-13: bmAttributes bits 1..0 == 3 means Interrupt transfer.
      if transferType == 3, isIn == targetIsIn {
        return EndpointSpec(
          address: descriptor.bEndpointAddress,
          maxPacketSize: Int(descriptor.wMaxPacketSize & 0x07FF),
          interval: descriptor.bInterval
        )
      }
    }
    return nil
  }
}

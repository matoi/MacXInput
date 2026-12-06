import CoreGraphics
import Foundation
import MacXInputCore

/// Output sink protocol so monitor, keyboard, and future virtual gamepad backends are interchangeable.
public protocol XInputOutput: AnyObject {
  func handle(_ state: XInputState, timestamp: UInt64)
  func releaseAll()
}

/// High-resolution Mach timebase converter.
enum MachClock {
  private static let timebase: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
  }()

  @inlinable
  static func nanoseconds(between start: UInt64, and end: UInt64) -> UInt64 {
    guard end >= start else { return 0 }
    let delta = end - start
    return (delta &* UInt64(timebase.numer)) / UInt64(timebase.denom)
  }
}

/// Diagnostic output that prints state transitions and measures polling interval / processing latency.
public final class ConsoleMonitorOutput: XInputOutput {
  private var lastState: XInputState?
  private var lastPacketTimestamp: UInt64 = 0
  private var packetCount: UInt64 = 0
  private var intervalSumNs: UInt64 = 0
  private var minIntervalNs: UInt64 = .max
  private var maxIntervalNs: UInt64 = 0

  public init() {}

  public func handle(_ state: XInputState, timestamp: UInt64) {
    packetCount &+= 1
    if lastPacketTimestamp != 0 {
      let dt = MachClock.nanoseconds(between: lastPacketTimestamp, and: timestamp)
      intervalSumNs &+= dt
      if dt < minIntervalNs { minIntervalNs = dt }
      if dt > maxIntervalNs { maxIntervalNs = dt }
    }
    lastPacketTimestamp = timestamp

    if state != lastState {
      lastState = state
      let processNs = MachClock.nanoseconds(between: timestamp, and: mach_absolute_time())
      let buttons = state.buttons.activeNames.joined(separator: "+")
      let buttonText = buttons.isEmpty ? "-" : buttons
      let avgMs: Double =
        packetCount > 1
        ? Double(intervalSumNs) / Double(packetCount - 1) / 1_000_000.0
        : 0.0
      let hz: Double = avgMs > 0 ? (1000.0 / avgMs) : 0.0
      print(
        String(
          format: "[pkt #%llu | %.2f ms (%.0f Hz) | proc %llu us] BTN=[%@] LT=%u RT=%u LS=(%d,%d) RS=(%d,%d)",
          packetCount,
          avgMs,
          hz,
          processNs / 1000,
          buttonText,
          state.leftTrigger,
          state.rightTrigger,
          state.leftStickX,
          state.leftStickY,
          state.rightStickX,
          state.rightStickY
        )
      )
      fflush(stdout)
    }
  }

  public func releaseAll() {
    if packetCount > 1 {
      let avgMs = Double(intervalSumNs) / Double(packetCount - 1) / 1_000_000.0
      let minMs = Double(minIntervalNs) / 1_000_000.0
      let maxMs = Double(maxIntervalNs) / 1_000_000.0
      print(
        String(
          format: "\nSummary: %llu packets | interval avg=%.3f ms (%.0f Hz) min=%.3f ms max=%.3f ms",
          packetCount,
          avgMs,
          avgMs > 0 ? 1000.0 / avgMs : 0.0,
          minMs,
          maxMs
        )
      )
    }
  }
}

/// Ultra-low-latency keyboard output via CoreGraphics (`CGEvent`).
///
/// Works with macOS native games, CrossOver, and Steam on CrossOver
/// (requires macOS Accessibility permission).
public final class KeyboardOutput: XInputOutput {
  private let bindings: [CompiledKeyBinding]
  private let triggerThreshold: UInt8
  private let leftStickAsDpad: Bool
  private let stickDeadzone: Int16
  private let eventSource: CGEventSource?
  private var activeBits: UInt32 = 0

  public init(profile: KeyboardProfile) throws {
    self.bindings = try profile.compile()
    self.triggerThreshold = profile.triggerThreshold
    self.leftStickAsDpad = profile.leftStickAsDpad
    self.stickDeadzone = profile.stickDeadzone
    self.eventSource = CGEventSource(stateID: .hidSystemState)
  }

  public func handle(_ state: XInputState, timestamp: UInt64) {
    let nextBits = DigitalState.from(
      state: state,
      triggerThreshold: triggerThreshold,
      leftStickAsDpad: leftStickAsDpad,
      stickDeadzone: stickDeadzone
    ).rawValue
    let changed = nextBits ^ activeBits
    guard changed != 0 else { return }

    for binding in bindings where (changed & binding.bitMask) != 0 {
      let isDown = (nextBits & binding.bitMask) != 0
      postKey(code: binding.keyCode, isDown: isDown)
    }
    activeBits = nextBits
  }

  public func releaseAll() {
    guard activeBits != 0 else { return }
    for binding in bindings where (activeBits & binding.bitMask) != 0 {
      postKey(code: binding.keyCode, isDown: false)
    }
    activeBits = 0
  }

  @inline(__always)
  private func postKey(code: UInt16, isDown: Bool) {
    guard let event = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: isDown)
    else { return }
    event.post(tap: .cghidEventTap)
  }
}

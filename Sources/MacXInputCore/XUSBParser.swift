/// Fast, zero-allocation parser for standard Xbox 360 XUSB input packets (20 bytes).
///
/// Packet layout (little-endian):
/// - Byte 0: Message type (`0x00` = input data)
/// - Byte 1: Packet size (`0x14` = 20 bytes)
/// - Bytes 2..3: Button bitmask (`UInt16`)
/// - Byte 4: Left trigger (`UInt8`)
/// - Byte 5: Right trigger (`UInt8`)
/// - Bytes 6..7: Left stick X (`Int16`)
/// - Bytes 8..9: Left stick Y (`Int16`)
/// - Bytes 10..11: Right stick X (`Int16`)
/// - Bytes 12..13: Right stick Y (`Int16`)
/// - Bytes 14..19: Reserved
public enum XUSBParser {
  public static let inputReportType: UInt8 = 0x00
  public static let inputReportLength: Int = 20

  @inlinable
  public static func parse(_ buffer: UnsafeRawBufferPointer) -> XInputState? {
    guard buffer.count >= inputReportLength else { return nil }
    guard buffer[0] == inputReportType, buffer[1] == UInt8(inputReportLength) else {
      return nil
    }

    let rawButtons = UInt16(buffer[2]) | (UInt16(buffer[3]) << 8)
    let leftTrigger = buffer[4]
    let rightTrigger = buffer[5]
    let leftStickX = Int16(bitPattern: UInt16(buffer[6]) | (UInt16(buffer[7]) << 8))
    let leftStickY = Int16(bitPattern: UInt16(buffer[8]) | (UInt16(buffer[9]) << 8))
    let rightStickX = Int16(bitPattern: UInt16(buffer[10]) | (UInt16(buffer[11]) << 8))
    let rightStickY = Int16(bitPattern: UInt16(buffer[12]) | (UInt16(buffer[13]) << 8))

    return XInputState(
      buttons: XInputButtons(rawValue: rawButtons),
      leftTrigger: leftTrigger,
      rightTrigger: rightTrigger,
      leftStickX: leftStickX,
      leftStickY: leftStickY,
      rightStickX: rightStickX,
      rightStickY: rightStickY
    )
  }

  @inlinable
  public static func parse(_ bytes: [UInt8]) -> XInputState? {
    bytes.withUnsafeBytes { parse($0) }
  }
}

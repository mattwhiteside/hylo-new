import Archivist
import BigInt
import FrontEnd
import Utilities

/// The value of a `MachineType` instance.
enum BuiltinValue: Hashable, Sendable {

  /// 1-bit builtin integer type.
  case i1(Bool)

  /// 8-bit builtin integer type.
  case i8(UInt8)

  /// 16-bit builtin integer type.
  case i16(UInt16)

  /// 32-bit builtin integer type.
  case i32(UInt32)

  /// 64-bit builtin integer type.
  case i64(UInt64)

  /// 128-bit builtin integer type.
  case i128(UInt128)

  case f16(UInt16)

  case f32(UInt32)

  case f64(UInt64)
  // TODO: support ptr.

  /// The value of the stored `i1`, if any.
  public var i1: Bool? {
    switch self {
    case .i1(let v): v
    default: nil
    }
  }

  /// The value of the stored `i8`, if any.
  public var i8: UInt8? {
    switch self {
    case .i8(let v): v
    default: nil
    }
  }

  /// The value of the stored `i16`, if any.
  public var i16: UInt16? {
    switch self {
    case .i16(let v): v
    default: nil
    }
  }

  /// The value of the stored `i32`, if any.
  public var i32: UInt32? {
    switch self {
    case .i32(let v): v
    default: nil
    }
  }

  /// The value of the stored `i64`, if any.
  public var i64: UInt64? {
    switch self {
    case .i64(let v): v
    default: nil
    }
  }

  /// The value of the stored `i128`, if any.
  public var i128: UInt128? {
    switch self {
    case .i128(let v): v
    default: nil
    }
  }

  public var f16: UInt16? {
    if case .f16(let bits) = self { bits } else { nil }
  }

  public var f32: UInt32? {
    if case .f32(let bits) = self { bits } else { nil }
  }

  public var f64: UInt64? {
    if case .f64(let bits) = self { bits } else { nil }
  }

  /// The magnitude of stored integer value.
  public var asUInt128: UInt128 {
    switch self {
    case .i8(let v): UInt128(v)
    case .i16(let v): UInt128(v)
    case .i32(let v): UInt128(v)
    case .i64(let v): UInt128(v)
    case .i128(let v): UInt128(v)
    default: unreachable()
    }
  }

  /// The type of the stored value.
  public var type: MachineType {
    switch self {
    case .i1(_): MachineType.i(1)
    case .i8(_): MachineType.i(8)
    case .i16(_): MachineType.i(16)
    case .i32(_): MachineType.i(32)
    case .i64(_): MachineType.i(64)
    case .i128(_): MachineType.i(128)
    case .f16(_): MachineType.float16
    case .f32(_): MachineType.float32
    case .f64(_): MachineType.float64
    }
  }

}

extension BuiltinValue {

  /// Creates a `w`-bit integer storing the two's-complement representation of `n`.
  public init(_ n: BigInt, bitWidth w: UInt8) {
    precondition(n.isRepresentable(asIntegerOfBitWidth: w))
    self =
      switch w {
      case 1: .i1(n != 0)
      case 8: .i8(UInt8(truncatingIfNeeded: n))
      case 16: .i16(UInt16(truncatingIfNeeded: n))
      case 32: .i32(UInt32(truncatingIfNeeded: n))
      case 64: .i64(UInt64(truncatingIfNeeded: n))
      case 128: .i128(UInt128(truncatingIfNeeded: n))
      default: preconditionFailure("Unknown integer bit width.")
      }
  }

  /// Creates an instance of `MachineType.i(1)` having value `b`.
  public init(_ b: Bool) {
    self = .i1(b)
  }

  /// Creates a value of type `t` by interpreting its byte representation `storage`
  /// according to the layout provided by `layouts`.
  public init<Bytes: Collection<UInt8>>(
    _ storage: Bytes,
    type t: MachineType,
    layouts: inout LayoutComputer
  ) {
    switch t {
    case .i(let bitWidth):
      self = .init(
        BigInt(unsignedFrom: storage, storedIn: layouts.abi.byteOrder),
        bitWidth: bitWidth
      )

    case .word:
      self = .init(
        BigInt(unsignedFrom: storage, storedIn: layouts.abi.byteOrder),
        bitWidth: layouts.abi.bitsInAPointer
      )

    case .float16:
      let bits = BigInt(unsignedFrom: storage, storedIn: layouts.abi.byteOrder)
      self = .f16(UInt16(truncatingIfNeeded: bits))

    case .float32:
      let bits = BigInt(unsignedFrom: storage, storedIn: layouts.abi.byteOrder)
      self = .f32(UInt32(truncatingIfNeeded: bits))

    case .float64:
      let bits = BigInt(unsignedFrom: storage, storedIn: layouts.abi.byteOrder)
      self = .f64(UInt64(truncatingIfNeeded: bits))

    default:
      unimplemented("pointers are not supported yet.")
    }
  }
}

extension BuiltinValue {

  /// Returns the memory representation of `self` as laid out by `typeLayouts`.
  public func bytes(
    laidOutUsing typeLayouts: inout LayoutComputer
  ) -> [UInt8] {
    var bytes =
      switch self {
      case .i1(let v): withUnsafeBytes(of: v) { Array($0) }
      case .i8(let v): withUnsafeBytes(of: v) { Array($0) }
      case .i16(let v): withUnsafeBytes(of: v) { Array($0) }
      case .i32(let v): withUnsafeBytes(of: v) { Array($0) }
      case .i64(let v): withUnsafeBytes(of: v) { Array($0) }
      case .i128(let v): withUnsafeBytes(of: v) { Array($0) }
      case .f16(let v): withUnsafeBytes(of: v) { Array($0) }
      case .f32(let v): withUnsafeBytes(of: v) { Array($0) }
      case .f64(let v): withUnsafeBytes(of: v) { Array($0) }
      }

    if typeLayouts.abi.byteOrder != .host { bytes.reverse() }
    return bytes
  }

}


extension BuiltinValue {

  /// Returns the wrapping product of two values of the same machine type.
  func multiplied(by other: Self) -> Self? {
    switch (self, other) {
    case (.i1(let a), .i1(let b)):
      .i1(a && b)
    case (.i8(let a), .i8(let b)):
      .i8(a &* b)
    case (.i16(let a), .i16(let b)):
      .i16(a &* b)
    case (.i32(let a), .i32(let b)):
      .i32(a &* b)
    case (.i64(let a), .i64(let b)):
      .i64(a &* b)
    case (.i128(let a), .i128(let b)):
      .i128(a &* b)

    case (.f16(let a), .f16(let b)):
      .f16((Float16(bitPattern: a) * Float16(bitPattern: b)).bitPattern)
    case (.f32(let a), .f32(let b)):
      .f32((Float(bitPattern: a) * Float(bitPattern: b)).bitPattern)
    case (.f64(let a), .f64(let b)):
      .f64((Double(bitPattern: a) * Double(bitPattern: b)).bitPattern)

    default:
      nil
    }
  }

  /// Returns the wrapping sum of two values of the same machine type.
  func adding(_ other: Self) -> Self? {
    switch (self, other) {
    case (.i1(let a), .i1(let b)):
      .i1(a != b)
    case (.i8(let a), .i8(let b)):
      .i8(a &+ b)
    case (.i16(let a), .i16(let b)):
      .i16(a &+ b)
    case (.i32(let a), .i32(let b)):
      .i32(a &+ b)
    case (.i64(let a), .i64(let b)):
      .i64(a &+ b)
    case (.i128(let a), .i128(let b)):
      .i128(a &+ b)

    case (.f16(let a), .f16(let b)):
      .f16((Float16(bitPattern: a) + Float16(bitPattern: b)).bitPattern)
    case (.f32(let a), .f32(let b)):
      .f32((Float(bitPattern: a) + Float(bitPattern: b)).bitPattern)
    case (.f64(let a), .f64(let b)):
      .f64((Double(bitPattern: a) + Double(bitPattern: b)).bitPattern)

    default:
      nil
    }
  }
}

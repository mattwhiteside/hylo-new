/// The statically known shape of a column-major matrix product.
///
/// Dimensions belong to the program being compiled, not to the Swift compiler's own
/// generic environment. LLVM requires the dimensions to be constants in the emitted IR.
/// Each column is an aggregate of homogeneous numeric machine values in logical field order.
public struct MatrixProductShape: Hashable, Sendable {

  public let rows: Int
  public let inner: Int
  public let columns: Int
  public let element: MachineType.ID

  public var leftCount: Int { rows * inner }
  public var rightCount: Int { inner * columns }
  public var resultCount: Int { rows * columns }

  /// A reason that a matrix product cannot be lowered.
  public struct Invalid: Error, CustomStringConvertible, Sendable {
    public let description: String

    fileprivate init(_ message: String) {
      self.description = message
    }
  }

  fileprivate init(rows: Int, inner: Int, columns: Int, element: MachineType.ID) {
    self.rows = rows
    self.inner = inner
    self.columns = columns
    self.element = element
  }

}

extension Program {

  /// Computes and validates the shape of a matrix builtin using concrete Hylo types.
  ///
  /// A matrix's immediate stored properties are its columns; a vector's scalar leaves
  /// are its components. Nested wrappers (including standard-library numeric wrappers)
  /// do not contribute extra dimensions. Logical field order, not physical layout, defines
  /// the ordering of the elements.
  public mutating func matrixProductShape(
    applying operation: BuiltinFunction,
    to lhs: AnyTypeIdentity, and rhs: AnyTypeIdentity, returning output: AnyTypeIdentity,
    visibleFrom module: Module.ID
  ) throws -> MatrixProductShape {
    let left = types.dealiased(lhs)
    let right = types.dealiased(rhs)
    let result = types.dealiased(output)
    guard [left, right, result].allSatisfy({
      !$0[.hasGenericParameter] && !$0[.hasVariable]
    }) else {
      throw MatrixProductShape.Invalid(
        "matrix multiplication requires concrete operand and result types")
    }

    let a = try matrixColumns(of: left, visibleFrom: module)
    let b: (rows: Int, columns: Int, element: MachineType.ID)
    let c: (rows: Int, columns: Int, element: MachineType.ID)

    if operation == .matrixProduct {
      b = try matrixColumns(of: right, visibleFrom: module)
      c = try matrixColumns(of: result, visibleFrom: module)
    } else {
      assert(operation == .matrixMultiply || operation == .matrixMultiplyAs)
      let v = try numericElements(of: right, visibleFrom: module)
      let w = try numericElements(of: result, visibleFrom: module)
      b = (v.count, 1, v.element)
      c = (w.count, 1, w.element)
    }

    guard (a.element == b.element) && (a.element == c.element) else {
      throw MatrixProductShape.Invalid(
        "matrix multiplication requires matching machine element types")
    }
    guard a.columns == b.rows else {
      throw MatrixProductShape.Invalid(
        "matrix multiplication inner dimensions do not match (\(a.columns) and \(b.rows))")
    }
    guard (c.rows == a.rows) && (c.columns == b.columns) else {
      throw MatrixProductShape.Invalid(
        "matrix multiplication result has shape \(c.rows)x\(c.columns); expected \(a.rows)x\(b.columns)")
    }

    // The LLVM matrix intrinsic takes positive i32 dimensions. Also bound element counts
    // before calculating vector types, rather than allowing overflow or truncation.
    for (rows, columns) in [(a.rows, a.columns), (b.rows, b.columns), (c.rows, c.columns)] {
      let (count, overflow) = rows.multipliedReportingOverflow(by: columns)
      guard !overflow && (count > 0) && (count <= Int(Int32.max)) else {
        throw MatrixProductShape.Invalid("matrix dimensions exceed the supported LLVM vector size")
      }
    }

    return MatrixProductShape(
      rows: a.rows, inner: a.columns, columns: b.columns, element: a.element)
  }

  /// Describes the columns of a matrix, rejecting ragged or empty aggregates.
  private mutating func matrixColumns(
    of type: AnyTypeIdentity, visibleFrom module: Module.ID
  ) throws -> (rows: Int, columns: Int, element: MachineType.ID) {
    guard let columns = fields(of: type, visibleFrom: module), let first = columns.first else {
      throw MatrixProductShape.Invalid("matrix must be a nonempty aggregate of columns")
    }

    let shape = try numericElements(of: first, visibleFrom: module)
    for column in columns.dropFirst() {
      let next = try numericElements(of: column, visibleFrom: module)
      guard (shape.count == next.count) && (shape.element == next.element) else {
        throw MatrixProductShape.Invalid("matrix columns must have equal lengths and element types")
      }
    }
    return (shape.count, columns.count, shape.element)
  }

  /// Describes the homogeneous numeric leaves of a vector or column.
  private mutating func numericElements(
    of type: AnyTypeIdentity, visibleFrom module: Module.ID
  ) throws -> (count: Int, element: MachineType.ID) {
    let t = types.dealiased(type)
    if let m = types.cast(t, to: MachineType.self) {
      // Shape inference depends on the scalar's semantics, not on which SIMD lanes
      // or host-language scalar representations the execution engine supports.
      switch types[m] {
      case .i(let width) where width > 0:
        return (1, m)
      case .word, .float16, .float32, .float64, .float128:
        return (1, m)
      default:
        throw MatrixProductShape.Invalid("matrix elements must be numeric machine types")
      }
    }

    guard let parts = fields(of: t, visibleFrom: module), let first = parts.first else {
      throw MatrixProductShape.Invalid("matrix and vector elements must be nonempty numeric aggregates")
    }

    let head = try numericElements(of: first, visibleFrom: module)
    var count = head.count
    for part in parts.dropFirst() {
      let next = try numericElements(of: part, visibleFrom: module)
      guard next.element == head.element else {
        throw MatrixProductShape.Invalid("matrix and vector elements must have one machine type")
      }
      let (sum, overflow) = count.addingReportingOverflow(next.count)
      guard !overflow && (sum <= Int(Int32.max)) else {
        throw MatrixProductShape.Invalid("matrix dimensions exceed the supported LLVM vector size")
      }
      count = sum
    }
    return (count, head.element)
  }

}

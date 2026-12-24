/// Ground equality for one implicit search. Rigid generic parameters are constants.
/// Only terms mentioned by a fact or query are interned. In particular, T == F<T>
/// never causes us to invent F<F<T>>. No state survives a change of implicit scope.
internal struct CongruenceClosure {

  private typealias Term = AnyTypeIdentity

  /// Applications have a fixed constructor. Equality of results does not imply
  /// equality of arguments. Projections are atoms, including their witness identity.
  private enum Constructor: Hashable {
    case application(Term, [GenericParameter.ID])
    case tuple
    case metatype
  }

  private struct Signature: Hashable {
    let head: Constructor
    let children: [Term]
  }

  /// Ordered proof certificate. A congruence step refers only to child equalities
  /// established by earlier steps. Symmetry and transitivity are paths in this forest.
  internal struct Merge {
    let lhs: AnyTypeIdentity
    let rhs: AnyTypeIdentity
    let reason: Reason

    enum Reason {
      case given(WitnessExpression)
      case congruence([(AnyTypeIdentity, AnyTypeIdentity)])
    }
  }

  private var parent: [Term: Term] = [:]
  private var sizes: [Term: Int] = [:]
  private var compounds: [(Term, Signature)] = []
  private var childCount = 0
  private var dirty = false
  private(set) var certificate: [Merge] = []
  private(set) var queries = 0
  private(set) var proven = 0
  private(set) var lifts = 0
  private(set) var factCount = 0
  internal var termCount: Int { parent.count }

  /// Keep all direct witnesses, including ties. Derived equalities carry no runtime
  /// dictionary and are represented by the typer's built-in equality evidence.
  private var direct: [Term: [Typer.SummonResult]] = [:]

  internal init() {}

  internal mutating func assume(
    _ proof: WitnessExpression, penalty: Int, in types: TypeStore
  ) throws {
    guard let e = types[proof.type] as? EqualityWitness, !proof.hasVariable else {
      throw TabledResolution.Unsupported.openType
    }
    try insert(e.lhs, in: types)
    try insert(e.rhs, in: types)
    direct[proof.type, default: []].append(
      .init(witness: proof, substitutions: .init(), penalties: penalty))
    factCount += 1
    _ = merge(e.lhs, e.rhs, because: .given(proof))
  }

  internal mutating func answers(
    to goal: AnyTypeIdentity, in types: TypeStore
  ) throws -> [Typer.SummonResult] {
    guard let e = types[goal] as? EqualityWitness else {
      throw TabledResolution.Unsupported.nonTrait
    }
    guard try equivalent(e.lhs, e.rhs, in: types) else { return [] }
    if let ds = direct[goal] { return ds }
    let w = WitnessExpression(value: .builtin(.coercion), type: goal)
    return [.init(witness: w, substitutions: .init(), penalties: 0)]
  }

  internal mutating func equivalent(
    _ a: AnyTypeIdentity, _ b: AnyTypeIdentity, in types: TypeStore
  ) throws -> Bool {
    queries += 1
    try insert(a, in: types)
    try insert(b, in: types)
    // Rebuild signatures until a whole pass adds no equation. Each successful
    // merge decreases the number of classes, independently of proof depth.
    while dirty {
      dirty = false
      var seen: [Signature: Int] = [:]
      for i in compounds.indices {
        let (t, shape) = compounds[i]
        let key = Signature(head: shape.head, children: shape.children.map { root($0) })
        if let j = seen[key] {
          let (u, other) = compounds[j]
          if root(t) != root(u) {
            let arguments = Array(zip(shape.children, other.children))
            _ = merge(t, u, because: .congruence(arguments))
            lifts += 1
          }
        } else {
          seen[key] = i
        }
      }
    }
    let yes = root(a) == root(b)
    if yes { proven += 1 }
    return yes
  }

  private func root(_ t: Term) -> Term {
    var r = t
    while let p = parent[r], p != r { r = p }
    return r
  }

  private mutating func merge(_ a: Term, _ b: Term, because why: Merge.Reason) -> Bool {
    var x = root(a)
    var y = root(b)
    guard x != y else { return false }
    if sizes[x]! < sizes[y]! { swap(&x, &y) }
    parent[y] = x
    sizes[x] = sizes[x]! + sizes[y]!
    certificate.append(.init(lhs: a, rhs: b, reason: why))
    dirty = true
    return true
  }

  private mutating func insert(_ term: Term, in types: TypeStore) throws {
    // Use an explicit work list so term nesting doesn't consume the Swift stack.
    var pending = [term]
    while let t = pending.popLast() {
      if parent[t] != nil { continue }
      let shape = try decompose(t, in: types)
      guard parent.count < 4096 else { throw TabledResolution.Unsupported.graphBudget }
      parent[t] = t
      sizes[t] = 1
      if let shape {
        childCount += shape.children.count
        guard childCount <= 16384 else { throw TabledResolution.Unsupported.graphBudget }
        compounds.append((t, shape))
        pending.append(contentsOf: shape.children)
        dirty = true
      }
    }
  }

  private func decompose(_ t: Term, in types: TypeStore) throws -> Signature? {
    guard !t[.hasVariable], !t[.hasError] else { throw TabledResolution.Unsupported.openType }
    guard !t[.hasAliases] else { throw TabledResolution.Unsupported.coercion }
    switch types[t] {
    case let a as TypeApplication:
      return Signature(
        head: .application(a.abstraction, Array(a.arguments.parameters)),
        children: Array(a.arguments.values))
    case let p as Tuple:
      guard p.count <= 4096 else { throw TabledResolution.Unsupported.graphBudget }
      return Signature(head: .tuple, children: Array(p))
    case let m as Metatype:
      return Signature(head: .metatype, children: [m.inhabitant])
    case let a as AssociatedType:
      guard !a.qualification.hasVariable else { throw TabledResolution.Unsupported.openType }
      return nil
    case is GenericParameter, is Struct, is Enum, is MachineType, is Trait:
      return nil
    default:
      // A negative answer for an unsupported constructor would be unsound.
      if t == .never { return nil }
      throw TabledResolution.Unsupported.coercion
    }
  }
}

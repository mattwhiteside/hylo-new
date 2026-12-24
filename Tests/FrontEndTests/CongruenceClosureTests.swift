@testable import FrontEnd
import XCTest

final class CongruenceClosureTests: XCTestCase {

  private func fact(
    _ x: AnyTypeIdentity, _ y: AnyTypeIdentity, in types: inout TypeStore
  ) -> WitnessExpression {
    let equality = types.demand(EqualityWitness(lhs: x, rhs: y))
    return .init(value: .builtin(.coercion), type: equality.erased)
  }

  func testNestedApplicationsAndIncrementalFacts() throws {
    var types = TypeStore()
    let x = types.demand(GenericParameter.nth(1, .proper))
    let y = types.demand(GenericParameter.nth(2, .proper))
    let z = types.demand(GenericParameter.nth(3, .proper))
    let f = types.demand(GenericParameter.nth(4, .arrow(.proper, .proper)))
    let fx = types.demand(TypeApplication(abstraction: f.erased, arguments: [x: x.erased]))
    let fy = types.demand(TypeApplication(abstraction: f.erased, arguments: [x: y.erased]))
    let a = types.demand(FrontEnd.Tuple([fx.erased, fx.erased]))
    let b = types.demand(FrontEnd.Tuple([z.erased, z.erased]))
    let first = fact(fy.erased, z.erased, in: &types)
    let second = fact(x.erased, y.erased, in: &types)
    var cc = CongruenceClosure()
    try cc.assume(first, penalty: 0, in: types)
    XCTAssertFalse(try cc.equivalent(a.erased, b.erased, in: types))
    try cc.assume(second, penalty: 0, in: types)
    XCTAssertTrue(try cc.equivalent(b.erased, a.erased, in: types))
    XCTAssertEqual(cc.lifts, 2)
    XCTAssertEqual(cc.certificate.count, 4)
    XCTAssertTrue(try cc.equivalent(a.erased, b.erased, in: types))
    XCTAssertEqual(cc.certificate.count, 4)
  }

  func testNoInverseCongruenceOrInventedTerms() throws {
    var types = TypeStore()
    let a = types.demand(GenericParameter.nth(1, .proper)).erased
    let b = types.demand(GenericParameter.nth(2, .proper)).erased
    let ma = types.demand(Metatype(inhabitant: a)).erased
    let mb = types.demand(Metatype(inhabitant: b)).erased
    let outer = fact(ma, mb, in: &types)
    let cycle = fact(a, ma, in: &types)
    var cc = CongruenceClosure()
    try cc.assume(outer, penalty: 0, in: types)
    try cc.assume(cycle, penalty: 0, in: types)
    XCTAssertFalse(try cc.equivalent(a, b, in: types))
    XCTAssertTrue(try cc.equivalent(a, mb, in: types))
    XCTAssertEqual(cc.termCount, 4)
    let v = types.fresh().erased
    XCTAssertThrowsError(try cc.equivalent(v, v, in: types))
    XCTAssertThrowsError(try cc.equivalent(.error, .error, in: types))
  }

  func testDirectEvidencePreservesTiesAndDistance() throws {
    var types = TypeStore()
    let a = types.demand(GenericParameter.nth(1, .proper)).erased
    let b = types.demand(GenericParameter.nth(2, .proper)).erased
    let w = fact(a, b, in: &types)
    var cc = CongruenceClosure()
    var table = TabledResolution()
    let facts: [(WitnessExpression.Value, Int)] = [
      (w.value, 1), (.abstract, 1), (.builtin(.voidAlias), 2),
    ]
    for (value, cost) in facts {
      try cc.assume(.init(value: value, type: w.type), penalty: cost, in: types)
    }
    for r in try cc.answers(to: w.type, in: types) {
      try table.add(r, to: 0, requiring: [])
    }
    let answers = try table.solve()
    XCTAssertEqual(answers.count, 2)
    XCTAssertEqual(Set(answers.map { $0.witness.value }), [w.value, .abstract])
    XCTAssertEqual(cc.certificate.count, 1)
    XCTAssertEqual(cc.factCount, 3)
    var unrelated = CongruenceClosure()
    XCTAssertTrue(try unrelated.answers(to: w.type, in: types).isEmpty)
  }

  func testGroundTransportAndMissingEvidence() {
    let bounds = "T == U, Box<U> == V"
    func check(_ constraints: String, _ extra: String = "") -> [String] {
      let source = """
        trait P {}
        struct Box<X> {}
        struct Pair<X, Y> {}
        fun need<W is P>() {}
        fun f<T, U, V where \(constraints)>() {
          \(extra)
          given <where Box<T> == V> => Pair<Box<T>, Box<T>> is P {}
          need<Pair<V, V>>()
        }
        """
      var p = Program(forTesting: true)
      let m = p.demandModule("Ground")
      _ = p[m].addSource(SourceFile(contents: source))
      p.assignScopes(m)
      XCTAssertFalse(p.containsError)
      let counters = ResolutionCounters()
      ResolutionCounters.$active.withValue(counters) {
        p.withTyper(typing: m) { t in
          t.tabledMode = .prefer
          t.useCongruence = true
          t.apply()
        }
      }
      let counts = counters.snapshot().counts
      XCTAssertGreaterThan(counts["attempts", default: 0], 0)
      XCTAssertNil(counts["fallback"])
      XCTAssertNil(counts["nested"])
      return p.diagnostics.map { $0.message }
    }
    XCTAssertTrue(check("T == U").contains { $0.contains("no coercion") })
    XCTAssertEqual(check(bounds), [])
    XCTAssertEqual(check(bounds, "given Pair<Box<T>, Box<T>> is P {}"), [])
    XCTAssertEqual(check("Box<U> == V, T == U"), [])
  }
}

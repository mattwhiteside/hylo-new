@testable import FrontEnd
import XCTest

final class TabledResolutionTests: XCTestCase {

  private func errors(_ source: String, _ mode: TabledResolution.Mode) -> [String] {
    var p = Program(forTesting: true)
    let m = p.demandModule("Search")
    _ = p[m].addSource(SourceFile(contents: source))
    p.assignScopes(m)
    XCTAssertFalse(p.containsError)
    p.withTyper(typing: m) { t in
      t.tabledMode = mode
      t.apply()
    }
    return p.diagnostics.flatMap { d in
      [d.message] + d.notes.map(\.message)
    }.sorted()
  }

  func testCoercionRetryKeepsSharedBindings() {
    func check(_ bounds: String) -> [String] {
      let source = """
        trait P {}
        struct Key {}
        fun need<X is P>() {}
        fun test<T, U, V where \(bounds)>() {
          given <where T == V> => Key is P {}
          need<Key>()
        }
        """
      // Exercise the continuation path even when the environment selects tabled resolution.
      return errors(source, .off)
    }

    // The only fact connects T and U. A proof of T == V cannot reuse a middle
    // variable first as T and later as V.
    let missing = check("T == U")
    XCTAssertTrue(missing.contains { $0.contains("no coercion") }, "\(missing)")
    XCTAssertEqual(check("T == V"), [])
    XCTAssertEqual(check("V == T"), [])
    XCTAssertEqual(check("T == U, U == V"), [])
  }

  func testSharedChain() {
    var rules = "struct Seed {}\ntrait Step0 {}\ngiven Seed is Step0 {}\n"
    for i in 1 ... 12 {
      rules += "trait Step\(i) {}\ngiven <T is Step\(i - 1)> => T is Step\(i) {}\n"
    }
    for bounds in [
      "Seed is Step4, Seed is Step5", "Seed is Step5, Seed is Step4", "Seed is Step12",
    ] {
      let source = rules + "fun need<where \(bounds)>() {}\nfun check() { need() }"
      let baseline = errors(source, .off)
      XCTAssertFalse(baseline.isEmpty)
      XCTAssertEqual(errors(source, .compare), baseline)
      XCTAssertEqual(errors(source, .prefer), [])
    }
  }

  func testCycleNeedsASeed() {
    let rules = """
      trait P {}
      trait Q {}
      struct Seed {}
      given <T is P> => T is Q {}
      given <T is Q> => T is P {}
      fun need<where Seed is Q>() {}
      fun check() { need() }
      """
    XCTAssertTrue(errors(rules, .prefer).contains { $0.contains("no given instance") })
    XCTAssertEqual(errors(rules + "\ngiven Seed is P {}", .prefer), [])
  }

  func testDiamondPreservesTies() {
    let rules = """
      trait Source {}
      trait Left {}
      trait Right {}
      trait Goal {}
      struct Seed {}
      given Seed is Source {}
      given <T is Source> => T is Left {}
      given <T is Source> => T is Right {}
      given <T is Left> => T is Goal {}
      given <T is Right> => T is Goal {}
      fun need<where Seed is Goal>() {}
      fun check() { need() }
      """
    XCTAssertTrue(errors(rules, .prefer).contains { $0.contains("multiple given") })
    XCTAssertEqual(errors(rules + "\ngiven Seed is Goal {}", .prefer), [])
  }

  func testSharedGoalHasIndependentArgumentSlots() throws {
    typealias Value = WitnessExpression.Value
    func term(_ value: Value) -> WitnessExpression { .init(value: value, type: .void) }
    func pair(_ a: Value, _ b: Value) -> Value { .termApplication(term(a), term(b)) }
    func head(_ v: Value, _ cost: Int) -> Typer.SummonResult {
      .init(witness: term(v), substitutions: .init(), penalties: cost)
    }

    var table = TabledResolution()
    try table.add(
      head(pair(.assumed(0), .assumed(1)), 1), to: 0, requiring: [(0, .void), (1, .void)])
    let a = Value.builtin(.voidAlias)
    let b = Value.builtin(.neverAlias)
    try table.add(head(a, 2), to: 1, requiring: [])
    try table.add(head(b, 2), to: 1, requiring: [])
    try table.add(head(.abstract, 3), to: 1, requiring: [])
    let answers = try table.solve()
    XCTAssertEqual(answers.count, 4)
    let expected: Set<Value> = [pair(a, a), pair(a, b), pair(b, a), pair(b, b)]
    XCTAssertEqual(Set(answers.map { $0.witness.value }), expected)
    XCTAssertTrue(answers.allSatisfy { $0.penalties == 5 })
  }

  func testTooManyTiesDoNotProduceAPartialAnswer() throws {
    var table = TabledResolution()
    for _ in 0 ..< 65 {
      let w = WitnessExpression(value: .abstract, type: .void)
      try table.add(.init(witness: w, substitutions: .init(), penalties: 0), to: 0, requiring: [])
    }
    XCTAssertThrowsError(try table.solve()) { e in
      XCTAssertEqual(e as? TabledResolution.Unsupported, .answerBudget)
    }
  }

  func testProfileSeparatesCutoffAndDisagreements() {
    let profile = ResolutionCounters()
    func result(_ value: WitnessExpression.Value, _ penalty: Int) -> Typer.SummonResult {
      .init(witness: .init(value: value, type: .void), substitutions: .init(), penalties: penalty)
    }
    let a = result(.abstract, 0)
    let b = result(.builtin(.voidAlias), 0)
    func observe(_ xs: [Typer.SummonResult], _ ys: [Typer.SummonResult], cutoff: Bool = false) {
      profile.attempt(
        kind: "summon", goals: 6, rules: 7, steps: 12, penalty: 0,
        answers: xs, reason: nil, reference: ys, cutoff: cutoff, nestedBefore: 0, limit: 10,
        location: { "here" }, detail: { "example" })
    }
    observe([a, b], [b, a])
    observe([a], [], cutoff: true)
    observe([a], [])
    observe([a], [b])
    observe([a], [result(.abstract, 1)])
    let s = profile.snapshot()
    for key in ["agree", "cutoffUnique", "changedCount", "changedWitness", "changedPenalty"] {
      XCTAssertEqual(s.counts[key], 1, key)
    }
    XCTAssertEqual(s.maxima["steps"], 12)
    XCTAssertEqual(s.counts["independent"], 5)
  }

  func testProfileCapturesRealSearch() {
    let counters = ResolutionCounters()
    let source = """
      struct Seed {}
      trait First {}
      trait Second {}
      given Seed is First {}
      given <T is First> => T is Second {}
      fun need<where Seed is Second>() {}
      fun test() { need() }
      """
    let diagnostics = ResolutionCounters.$active.withValue(counters) {
      errors(source, .prefer)
    }
    XCTAssertEqual(diagnostics, [])
    let s = counters.snapshot()
    XCTAssertGreaterThanOrEqual(s.maxima["steps"] ?? 0, 3)
    XCTAssertGreaterThan(s.counts["independent"] ?? 0, 0)
    XCTAssertEqual(s.counts["unsupported", default: 0], s.counts["fallback", default: 0])
  }

  func testProfileRecordsContinuationUse() {
    let counters = ResolutionCounters()
    let source = """
      struct Seed {}
      trait First {}
      trait Second {}
      given Seed is First {}
      given <T is First> => T is Second {}
      fun need<where Seed is Second>() {}
      fun test() { need() }
      """
    let diagnostics = ResolutionCounters.$active.withValue(counters) {
      errors(source, .compare)
    }
    XCTAssertEqual(diagnostics, [])
    let s = counters.snapshot()
    XCTAssertGreaterThan(s.counts["reference.resumed"] ?? 0, 0)
    XCTAssertGreaterThanOrEqual(s.maxima["reference.tail"] ?? 0, 2)
    XCTAssertEqual(s.counts["reference"], s.counts["attempts"])
    XCTAssertNil(s.counts["fallback"])
  }

}

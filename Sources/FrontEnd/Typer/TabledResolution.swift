import Foundation
import HeapModule

/// One search in one fixed implicit context. Node zero represents the initial alternatives
/// (e.g. elaborations of a callee). Other nodes are interned, fully determined trait goals.
internal struct TabledResolution {

  internal enum Mode: String {
    case off, compare, prefer

    static let configured = Mode(
      rawValue: ProcessInfo.processInfo.environment["HYLO_TABLED_RESOLUTION"] ?? "") ?? .off
  }

  /// Diagnostic experiment for Tools/probe-coercion-filter.py. Never enabled by default.
  internal enum CoercionProbe: String {
    case observe, retry

    static let configured = CoercionProbe(
      rawValue: ProcessInfo.processInfo.environment["HYLO_COERCION_PROBE"] ?? "")

    func trace(
      _ x: AnyTypeIdentity, _ y: AnyTypeIdentity, allowed: Bool, components: Int,
      pending: Int, trial: Bool, program: Program
    ) {
      let record = [
        "mode": rawValue, "lhs": program.show(x), "rhs": program.show(y),
        "path": trial ? "trial" : "legacy", "components": String(components),
        "pending": String(pending), "decision": allowed ? "pass" : (self == .retry ? "retry" : "prune"),
      ]
      guard let data = try? JSONEncoder().encode(record) else { return }
      var line = Data("HYLO-FILTER ".utf8)
      line.append(data)
      line.append(10)
      try? FileHandle.standardError.write(contentsOf: line)
    }
  }

  /// A failed experiment is never evidence that a given is missing.
  internal enum Unsupported: String, Error {
    case openType, coercion, nonTrait, graphBudget, proofBudget, answerBudget
  }

  /// Count applications in the expanded proof, then lexical distance. Each rule adds one
  /// step, even for a leaf. Consequently every premise is strictly cheaper than its parent.
  private struct Rank: Comparable {
    var steps: Int
    var penalty: Int

    static func < (l: Self, r: Self) -> Bool {
      (l.steps, l.penalty) < (r.steps, r.penalty)
    }
  }

  private struct Entry: Comparable {
    let cost: Rank
    let rule: Int

    static func < (l: Self, r: Self) -> Bool {
      l.cost == r.cost ? l.rule < r.rule : l.cost < r.cost
    }
  }

  private struct Rule {
    let conclusion: Int
    let head: Typer.SummonResult
    let slots: [(placeholder: Int, goal: Int)]
    var remaining: Int
    var cost: Rank
  }

  private struct Node {
    var waiting: [Int] = []
    var minimum: Rank?
    var alternatives: [Int] = []
  }

  private var nodes = [Node()]
  private var index: [AnyTypeIdentity: Int] = [:]
  private var pending: [AnyTypeIdentity] = []
  private var rules: [Rule] = []
  private var ready = Heap<Entry>()
  private var order: [Int] = []

  /// Opt in separately from v10. A trial never shares facts with another scope.
  internal static let useCongruence = ProcessInfo.processInfo.environment["HYLO_CONGRUENCE_CLOSURE"] == "1"
  internal var equality: CongruenceClosure?

  internal init() {}

  /// The work list may grow while a caller is expanding earlier entries.
  internal func goal(_ id: Int) -> AnyTypeIdentity? {
    id > 0 && id <= pending.count ? pending[id - 1] : nil
  }

  internal mutating func add(
    _ head: Typer.SummonResult, to conclusion: Int, requiring inputs: [(Int, AnyTypeIdentity)]
  ) throws {
    guard rules.count < 4096 else { throw Unsupported.graphBudget }
    var slots: [(Int, Int)] = []
    for (placeholder, t) in inputs {
      let id: Int
      if let known = index[t] {
        id = known
      } else {
        // A rule may keep introducing distinct types, e.g. P<T> requires P<Box<T>>.
        guard pending.count < 256 else { throw Unsupported.graphBudget }
        id = nodes.count
        index[t] = id
        pending.append(t)
        nodes.append(Node())
      }
      // Two occurrences of the same premise share a search but each has its own cost
      // and argument position. Register one notification for each occurrence.
      nodes[id].waiting.append(rules.count)
      slots.append((placeholder, id))
    }
    let cost = Rank(steps: 1, penalty: head.penalties)
    if slots.isEmpty { ready.insert(Entry(cost: cost, rule: rules.count)) }
    rules.append(Rule(
      conclusion: conclusion, head: head, slots: slots, remaining: slots.count, cost: cost))
  }

  /// Knuth's minimum derivation algorithm. Rules without premises seed the queue. An
  /// unseeded cycle therefore never becomes ready. Keep all minimum derivations packed.
  internal mutating func solve() throws -> [Typer.SummonResult] {
    while let entry = ready.popMin() {
      if let best = nodes[0].minimum, best < entry.cost { break }
      let g = rules[entry.rule].conclusion
      if let best = nodes[g].minimum {
        if best == entry.cost { nodes[g].alternatives.append(entry.rule) }
        continue
      }
      guard entry.cost.steps <= 16384 else { throw Unsupported.proofBudget }
      nodes[g].minimum = entry.cost
      nodes[g].alternatives.append(entry.rule)
      order.append(g)
      for r in nodes[g].waiting {
        rules[r].remaining -= 1
        rules[r].cost.steps += entry.cost.steps
        rules[r].cost.penalty += entry.cost.penalty
        if rules[r].remaining == 0 {
          ready.insert(Entry(cost: rules[r].cost, rule: r))
        }
      }
    }
    guard nodes[0].minimum != nil else { return [] }
    return try materialize()
  }

  /// Expand only the winning forest. Preserve ties, including choices below the root.
  /// A premise is closed before lookup, so its fresh unification variables are private.
  /// Only the initial candidate's substitutions are visible to the enclosing solver.
  private func materialize() throws -> [Typer.SummonResult] {
    var needed: Set<Int> = [0]
    for g in order.reversed() where needed.contains(g) {
      for r in nodes[g].alternatives {
        for slot in rules[r].slots { needed.insert(slot.goal) }
      }
    }

    var answers = Array(repeating: [Typer.SummonResult](), count: nodes.count)
    var budget = 65536
    for g in order where needed.contains(g) {
      for r in nodes[g].alternatives {
        let rule = rules[r]
        var terms = [rule.head.witness]
        for (i, child) in rule.slots {
          let choices = answers[child]
          guard terms.count * choices.count <= 64 else { throw Unsupported.answerBudget }
          budget -= terms.count * choices.count * rule.cost.steps
          guard budget >= 0 else { throw Unsupported.proofBudget }
          terms = terms.flatMap { w in
            choices.map { w.substituting(assumed: i, with: $0.witness.value) }
          }
        }
        guard answers[g].count + terms.count <= 64 else { throw Unsupported.answerBudget }
        for w in terms {
          answers[g].append(.init(
            witness: w, substitutions: rule.head.substitutions, penalties: rule.cost.penalty))
        }
      }
    }
    return answers[0]
  }

  private static let filter = ProcessInfo.processInfo.environment["HYLO_TABLED_TRACE"]

  /// Compare multisets of actual witness terms, including lexical penalties. Fresh variable
  /// identifiers from internal rule instantiations have no meaning outside their own search.
  internal static func sameAnswers(
    _ answers: [Typer.SummonResult], _ reference: [Typer.SummonResult],
    includingPenalties: Bool = true
  ) -> Bool {
    guard answers.count == reference.count else { return false }
    var rest = reference
    for a in answers {
      guard let i = rest.firstIndex(where: {
        $0.witness == a.witness && (!includingPenalties || $0.penalties == a.penalties)
      }) else { return false }
      rest.remove(at: i)
    }
    return true
  }

  internal var goalCount: Int { pending.count }
  internal var ruleCount: Int { rules.count }
  internal var winningSteps: Int? { nodes[0].minimum?.steps }
  internal var winningPenalty: Int? { nodes[0].minimum?.penalty }

  internal func trace(
    _ answers: [Typer.SummonResult]?, reason: String?, reference: [Typer.SummonResult]?,
    mode: Mode, rounds: Int, cutoff: Bool, callee: String, module: String, program: Program
  ) {
    guard let filter = Self.filter, filter == "*" || filter == callee else { return }
    var row = [
      "module": module, "callee": callee, "goals": String(pending.count),
      "rules": String(rules.count), "settled": String(order.count),
      "mode": mode.rawValue, "result": reason ?? "resolved",
    ]
    if let cc = equality {
      row["ccQueries"] = String(cc.queries)
      row["ccProven"] = String(cc.proven)
      row["ccFacts"] = String(cc.factCount)
      row["ccLifts"] = String(cc.lifts)
      row["ccTerms"] = String(cc.termCount)
      row["ccMerges"] = String(cc.certificate.count)
    }
    if let reference {
      row["legacy"] = String(reference.count)
      row["rounds"] = String(rounds)
      row["cutoff"] = cutoff ? "yes" : "no"
    }
    if let answers {
      row["count"] = String(answers.count)
      if let best = nodes[0].minimum {
        row["steps"] = String(best.steps)
        row["penalty"] = String(best.penalty)
        if best.steps <= 64 {
          for (i, a) in answers.prefix(4).enumerated() {
            row["witness\(i)"] = program.show(a.witness)
          }
        }
      }
      if let reference {
        row["comparison"] = Self.sameAnswers(answers, reference) ? "same" : "different"
      }
    }
    guard let data = try? JSONEncoder().encode(row) else { return }
    var line = Data("HYLO-TABLED ".utf8)
    line.append(data)
    line.append(10)
    try? FileHandle.standardError.write(contentsOf: line)
  }

}

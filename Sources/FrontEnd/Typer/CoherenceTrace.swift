import Foundation
import OrderedCollections

extension Program {

  /// Detect differences between implicit evidence paths, without changing resolution.
  internal func traceCoherenceObligations(in m: Module.ID) {
    guard
      ProcessInfo.processInfo.environment["HYLO_TRACE_COHERENCE"] == "1",
      !self[m].containsError, !self[m].isStandardLibrary
    else { return }
    // Type substitution may intern types. Keep those writes local to this experiment.
    var analysis = CoherenceTrace(program: self, module: m)
    analysis.run()
  }

}

/// Compare evidence recipes, never method bodies, addresses or printed names.
private struct CoherenceTrace {

  typealias FunctionID = FunctionDeclaration.ID
  typealias GivenID = ConformanceDeclaration.ID

  indirect enum Term: Equatable {
    case parameter(DeclarationIdentity)
    case constructor(GivenID, TypeArguments, [Term])
    case projection(GivenID, Term)
  }

  struct Environment {
    var types = TypeArguments()
    var values: [DeclarationIdentity: Term] = [:]
  }

  struct Edge {
    let call: Call.ID
    let caller: FunctionID
    let target: FunctionID
    let types: TypeArguments
    let arguments: [WitnessExpression]
  }

  var program: Program
  let module: Module.ID
  var incoming: [FunctionID: [Edge]] = [:]
  var remaining = 10000

  mutating func run() {
    // Read only committed call edges. Imported bodies come from the loaded module archives.
    var edges: [Edge] = []
    for m in program.modules.values where !m.isStandardLibrary {
      for n in m.syntax {
        guard let c = program.cast(n, to: Call.self), let e = edge(c) else { continue }
        edges.append(e)
        incoming[e.target, default: []].append(e)
      }
    }

    for e in edges {
      for (i, d) in e.arguments.enumerated() {
        guard let model = program.types.seenAsTraitApplication(d.type),
          model.arguments.count == 1, let subject = model.arguments.values.first
        else { continue }
        for r in program.requirements(of: model.concept).conformances {
          guard program[r].introducer.text == "refines",
            let t = program.type(maybeAssignedTo: r),
            let base = program.types.seenAsTraitApplication(program.types.head(t)),
            base.arguments.count == 1
          else { continue }
          for (j, b) in e.arguments.enumerated() where j != i {
            guard let other = program.types.seenAsTraitApplication(b.type),
              other.concept == base.concept, other.arguments.count == 1,
              other.arguments.values.first == subject
            else { continue }
            let info = [
              "trait": program.show(model.concept), "base": program.show(base.concept),
              "origin": name(e.caller), "target": name(e.target),
              "originModule": program[e.call.module].name,
              "originLine": String(program[e.call].site.start.lineAndOffset.line + 1),
              "derivedIndex": String(i), "baseIndex": String(j),
            ]
            let receiver = decode(d)
            let selected = decode(b)
            check(receiver.map { .projection(r, $0) }, selected, at: e, info, path: [])
          }
        }
      }
    }
    if remaining == 0 { emit(["result": "limit", "reason": "analysis-budget"]) }
  }

  /// Only ordinary direct functions with a known correspondence to their formal slots.
  func edge(_ c: Call.ID) -> Edge? {
    guard let s = program.cast(program[c].callee, to: SyntheticExpression.self) else { return nil }
    let (f, ts, xs) = split(program[s].value)
    guard !xs.isEmpty,
      case .identity(let e) = f.value, let n = program.cast(e, to: NameExpression.self),
      case .direct(let d)? = program[c.module].declaration(referredToBy: n),
      let target = program.cast(d, to: FunctionDeclaration.self),
      program.parent(containing: target).node == nil
    else { return nil }
    for scope in program.scopes(from: program.parent(containing: c)) {
      if let caller = program.flatCast(scope.node, to: FunctionDeclaration.self) {
        guard program.parent(containing: caller).node == nil else { return nil }
        return Edge(call: c, caller: caller, target: target, types: ts, arguments: xs)
      }
    }
    return nil
  }

  /// Preserve declaration order in the curried argument list.
  func split(_ w: WitnessExpression) -> (WitnessExpression, TypeArguments, [WitnessExpression]) {
    var head = w
    var ts = TypeArguments()
    var xs: [WitnessExpression] = []
    while case .termApplication(let f, let x) = head.value {
      xs.append(x)
      head = f
    }
    if case .typeApplication(let f, let a) = head.value {
      ts = a
      head = f
    }
    if case .nested(let f) = head.value { head = f }
    return (head, ts, Array(xs.reversed()))
  }

  func decode(_ w: WitnessExpression) -> Term? {
    let (f, ts, xs) = split(w)
    guard !w.hasVariable, case .reference(let d) = f.value else { return nil }
    if program.tag(of: d) == VariableDeclaration.self && xs.isEmpty && ts.isEmpty {
      return .parameter(d)
    }
    guard let c = program.cast(d, to: ConformanceDeclaration.self) else { return nil }
    if program.traitRequiring(c) != nil {
      guard program[c].introducer.text == "refines", xs.count == 1,
        let receiver = decode(xs[0]) else { return nil }
      return .projection(c, receiver)
    }
    let ps = program[c].contextParameters
    guard program.parent(containing: c).node == nil,
      ps.usings.count == xs.count, ps.types.count == ts.count
    else { return nil }
    let inputs = xs.compactMap { decode($0) }
    guard inputs.count == xs.count else { return nil }
    return .constructor(c, ts, inputs)
  }

  /// Witness references point to the bound variable, not its BindingDeclaration.
  func environment(_ ps: ContextParameters, _ ts: TypeArguments, _ xs: [Term]) -> Environment? {
    guard ps.usings.count == xs.count, ps.types.count == ts.count else { return nil }
    var env = Environment(types: ts)
    for (p, x) in zip(ps.usings, xs) {
      guard let b = program.cast(p, to: BindingDeclaration.self),
        let v = program.cast(program[program[b].pattern].pattern, to: VariableDeclaration.self)
      else { return nil }
      env.values[DeclarationIdentity(v)] = x
    }
    return env
  }

  /// Substitute simultaneous arguments, then reduce projections using the defining table.
  /// A receiver parameter stays symbolic. Never summon a fresh witness in the client's scope.
  mutating func reduce(_ t: Term, in env: Environment, fuel: inout Int) -> Term? {
    guard fuel > 0 else { return nil }
    fuel -= 1
    switch t {
    case .parameter(let p):
      return env.values[p] ?? t

    case .constructor(let c, let ts, let xs):
      var inputs: [Term] = []
      for x in xs {
        guard let a = reduce(x, in: env, fuel: &fuel) else { return nil }
        inputs.append(a)
      }
      let arguments = ts.mapValues { program.types.substitute(env.types, in: $0) }
      return .constructor(c, arguments, inputs)

    case .projection(let r, let receiver):
      guard let x = reduce(receiver, in: env, fuel: &fuel) else { return nil }
      guard case .constructor(let d, let ts, let xs) = x else { return .projection(r, x) }
      guard let table = program[d.module].implementations(definedBy: d),
        program.traitRequiring(r) == program.types[table.concept].declaration,
        let entry = table.conformance(implementing: r), let body = decode(entry),
        let bindings = environment(program[d].contextParameters, ts, xs)
      else { return nil }
      return reduce(body, in: bindings, fuel: &fuel)
    }
  }

  /// Push a still-open comparison out one call at a time. The same generic body can have
  /// both coherent and conflicting clients. Never cache an answer by function alone.
  mutating func check(
    _ lhs: Term?, _ rhs: Term?, at edge: Edge, _ info: [String: String], path: [FunctionID]
  ) {
    guard remaining > 0 else { return }
    remaining -= 1
    var row = info
    row["module"] = program[edge.call.module].name
    row["caller"] = name(edge.caller)
    row["line"] = String(program[edge.call].site.start.lineAndOffset.line + 1)
    row["file"] = program[edge.call].site.source.baseName
    row["path"] = ([edge.caller] + path).map { name($0) }.joined(separator: " -> ")
    row["depth"] = String(path.count)
    let local = edge.call.module == module
    if path.contains(edge.caller) || path.count >= 12 {
      row["result"] = "unknown"
      row["reason"] = path.contains(edge.caller) ? "recursive" : "depth-limit"
      if local { emit(row) }
      return
    }

    var fuel = 256
    var env = Environment()
    if !path.isEmpty {
      // Reduce actual arguments in the caller before substituting them simultaneously.
      var xs: [Term] = []
      for w in edge.arguments {
        guard let t = decode(w), let x = reduce(t, in: env, fuel: &fuel) else { break }
        xs.append(x)
      }
      guard xs.count == edge.arguments.count,
        let bindings = environment(program[edge.target].contextParameters, edge.types, xs)
      else {
        row["result"] = "unknown"
        row["reason"] = "unsupported-binding"
        if local { emit(row) }
        return
      }
      env = bindings
    }

    guard let lhs = lhs, let rhs = rhs,
      let a = reduce(lhs, in: env, fuel: &fuel), let b = reduce(rhs, in: env, fuel: &fuel)
    else {
      row["result"] = "unknown"
      row["reason"] = fuel == 0 ? "reduction-limit" : "unsupported-term"
      if local { emit(row) }
      return
    }
    let result: String
    if a == b {
      result = "same"
      row["reason"] = "identical-term"
    } else if case .constructor(let x, _, _) = a, case .constructor(let y, _, _) = b, x != y {
      result = "distinct"
      row["reason"] = "different-declarations"
    } else {
      result = "unknown"
      row["reason"] = "open-comparison"
    }
    if local {
      row["result"] = result
      row["projected"] = describe(a)
      row["selected"] = describe(b)
      emit(row)
    }
    if result == "unknown" {
      let parents = incoming[edge.caller] ?? []
      for parent in parents {
        if remaining == 0 { break }
        check(a, b, at: parent, info, path: [edge.caller] + path)
      }
    }
  }

  func name(_ d: FunctionID) -> String { program[d].identifier.value.description }

  func describe(_ t: Term) -> String {
    switch t {
    case .parameter(let d):
      return "param(\(program[d.module].name)/\(d.file.offset)/\(d.offset))"
    case .constructor(let d, let ts, let xs):
      let label = program[d.module].name + "." + program.nameOrTag(of: DeclarationIdentity(d))
      let args = ts.isEmpty ? "" : "<" + program.show(ts.values) + ">"
      return label + args + "(" + xs.map { describe($0) }.joined(separator: ",") + ")"
    case .projection(let r, let x):
      return "project(\(describe(x)),\(program.nameOrTag(of: DeclarationIdentity(r))))"
    }
  }

  func emit(_ row: [String: String]) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(row) else { return }
    var line = Data("HYLO-COHERENCE ".utf8)
    line.append(data)
    line.append(10)
    try? FileHandle.standardError.write(contentsOf: line)
  }

}

extension Program {

  /// Observe all minimum-cost elaborations before the solver requires a unique answer.
  /// These may be speculative. Only the post-typing pass reports committed witnesses.
  internal func traceCoercionChoices(_ choices: [Typer.SummonResult], at e: ExpressionIdentity) {
    guard Self.traceCoercions, !self[e.module].isStandardLibrary,
      let n = cast(e, to: NameExpression.self)
    else { return }
    let site = self[n].site
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    var row = [
      "module": self[e.module].name,
      "line": String(site.start.lineAndOffset.line + 1),
      "name": self[n].name.value.identifier,
      "count": String(choices.count),
    ]
    for (i, choice) in choices.enumerated() {
      row["penalty\(i)"] = String(choice.penalties)
      row["candidate\(i)"] = show(choice.witness)
    }
    guard let data = try? encoder.encode(row) else { return }
    var line = Data("HYLO-CHOICES ".utf8)
    line.append(data)
    line.append(10)
    try? FileHandle.standardError.write(contentsOf: line)
  }

  private static let traceCoercions = ProcessInfo.processInfo.environment["HYLO_TRACE_COERCIONS"] == "1"

}

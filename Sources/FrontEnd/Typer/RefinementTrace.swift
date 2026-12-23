import Foundation
import OrderedCollections

extension Program {

  /// Inspect committed callee elaborations after all of this module's tables have been built.
  /// Never call the resolver again. In particular, the caller may shadow a producer's given.
  internal func traceRefinementWitnesses(in m: Module.ID) {
    guard
      ProcessInfo.processInfo.environment["HYLO_TRACE_WITNESSES"] == "1",
      !self[m].containsError, !self[m].isStandardLibrary
    else { return }

    for n in self[m].syntax {
      guard
        let call = cast(n, to: Call.self),
        let callee = cast(self[call].callee, to: SyntheticExpression.self)
      else { continue }

      var root = self[callee].value
      var arguments: [WitnessExpression] = []
      while case .termApplication(let f, let x) = root.value {
        arguments.append(x)
        root = f
      }
      guard !arguments.isEmpty else { continue }
      arguments.reverse()
      while case .typeApplication(let f, _) = root.value { root = f }
      guard
        case .identity(let e) = root.value,
        let name = cast(e, to: NameExpression.self)
      else { continue }

      var caller = ""
      for scope in scopes(from: parent(containing: call)) {
        if let f = flatCast(scope.node, to: FunctionDeclaration.self) {
          caller = self[f].identifier.value.description
          break
        }
      }
      let site = self[callee].site
      var context = [
        "module": self[m].name, "caller": caller, "callee": self[name].name.value.identifier,
        "file": site.source.baseName, "line": String(site.start.lineAndOffset.line + 1),
      ]
      if case .direct(let d)? = self[m].declaration(referredToBy: name) {
        context["targetModule"] = self[d.module].name
      }

      // Limit the experiment to direct unary refinements with the same subject.
      for (i, derived) in arguments.enumerated() {
        guard
          let model = types.seenAsTraitApplication(derived.type),
          model.arguments.count == 1, let subject = model.arguments.values.first
        else { continue }
        for r in requirements(of: model.concept).conformances {
          guard
            self[r].introducer.text == "refines",
            let t = self[r.module].type(assignedTo: r),
            let base = types.seenAsTraitApplication(types.head(t)), base.arguments.count == 1
          else { continue }

          var record = context
          record["trait"] = show(model.concept)
          record["base"] = show(base.concept)
          record["subject"] = show(subject)
          record["derivedIndex"] = String(i)
          record["derived"] = traceTerm(derived)
          record["requirement"] = traceID(.init(r))

          // Substituting into a conditional table needs more than a declaration comparison.
          var projected: WitnessExpression?
          if let d = traceConstant(derived),
            let table = self[d.module].implementations(definedBy: d),
            table.concept == model.concept, table.arguments == model.arguments
          {
            projected = table.conformance(implementing: r)
            record["tableModule"] = self[d.module].name
          }
          if let p = projected { record["projected"] = traceTerm(p) }

          var found = false
          for (j, selected) in arguments.enumerated() where j != i {
            guard
              let other = types.seenAsTraitApplication(selected.type),
              other.concept == base.concept, other.arguments.count == 1,
              other.arguments.values.first == subject
            else { continue }
            found = true
            var pair = record
            pair["baseIndex"] = String(j)
            pair["selected"] = traceTerm(selected)
            if let p = projected, p.type == selected.type,
              let a = traceConstant(p), let b = traceConstant(selected)
            {
              pair["result"] = (a == b) ? "same" : "distinct"
              pair["proof"] = "table"
            } else if isTraceProjection(selected, of: derived, through: r) {
              pair["result"] = "same"
              pair["proof"] = "projection"
            } else {
              pair["result"] = "unknown"
              pair["proof"] = "unresolved"
              if projected != nil {
                pair["reason"] = "nonconstant-base-or-type-mismatch"
              } else if record["tableModule"] != nil {
                pair["reason"] = "missing-refinement-entry"
              } else if traceConstant(derived) != nil {
                pair["reason"] = "missing-or-mismatched-table"
              } else {
                pair["reason"] = "opaque-or-applied-receiver"
              }
            }
            writeRefinementTrace(pair)
          }
          if !found {
            record["result"] = "absent"
            record["proof"] = "no-base-argument"
            writeRefinementTrace(record)
          }
        }
      }
    }
  }

  /// A direct, closed conformance with no type arguments or captured witness arguments.
  private func traceConstant(_ w: WitnessExpression) -> ConformanceDeclaration.ID? {
    guard
      !w.hasVariable, !w.type[.hasGenericParameter],
      case .reference(let d) = w.value,
      let c = cast(d, to: ConformanceDeclaration.self),
      self[c].contextParameters.isEmpty, traitRequiring(c) == nil,
      self[c.module].type(assignedTo: c) == w.type
    else { return nil }
    return c
  }

  /// In a generic body, projecting this very requirement from this same parameter is
  /// conclusive even when we cannot know which concrete conformance will be supplied.
  private func isTraceProjection(
    _ w: WitnessExpression, of receiver: WitnessExpression, through r: ConformanceDeclaration.ID
  ) -> Bool {
    guard
      case .termApplication(let f, let x) = w.value,
      case .reference(let d) = receiver.value,
      case .reference(let a) = x.value, d == a, x.type == receiver.type
    else { return false }
    var head = f
    while case .typeApplication(let g, _) = head.value { head = g }
    if case .nested(let g) = head.value { head = g }
    guard case .reference(let member) = head.value else { return false }
    return member.erased == r.erased
  }

  // These labels are for display only. Compare identities in the current Program.
  private func traceID(_ d: DeclarationIdentity) -> String {
    let prefix = "\(self[d.module].name)/\(d.file.offset)/\(d.offset)"
    return prefix + "/" + nameOrTag(of: d)
  }

  private func traceTerm(_ w: WitnessExpression) -> String {
    switch w.value {
    case .reference(let d): return traceID(d)
    case .nested(let f): return "nested(" + traceTerm(f) + ")"
    case .typeApplication(let f, let a): return traceTerm(f) + "<" + show(a.values) + ">"
    case .termApplication(let f, let x): return traceTerm(f) + "(" + traceTerm(x) + ")"
    default: return show(w)
    }
  }

  private func writeRefinementTrace(_ fields: [String: String]) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    guard let bytes = try? encoder.encode(fields) else { return }
    var line = Data("HYLO-WITNESS ".utf8)
    line.append(bytes)
    line.append(10)
    try? FileHandle.standardError.write(contentsOf: line)
  }

}

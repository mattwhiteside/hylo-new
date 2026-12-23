import OrderedCollections

extension Program {

  /// Diagnoses cycles among the witness tables that must be built before a constructor can yield.
  ///
  /// A conditional given's parameters are supplied by its caller. Only the witnesses selected for
  /// associated conformances are evaluated eagerly in the constructor. Method bodies may recurse.
  internal func witnessConstructionErrors(in module: Module.ID) -> [Diagnostic] {
    typealias ID = ConformanceDeclaration.ID
    enum Step {
      case enter(ConformanceDeclaration.ID)
      case evaluate(WitnessExpression)
      case leave
    }

    var errors: [Diagnostic] = []
    var finished: Set<ID> = []
    var path: [ID] = []
    var active: [ID: Int] = [:]
    var work: [Step] = []

    // Visit all resolved tables, including local and adjunct conformances, in a stable order.
    for file in self[module].sources.values.reversed() {
      for offset in file.witnessTables.keys.sorted(by: >) {
        let d = ID(uncheckedFrom: .init(file: file.identity, offset: offset))
        work.append(.enter(d))
      }
    }

    while let step = work.popLast() {
      switch step {
      case .enter(let d):
        if let i = active[d] {
          errors.append(cyclicConformanceConstruction(path[i...]))
          continue
        }
        // A trait requirement projects an entry from the enclosing witness.
        guard !finished.contains(d), !isRequirement(d),
          let table = self[module].implementations(definedBy: d)
        else { continue }

        active[d] = path.count
        path.append(d)
        work.append(.leave)
        for r in requirements(of: table.concept).conformances.reversed() {
          if let w = table.conformance(implementing: r) { work.append(.evaluate(w)) }
        }

      case .evaluate(let w):
        switch w.value {
        case .reference(let r):
          // Imported constructors cannot depend on declarations in the importing module.
          if r.module == module, let d = cast(r, to: ConformanceDeclaration.self) {
            work.append(.enter(d))
          }
        case .termApplication(let f, let a):
          // Even if f has no requirements of its own, its argument must be constructed.
          work.append(.evaluate(f))
          work.append(.evaluate(a))
        case .typeApplication(let f, _), .nested(let f):
          work.append(.evaluate(f))
        case .abstract, .assumed, .builtin, .identity:
          break
        }

      case .leave:
        let d = path.removeLast()
        active[d] = nil
        finished.insert(d)
      }
    }
    return errors
  }

  /// Returns a diagnostic for a path whose last constructor requires the first.
  private func cyclicConformanceConstruction(
    _ cycle: ArraySlice<ConformanceDeclaration.ID>
  ) -> Diagnostic {
    let first = cycle[cycle.startIndex]
    let notes = cycle.indices.dropFirst().map { i in
      let next = (i + 1 == cycle.endIndex) ? first : cycle[i + 1]
      let message = format("constructing '%T' requires '%T'", [
        type(assignedTo: cycle[i]), type(assignedTo: next),
      ])
      return Diagnostic(.note, message, at: spanForDiagnostic(about: cycle[i]))
    }
    return .init(
      .error, format("cyclic conformance construction for '%T'", [type(assignedTo: first)]),
      at: spanForDiagnostic(about: first), notes: notes)
  }

}

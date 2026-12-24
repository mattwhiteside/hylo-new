import Foundation
import OrderedCollections

/// A driver phase with optional profiling. One file per phase avoids sharing counters
/// across concurrent compiler tests. Timing-only runs never install search counters.
package struct ResolutionPhase {
  private static let directory = ProcessInfo.processInfo.environment["HYLO_RESOLUTION_PROFILE"]
  private static let timingOnly = ProcessInfo.processInfo.environment["HYLO_RESOLUTION_TIME_ONLY"] == "1"

  private let phase: String
  private let name: String
  private let sources: [String]
  private let standardLibrary: Bool

  package init(_ phase: String, of module: Module) {
    self.phase = phase
    self.name = module.name
    self.standardLibrary = module.isStandardLibrary
    self.sources = Self.directory == nil ? [] : module.sources.keys.map { $0.description }.sorted()
  }

  package func measure(_ body: () throws -> Void) rethrows -> Duration {
    let clock = ContinuousClock()
    guard let directory = Self.directory else { return try clock.measure(body) }
    let counters = Self.timingOnly ? nil : ResolutionCounters()
    let elapsed = try ResolutionCounters.$active.withValue(counters) {
      try clock.measure(body)
    }
    let parts = elapsed.components
    let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1.0e18
    let record = Record(
      phase: phase, module: name, standardLibrary: standardLibrary, sources: sources,
      mode: TabledResolution.Mode.configured.rawValue, seconds: seconds,
      stats: counters?.snapshot())
    let url = URL(fileURLWithPath: directory, isDirectory: true)
      .appendingPathComponent(UUID().uuidString + ".json")
    do {
      try JSONEncoder().encode(record).write(to: url, options: .atomic)
    } catch {
      let message = "HYLO-PROFILE-ERROR \(url.path) \(error)\n"
      try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
    }
    return elapsed
  }

  private struct Record: Encodable {
    let phase: String
    let module: String
    let standardLibrary: Bool
    let sources: [String]
    let mode: String
    let seconds: Double
    let stats: ResolutionCounters.Snapshot?
  }
}

/// A search here means an invocation of takeSummonResults, including speculative
/// branches. Direct cache hits and structural fast paths do not invoke that method.
/// All access to the snapshot is serialized, including in inherited task contexts.
internal final class ResolutionCounters: @unchecked Sendable {
  @TaskLocal static var active: ResolutionCounters?
  static let includeStandardLibrary = ProcessInfo.processInfo.environment["HYLO_TABLED_STDLIB"] == "1"

  struct Snapshot: Encodable {
    var counts: [String: Int] = [:]
    var maxima: [String: Int] = [:]
    var examples: [String: [String]] = [:]

    mutating func count(_ key: String, by n: Int = 1) {
      counts[key, default: 0] += n
    }

    mutating func peak(_ key: String, _ value: Int, _ location: () -> String) {
      if value > (maxima[key] ?? -1) {
        maxima[key] = value
        examples["max." + key] = [location()]
      }
    }

    mutating func sample(_ key: String, _ detail: () -> String) {
      guard examples[key, default: []].count < 3 else { return }
      let text = detail()
      if !examples[key, default: []].contains(text) {
        examples[key, default: []].append(text)
      }
    }
  }

  private let lock = NSLock()
  private var data = Snapshot()

  func snapshot() -> Snapshot {
    lock.lock()
    defer { lock.unlock() }
    return data
  }

  /// Driver phases execute their search operations synchronously, within one task.
  func nestedCount() -> Int {
    lock.lock()
    defer { lock.unlock() }
    return data.counts["nested", default: 0]
  }

  /// Count legacy work separately. A successful tabled answer may still have triggered
  /// legacy lookups during candidate discovery on the trial typer.
  func legacy(
    _ path: String, rounds: Int, threads: Int, cutoff: Bool, count: Int,
    longestTail: Int, resumed: Bool, at location: () -> String
  ) {
    lock.lock()
    defer { lock.unlock() }
    data.count(path)
    data.count(path + ".threads", by: threads)
    data.peak(path + ".rounds", rounds, location)
    if longestTail > 0 {
      data.count(path + ".withTail")
      data.peak(path + ".tail", longestTail, location)
    }
    if resumed {
      data.count(path + ".resumed")
      data.sample(path + ".resumed", location)
    }
    if cutoff {
      data.count(path + ".cutoff")
      data.sample(path + ".cutoff", location)
    } else {
      data.count(path + (count == 0 ? ".empty" : count == 1 ? ".unique" : ".tie"))
    }
  }

  func attempt(
    kind: String, goals: Int, rules: Int, steps: Int?, penalty: Int?,
    answers: [Typer.SummonResult]?, reason: String?, reference: [Typer.SummonResult]?,
    cutoff: Bool, nestedBefore: Int, limit: Int, location: () -> String, detail: () -> String
  ) {
    lock.lock()
    defer { lock.unlock() }
    data.count("attempts")
    data.count("kind." + kind)
    data.peak("goals", goals, location)
    data.peak("rules", rules, location)
    guard let answers else {
      let key = "unsupported." + (reason ?? "other")
      data.count(key)
      data.count("unsupported")
      data.sample(key, detail)
      return
    }
    data.count("completed")
    if data.counts["nested", default: 0] == nestedBefore {
      data.count("independent")
    } else {
      data.count("assisted")
      data.sample("assisted", location)
    }
    data.count(answers.isEmpty ? "empty" : answers.count == 1 ? "unique" : "tie")
    if let steps {
      data.peak("steps", steps, location)
      if steps > limit { data.count("overLimit") }
    }
    if let penalty { data.peak("penalty", penalty, location) }
    guard let reference else { return }
    // A truncated search is inconclusive even if both arrays happen to be empty.
    if cutoff {
      let k = answers.isEmpty ? "cutoffEmpty" : answers.count == 1 ? "cutoffUnique" : "cutoffTie"
      data.count(k)
      data.sample(k, detail)
    } else if TabledResolution.sameAnswers(answers, reference) {
      data.count("agree")
    } else {
      let k: String
      if answers.count != reference.count {
        k = "changedCount"
      } else if TabledResolution.sameAnswers(answers, reference, includingPenalties: false) {
        k = "changedPenalty"
      } else {
        k = "changedWitness"
      }
      data.count(k)
      data.sample(k, detail)
    }
  }
}

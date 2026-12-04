import Foundation

/// Pass rate, tokens, cost and latency over a set of scenario runs.
public struct CategorySummary: Sendable {
  public var name: String
  public var runs: Int
  public var passed: Int
  public var meanInputTokens: Double
  public var meanOutputTokens: Double
  /// Mean cached input tokens (a part of the input tokens) per scenario run.
  public var meanCachedInputTokens: Double
  /// Mean reported cost per scenario run; `nil` when nothing was priced.
  public var meanCost: Double?
  /// Per `respond` call (one prompt of the person), in seconds.
  public var medianSeconds: Double
  public var p90Seconds: Double

  public var passRate: Double { runs == 0 ? 0 : Double(passed) / Double(runs) }
}

public enum Summary {
  /// One summary per category that ran, in category order, then "all".
  public static func categories(_ results: [ScenarioResult]) -> [CategorySummary] {
    var rows = ScenarioCategory.allCases.compactMap { category -> CategorySummary? in
      let inCategory = results.filter { $0.category == category }
      return inCategory.isEmpty ? nil : summarize(category.rawValue, inCategory)
    }
    if !results.isEmpty { rows.append(summarize("all", results)) }
    return rows
  }

  public static func summarize(_ name: String, _ results: [ScenarioResult]) -> CategorySummary {
    let count = Double(max(results.count, 1))
    let costs = results.compactMap(\.cost)
    let latencies = results.flatMap(\.turnLatencies).map(seconds)
    return CategorySummary(
      name: name,
      runs: results.count,
      passed: results.filter(\.passed).count,
      meanInputTokens: Double(results.map(\.inputTokens).reduce(0, +)) / count,
      meanOutputTokens: Double(results.map(\.outputTokens).reduce(0, +)) / count,
      meanCachedInputTokens: Double(results.map(\.cachedInputTokens).reduce(0, +)) / count,
      meanCost: costs.isEmpty ? nil : costs.reduce(0, +) / Double(costs.count),
      medianSeconds: percentile(latencies, 0.5),
      p90Seconds: percentile(latencies, 0.9)
    )
  }

  /// Linear interpolation between the closest ranks; 0 for no values.
  public static func percentile(_ values: [Double], _ fraction: Double) -> Double {
    let sorted = values.sorted()
    guard let first = sorted.first else { return 0 }
    guard sorted.count > 1 else { return first }
    let position = min(max(fraction, 0), 1) * Double(sorted.count - 1)
    let lower = Int(position.rounded(.down))
    let upper = min(lower + 1, sorted.count - 1)
    return sorted[lower] + (sorted[upper] - sorted[lower]) * (position - Double(lower))
  }

  public static func seconds(_ duration: Duration) -> Double {
    let parts = duration.components
    return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
  }

  /// Passed and total scenarios per run, in run order.
  public static func passRates(_ results: [ScenarioResult]) -> [(run: Int, passed: Int, total: Int)]
  {
    Set(results.map(\.run)).sorted().map { run in
      let inRun = results.filter { $0.run == run }
      return (run, inRun.filter(\.passed).count, inRun.count)
    }
  }

  /// One line per scenario run, then each failed check on its own line.
  public static func line(for result: ScenarioResult) -> String {
    let status = result.passed ? "PASS" : "FAIL"
    let rounds = result.record.toolRounds.reduce(0, +)
    let latency = result.turnLatencies.map(seconds).reduce(0, +)
    var text =
      "  \(status)  \(pad(result.scenario, 22)) \(pad("\(rounds) rounds", 10))"
      + "\(pad("\(result.record.calls.count) calls", 9))"
      + "\(pad(grouped(result.inputTokens) + " in", 11))"
      + "\(pad(grouped(result.cachedInputTokens) + " cached", 13))"
      + "\(pad(grouped(result.outputTokens) + " out", 10))"
      + "\(pad(money(result.cost), 10))\(String(format: "%.1f s", latency))"
    if let error = result.error {
      text += "\n        - request failed: \(error)"
    }
    for failure in result.failedChecks {
      text += "\n        - \(failure)"
    }
    return text
  }

  /// The per-category table.
  public static func table(_ results: [ScenarioResult]) -> String {
    var lines = [
      pad("category", 24) + lpad("runs", 5) + lpad("pass", 7) + lpad("in tok", 9)
        + lpad("cached", 9) + lpad("out tok", 9) + lpad("cost/run", 10) + lpad("median", 9)
        + lpad("p90", 8)
    ]
    for row in categories(results) {
      lines.append(
        pad(row.name, 24) + lpad("\(row.runs)", 5)
          + lpad(String(format: "%.3f", row.passRate), 7)
          + lpad(grouped(Int(row.meanInputTokens.rounded())), 9)
          + lpad(grouped(Int(row.meanCachedInputTokens.rounded())), 9)
          + lpad(grouped(Int(row.meanOutputTokens.rounded())), 9)
          + lpad(money(row.meanCost), 10)
          + lpad(String(format: "%.1f s", row.medianSeconds), 9)
          + lpad(String(format: "%.1f s", row.p90Seconds), 8))
    }
    return lines.joined(separator: "\n")
  }

  /// Cached input over all runs, as a share of the input tokens.
  public static func cachedLine(_ results: [ScenarioResult]) -> String {
    let input = results.map(\.inputTokens).reduce(0, +)
    let cached = results.map(\.cachedInputTokens).reduce(0, +)
    let share = input == 0 ? 0 : Double(cached) / Double(input) * 100
    return "Cached input, all runs: \(grouped(cached)) of \(grouped(input)) input tokens"
      + String(format: " (%.1f%%)", share)
  }

  static func money(_ value: Double?) -> String {
    value.map { String(format: "$%.4f", $0) } ?? "-"
  }

  static func grouped(_ value: Int) -> String {
    let digits = String(value)
    var out = ""
    for (index, character) in digits.reversed().enumerated() {
      if index > 0, index % 3 == 0 { out.append(",") }
      out.append(character)
    }
    return String(out.reversed())
  }

  private static func pad(_ text: String, _ width: Int) -> String {
    text.count >= width ? text + " " : text.padding(toLength: width, withPad: " ", startingAt: 0)
  }

  private static func lpad(_ text: String, _ width: Int) -> String {
    text.count >= width ? " " + text : String(repeating: " ", count: width - text.count) + text
  }
}

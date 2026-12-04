import AgentBenchmarkCore
import Foundation
import OpenAIForFoundationModels

@main
struct AgentBenchmarkCommand {
  static let usage = """
    Usage: swift run AgentBenchmark [options]

      --list                 List the scenarios and exit (no network, no key).
      --runs N               Run every selected scenario N times (default 1).
      --model ID             OpenAI model id (default gpt-6-luna).
      --scenario NAME[,…]    Run only these scenarios (names from --list).
      --effort LEVEL         Reasoning effort: none, minimal, low, medium, high, xhigh, max.
      --price IN,CACHED,OUT  USD per million input, cached input and output tokens.
      --verbose              Print each reply under its result line.
      --non-strict-tools     Send function tools with "strict": false: smaller tool definitions and
                             optional arguments may be left out, but OpenAI no longer guarantees
                             that arguments match the schema.
      --keep-tools-listed    Keep `tools` in the request on a tool-free step (tool_choice "none"):
                             the prompt prefix stays cacheable, at the cost of the tools' tokens.
      --remove-uncallable-tools
                             List only the callable tools on a narrowed step, with no allowed_tools:
                             the model never sees a tool it may not call, but the prefix changes
                             whenever the callable set does.

    The API key is read from OPENAI_API_KEY only. Every run sends real requests and costs money.
    """

  static let flagsWithValues: Set<String> = [
    "--runs", "--model", "--scenario", "--effort", "--price",
  ]
  static let switches: Set<String> = [
    "--list", "--verbose", "--help", "-h",
    "--non-strict-tools", "--keep-tools-listed", "--remove-uncallable-tools",
  ]

  static func main() async {
    let arguments = Array(CommandLine.arguments.dropFirst())
    validate(arguments)

    if arguments.contains("--help") || arguments.contains("-h") {
      print(usage)
      return
    }
    if arguments.contains("--list") {
      print(Scenarios.listing())
      return
    }

    let modelID = value(after: "--model", in: arguments) ?? "gpt-6-luna"
    let runs = parse(value(after: "--runs", in: arguments) ?? "1", as: "--runs") { text in
      Int(text).flatMap { $0 >= 1 ? $0 : nil }
    }
    let effort = value(after: "--effort", in: arguments).map { text in
      parse(text, as: "--effort") { OpenAIReasoning.Effort(rawValue: $0) }
    }
    let price =
      value(after: "--price", in: arguments).map { text in
        parse(text, as: "--price") { TokenPrice(argument: $0) }
      } ?? TokenPrice.known[modelID]
    let selected = selectedScenarios(value(after: "--scenario", in: arguments))
    let verbose = arguments.contains("--verbose")
    let toolOptions = ToolListingOptions(
      nonStrictTools: arguments.contains("--non-strict-tools"),
      keepToolsListed: arguments.contains("--keep-tools-listed"),
      removeUncallableTools: arguments.contains("--remove-uncallable-tools"))

    // The key comes from the environment only; it is never printed, logged
    // or written anywhere.
    let key =
      ProcessInfo.processInfo.environment["OPENAI_API_KEY"]?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !key.isEmpty else {
      fail("Set OPENAI_API_KEY to run the benchmark (use --list to see the scenarios offline).")
    }

    // One store, one policy, one model for the whole benchmark.
    let store = TurnStore()
    let model = BenchmarkModel.make(
      id: modelID, auth: .apiKey(key), effort: effort, price: price, store: store,
      toolOptions: toolOptions)
    let runner = BenchmarkRunner(model: model, store: store, priced: price != nil)

    print("AgentBenchmark: \(modelID), \(selected.count) scenarios x \(runs) run(s)")
    print(toolOptions.headerLine)
    if let price {
      print(
        "Price (USD per 1M tokens): input \(price.input), cached \(price.cachedInput), "
          + "output \(price.output). An estimate; pass --price to change it.")
    } else {
      print("No price for \(modelID): tokens only. Pass --price IN,CACHED,OUT for cost.")
    }

    var results: [ScenarioResult] = []
    var stopped: String?
    runLoop: for run in 1...runs {
      print("\nrun \(run)")
      for scenario in selected {
        let result = await runner.run(scenario, run: run)
        results.append(result)
        print(Summary.line(for: result))
        if verbose {
          for (index, reply) in result.record.replies.enumerated() {
            print("        reply \(index + 1): \(reply.replacingOccurrences(of: "\n", with: " "))")
          }
        }
        if result.fatal {
          stopped = result.error
          break runLoop
        }
      }
    }

    print("")
    let rates = Summary.passRates(results).map { rate in
      String(format: "%.3f", Double(rate.passed) / Double(max(rate.total, 1)))
        + " (\(rate.passed)/\(rate.total))"
    }
    print("Pass rate per run: \(rates.joined(separator: ", "))")
    print(Summary.table(results))
    print(Summary.cachedLine(results))
    if price != nil {
      let total = results.compactMap(\.cost).reduce(0, +)
      print(String(format: "Reported cost, all runs: $%.4f", total))
    }
    if let stopped {
      fail("Stopped early: \(stopped).")
    }
  }

  private static func selectedScenarios(_ argument: String?) -> [Scenario] {
    guard let argument else { return Scenarios.all }
    return argument.split(separator: ",").map { name in
      let trimmed = name.trimmingCharacters(in: .whitespaces)
      guard let scenario = Scenarios.named(trimmed) else {
        fail("Unknown scenario \"\(trimmed)\". Run with --list to see the names.")
      }
      return scenario
    }
  }

  private static func validate(_ arguments: [String]) {
    var index = arguments.startIndex
    while index < arguments.endIndex {
      let argument = arguments[index]
      if flagsWithValues.contains(argument) {
        guard arguments.index(after: index) < arguments.endIndex else {
          fail("\(argument) needs a value.\n\n\(usage)")
        }
        index = arguments.index(index, offsetBy: 2)
      } else if switches.contains(argument) {
        index = arguments.index(after: index)
      } else {
        fail("Unknown option \(argument).\n\n\(usage)")
      }
    }
  }

  private static func value(after flag: String, in arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: flag),
      arguments.index(after: index) < arguments.endIndex
    else { return nil }
    return arguments[arguments.index(after: index)]
  }

  private static func parse<Value>(
    _ text: String,
    as flag: String,
    _ transform: (String) -> Value?
  ) -> Value {
    guard let value = transform(text) else { fail("Invalid value for \(flag): \(text)") }
    return value
  }

  private static func fail(_ message: String) -> Never {
    fputs("\(message)\n", stderr)
    Foundation.exit(EXIT_FAILURE)
  }
}

// swift-tools-version: 6.2
import PackageDescription

// A runnable agent benchmark for OpenAIForFoundationModels. It is its own
// package, so the library's manifest and products stay unchanged:
//
//   cd Examples/AgentBenchmark
//   swift run AgentBenchmark --list          # no network, no key
//   swift test                               # offline smoke tests
//   OPENAI_API_KEY=… swift run AgentBenchmark --runs 2
let package = Package(
  name: "AgentBenchmark",
  platforms: [.macOS("27.0")],
  dependencies: [
    .package(name: "OpenAIForFoundationModels", path: "../..")
  ],
  targets: [
    // Scenarios, synthetic tools, the step policy, the run loop and checks.
    .target(
      name: "AgentBenchmarkCore",
      dependencies: [
        .product(name: "OpenAIForFoundationModels", package: "OpenAIForFoundationModels")
      ]
    ),
    // The command-line runner (`swift run AgentBenchmark`).
    .executableTarget(
      name: "AgentBenchmark",
      dependencies: ["AgentBenchmarkCore"]
    ),
    // Offline: scripted Responses streams, no key, no network.
    .testTarget(
      name: "AgentBenchmarkTests",
      dependencies: [
        "AgentBenchmarkCore",
        .product(name: "OpenAIForFoundationModels", package: "OpenAIForFoundationModels"),
      ]
    ),
  ]
)

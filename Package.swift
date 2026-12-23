// swift-tools-version: 6.4

import PackageDescription

let package = Package(
  name: "FoundationModelsAgent",
  platforms: [
    .iOS(.v27),
    .macOS(.v27),
    .visionOS(.v27),
  ],
  products: [
    .library(name: "FoundationModelsAgent", targets: ["FoundationModelsAgent"]),
    .library(name: "FoundationModelsAgentMemory", targets: ["FoundationModelsAgentMemory"]),
    .library(
      name: "FoundationModelsAgentBackgroundTasks",
      targets: ["FoundationModelsAgentBackgroundTasks"]
    ),
    .library(
      name: "FoundationModelsAgentTestSupport", targets: ["FoundationModelsAgentTestSupport"]),
    .library(name: "FoundationModelsAgentProviders", targets: ["FoundationModelsAgentProviders"]),
  ],
  traits: [
    .trait(
      name: "AppleUtilities",
      description:
        "Enable Apple's FoundationModelsUtilities provider, including its generic Chat Completions client."
    ),
    .trait(
      name: "Claude",
      description: "Enable Anthropic's ClaudeForFoundationModels provider."
    ),
    .trait(
      name: "Gemini",
      description: "Enable Firebase AI Logic's Gemini Foundation Models provider."
    ),
    .trait(
      name: "AllProviders",
      description: "Enable every first-party provider integration.",
      enabledTraits: ["AppleUtilities", "Claude", "Gemini"]
    ),
  ],
  dependencies: [
    .package(
      url: "https://github.com/apple/foundation-models-utilities.git",
      from: "1.1.0"
    ),
    .package(
      url: "https://github.com/anthropics/ClaudeForFoundationModels.git",
      .upToNextMinor(from: "0.2.4")
    ),
    .package(
      url: "https://github.com/firebase/firebase-ios-sdk.git",
      from: "13.2.0"
    ),
  ],
  targets: [
    .target(
      name: "FoundationModelsAgent",
      dependencies: [
        .product(
          name: "FoundationModelsUtilities",
          package: "foundation-models-utilities",
          condition: .when(traits: ["AppleUtilities"])
        )
      ],
      swiftSettings: [
        .define("FOUNDATIONMODELSAGENT_APPLE_UTILITIES", .when(traits: ["AppleUtilities"]))
      ]
    ),
    .target(
      name: "FoundationModelsAgentMemory",
      dependencies: ["FoundationModelsAgent"],
      linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    .target(
      name: "FoundationModelsAgentBackgroundTasks",
      dependencies: ["FoundationModelsAgent"],
      exclude: ["FoundationModelsAgentBackgroundTasks.docc"]
    ),
    .target(
      name: "FoundationModelsAgentTestSupport",
      dependencies: ["FoundationModelsAgent"]
    ),
    .target(
      name: "FoundationModelsAgentProviders",
      dependencies: [
        "FoundationModelsAgent",
        .product(
          name: "FoundationModelsUtilities",
          package: "foundation-models-utilities",
          condition: .when(traits: ["AppleUtilities"])
        ),
        .product(
          name: "ClaudeForFoundationModels",
          package: "ClaudeForFoundationModels",
          condition: .when(traits: ["Claude"])
        ),
        .product(
          name: "FirebaseAILogic",
          package: "firebase-ios-sdk",
          condition: .when(traits: ["Gemini"])
        ),
      ],
      swiftSettings: [
        .define("FOUNDATIONMODELSAGENT_APPLE_UTILITIES", .when(traits: ["AppleUtilities"])),
        .define("FOUNDATIONMODELSAGENT_CLAUDE", .when(traits: ["Claude"])),
        .define("FOUNDATIONMODELSAGENT_GEMINI", .when(traits: ["Gemini"])),
      ]
    ),
    .testTarget(
      name: "FoundationModelsAgentTests",
      dependencies: ["FoundationModelsAgent", "FoundationModelsAgentTestSupport"]
    ),
    .testTarget(
      name: "FoundationModelsAgentPublicAPITests",
      dependencies: [
        "FoundationModelsAgent",
        "FoundationModelsAgentBackgroundTasks",
        "FoundationModelsAgentTestSupport",
      ]
    ),
    .testTarget(
      name: "FoundationModelsAgentProviderTests",
      dependencies: ["FoundationModelsAgent", "FoundationModelsAgentProviders"],
      swiftSettings: [
        .define("FOUNDATIONMODELSAGENT_APPLE_UTILITIES", .when(traits: ["AppleUtilities"])),
        .define("FOUNDATIONMODELSAGENT_CLAUDE", .when(traits: ["Claude"])),
        .define("FOUNDATIONMODELSAGENT_GEMINI", .when(traits: ["Gemini"])),
      ]
    ),
    .testTarget(
      name: "FoundationModelsAgentMemoryTests",
      dependencies: ["FoundationModelsAgent", "FoundationModelsAgentMemory"]
    ),
    .testTarget(
      name: "FoundationModelsAgentMemoryIntegrationTests",
      dependencies: [
        "FoundationModelsAgent", "FoundationModelsAgentMemory", "FoundationModelsAgentTestSupport",
      ]
    ),
    .testTarget(
      name: "FoundationModelsAgentBackgroundTaskTests",
      dependencies: ["FoundationModelsAgent", "FoundationModelsAgentBackgroundTasks"]
    ),
  ]
)

#if compiler(>=6.4) && canImport(Evaluations)
  package.products.append(
    .library(
      name: "FoundationModelsAgentEvaluations",
      targets: ["FoundationModelsAgentEvaluations"]
    )
  )
  package.targets.append(
    .target(
      name: "FoundationModelsAgentEvaluations",
      dependencies: ["FoundationModelsAgent"]
    )
  )
  package.targets.append(
    .testTarget(
      name: "FoundationModelsAgentEvaluationsTests",
      dependencies: [
        "FoundationModelsAgent",
        "FoundationModelsAgentEvaluations",
      ]
    )
  )
#endif

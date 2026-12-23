import Foundation
import FoundationModels
import Synchronization
import Testing

@testable import FoundationModelsAgent

@Suite("Requests after an interruption")
struct InterruptedRequestTests {
  @Test(
    "The next request ignores a stopped one that is still running",
    arguments: [false, true], [false, true]
  )
  func stopThenSend(streaming: Bool, usesProfile: Bool) async throws {
    let model = LingeringModel()
    defer { model.state.release() }
    let session = try makeSession(model, usesProfile: usesProfile)
    let run = Task { try await send("Stop me", to: session, streaming: streaming) }
    await model.state.waitForFirstRequest()

    run.cancel()
    await #expect(throws: (any Error).self) { try await run.value }

    #expect(try await send("Next", to: session, streaming: streaming) == "next")
    #expect(model.state.promptTexts.last == ["Next"])
    #expect(prompts(in: try await session.transcript()) == ["Next"])
  }

  @Test(
    "A timed-out request can be retried while it is still running",
    arguments: [false, true], [false, true]
  )
  func retryAfterTimeout(streaming: Bool, usesProfile: Bool) async throws {
    let model = LingeringModel()
    defer { model.state.release() }
    let session = try makeSession(
      model, usesProfile: usesProfile, configuration: .init(responseTimeout: .seconds(1)))
    await #expect(throws: (any Error).self) {
      try await send("Too slow", to: session, streaming: streaming)
    }
    #expect(try await send("Next", to: session, streaming: streaming) == "next")
    #expect(model.state.promptTexts.last == ["Next"])

    guard !usesProfile else { return }
    let retryModel = LingeringModel()
    defer { retryModel.state.release() }
    let retrying = try makeSession(
      retryModel,
      usesProfile: false,
      configuration: .init(
        responseTimeout: .seconds(1),
        retryPolicy: try .transient(maximumAttempts: 2, delay: .zero)
      )
    )
    #expect(try await send("Retry", to: retrying, streaming: streaming) == "next")
    #expect(retryModel.state.promptTexts == [["Retry"], ["Retry"]])
  }

  @Test("Only the current attempt of a run can call a tool", arguments: [false, true])
  func lateCallOfEarlierAttempt(streaming: Bool) async throws {
    let model = LingeringModel()
    defer { model.state.release() }
    let session = try makeSession(
      model,
      usesProfile: false,
      configuration: .init(
        responseTimeout: .seconds(1),
        retryPolicy: try .transient(maximumAttempts: 2, delay: .zero)
      )
    )
    #expect(try await send("Retry", to: session, streaming: streaming) == "next")
    #expect(model.state.contexts.count == 2)
    let first = try #require(model.state.contexts.first ?? nil)
    let second = try #require(model.state.contexts.last ?? nil)
    let runID = first.lineage.runID.rawValue
    #expect(second.lineage.runID.rawValue == runID)

    let calls = Mutex(0)
    let tool = CountedTool { calls.withLock { $0 += 1 } }
    let recorder = FoundationModelsAgentEventRecorder(
      observers: [],
      redactionPolicy: .standard,
      deliveryConfiguration: .default,
      instrumentationConfiguration: .disabled
    )
    let runtime = FoundationModelsAgentToolRuntime(maximumCallsPerRun: nil)
    let governed = FoundationModelsAgentGovernedTool(
      base: FoundationModelsAgentAnyTool(tool),
      manifest: try FoundationModelsAgentToolManifest(tool: tool),
      configuration: .default,
      runtime: runtime,
      recorder: recorder
    )
    let profileGovernance = DynamicProfileToolGovernanceRuntime(
      configuration: try .init(trusting: DynamicProfileToolRegistry(tools: [tool])))
    await recorder.begin(lineage: first.lineage, message: "Run started.")
    await runtime.begin(runID: runID)
    await profileGovernance.begin(runID: runID, recorder: recorder)
    let arguments = try GeneratedContent(json: #"{"value":"x"}"#)
    let call = Transcript.ToolCall(id: "call_0", toolName: tool.name, arguments: arguments)

    await AgentSessionExecutionContext.$current.withValue(first) {
      await #expect(throws: FoundationModelsAgentError.self) {
        try await governed.call(arguments: arguments)
      }
      await #expect(throws: FoundationModelsAgentError.self) {
        try await profileGovernance.authorize(call)
      }
      #expect(await runtime.activeRunID() == nil)
    }
    #expect(calls.withLock { $0 } == 0)
    #expect(await !runtime.hasStartedToolInvocation(runID: runID))
    #expect(await recorder.events(for: runID).allSatisfy { $0.attributes["tool"] == nil })

    try await AgentSessionExecutionContext.$current.withValue(second) {
      _ = try await governed.call(arguments: arguments)
      try await profileGovernance.authorize(call)
    }
    #expect(calls.withLock { $0 } == 1)
  }

  @Test(
    "Stopping does not wait for a tool that ignores cancellation, and its late result is dropped",
    arguments: [false, true], [false, true]
  )
  func stopDuringToolCall(streaming: Bool, usesProfile: Bool) async throws {
    let model = LingeringModel(callsTool: true)
    defer { model.state.release() }
    let observed = Mutex<[FoundationModelsAgentEvent]>([])
    let session = try makeSession(
      model,
      usesProfile: usesProfile,
      observer: ClosureFoundationModelsAgentObserver { event in
        observed.withLock { $0.append(event) }
      }
    )
    let run = Task { try await send("Stop me", to: session, streaming: streaming) }
    await model.state.waitForFirstTool()

    run.cancel()
    await #expect(throws: (any Error).self) { try await run.value }
    #expect(try await send("Next", to: session, streaming: streaming) == "next")
    #expect(!model.state.hasFinishedLingering)
    await session.flushObservers()
    let eventCount = observed.withLock { $0.count }

    model.state.release()
    while !model.state.hasFinishedLingering { await Task.yield() }
    #expect(try await send("Last", to: session, streaming: streaming) == "next")
    await session.flushObservers()

    #expect(model.state.promptTexts == [["Stop me"], ["Next"], ["Next", "Last"]])
    #expect(prompts(in: try await session.transcript()) == ["Next", "Last"])
    let later = observed.withLock { Array($0.dropFirst(eventCount)) }
    #expect(later.allSatisfy { $0.attributes["tool"] == nil })
    #expect(Set(later.map(\.runID)).count == 1)
  }

  @Test("The preserve policy keeps the stopped prompt once")
  func preservePolicy() async throws {
    let model = LingeringModel()
    defer { model.state.release() }
    let session = try makeSession(
      model, usesProfile: false, configuration: .init(transcriptErrorHandlingPolicy: .preserve))
    let run = Task { try await send("Stop me", to: session, streaming: true) }
    await model.state.waitForFirstRequest()

    run.cancel()
    await #expect(throws: (any Error).self) { try await run.value }

    #expect(try await send("Next", to: session, streaming: true) == "next")
    #expect(prompts(in: try await session.transcript()) == ["Stop me", "Next"])
  }

  private func makeSession(
    _ model: LingeringModel,
    usesProfile: Bool,
    configuration: FoundationModelsAgentConfiguration = .default,
    observer: ClosureFoundationModelsAgentObserver? = nil
  ) throws -> AgentSession {
    let observers = observer.map { [$0] } ?? []
    guard usesProfile else {
      return try AgentSession(
        model: model,
        tools: [LingeringTool(state: model.state)],
        instructions: Instructions("Help."),
        configuration: configuration,
        observers: observers
      )
    }
    return try AgentSession(
      checkpointCompatibilityID: "interrupted-v1",
      configuration: configuration,
      observers: observers
    ) {
      LanguageModelSession.Profile {
        Instructions("Help.")
        LingeringTool(state: model.state)
      }
      .model(model)
    }
  }

  @discardableResult
  private func send(
    _ prompt: String, to session: AgentSession, streaming: Bool
  ) async throws -> String {
    guard streaming else { return try await session.respond(to: prompt).content }
    return try await session.respondStreaming(to: Prompt(prompt)) { _ in }.content
  }
}

private func prompts(in transcript: Transcript) -> [String] {
  transcript.compactMap { entry in
    guard case .prompt(let prompt) = entry else { return nil }
    return prompt.segments.compactMap { segment in
      guard case .text(let text) = segment else { return nil }
      return text.content
    }.joined()
  }
}

/// Its first request ignores cancellation and stays open until the test releases it.
private struct LingeringModel: LanguageModel {
  var callsTool = false
  let state = LingeringModelState()
  let capabilities = LanguageModelCapabilities([.guidedGeneration, .toolCalling])
  var executorConfiguration: LingeringExecutor.Configuration { .init(state: state) }
  typealias Executor = LingeringExecutor
}

private final class LingeringModelState: Sendable {
  private let requests = Mutex<[[String]]>([])
  private let request = AsyncStream<Void>.makeStream()
  private let tool = AsyncStream<Void>.makeStream()

  private let requestContexts = Mutex<[AgentSessionExecutionContextValue?]>([])

  var promptTexts: [[String]] { requests.withLock { $0 } }
  var contexts: [AgentSessionExecutionContextValue?] { requestContexts.withLock { $0 } }

  func beginRequest(_ transcript: Transcript) -> Int {
    requestContexts.withLock { $0.append(AgentSessionExecutionContext.current) }
    let count = requests.withLock { requests in
      requests.append(prompts(in: transcript))
      return requests.count
    }
    request.continuation.yield()
    return count
  }

  func beginTool() { tool.continuation.yield() }
  func waitForFirstRequest() async { for await _ in request.stream { return } }
  func waitForFirstTool() async { for await _ in tool.stream { return } }

  private let released = AsyncStream<Void>.makeStream()
  private let finished = Mutex(false)
  var hasFinishedLingering: Bool { finished.withLock { $0 } }
  func release() { released.continuation.finish() }

  func linger() async {
    let stream = released.stream
    await Task { for await _ in stream {} }.value
    finished.withLock { $0 = true }
  }
}

private struct CountedTool: Tool {
  let name = "count"
  let description = "Counts its calls."
  let action: @Sendable () -> Void

  @Generable
  struct Arguments {
    let value: String
  }

  @concurrent
  func call(arguments: Arguments) async throws -> String {
    action()
    return "counted"
  }
}

private struct LingeringTool: Tool {
  let state: LingeringModelState
  let name = "linger"
  let description = "Keeps running after it is cancelled."

  @Generable
  struct Arguments {
    let value: String
  }

  @concurrent
  func call(arguments: Arguments) async throws -> String {
    state.beginTool()
    await state.linger()
    return "late"
  }
}

private struct LingeringExecutor: LanguageModelExecutor {
  typealias Model = LingeringModel

  struct Configuration: Hashable, Sendable {
    let state: LingeringModelState
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.state === rhs.state }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(state)) }
  }

  let state: LingeringModelState
  init(configuration: Configuration) throws { state = configuration.state }

  nonisolated(nonsending)
    func respond(
      to request: LanguageModelExecutorGenerationRequest,
      model: LingeringModel,
      streamingInto channel: LanguageModelExecutorGenerationChannel
    ) async throws
  {
    guard state.beginRequest(request.transcript) == 1 else {
      await channel.send(.response(action: .appendText("next", tokenCount: 1)))
      return
    }
    if model.callsTool {
      await channel.send(
        .toolCalls(
          action: .toolCall(
            id: "call_0",
            name: "linger",
            action: .appendArguments(#"{"value":"x"}"#, tokenCount: 1)
          )
        )
      )
      return
    }
    await state.linger()
    throw CancellationError()
  }
}

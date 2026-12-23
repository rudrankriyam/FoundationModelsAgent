import Foundation
import FoundationModels
import FoundationModelsAgent
import Synchronization
import Testing

@Suite("Requests after an interruption")
struct InterruptedRequestTests {
  @Test(
    "The next request ignores a stopped one that is still running",
    arguments: [false, true], [false, true]
  )
  func stopThenSend(streaming: Bool, usesProfile: Bool) async throws {
    let model = LingeringModel()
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
    let session = try makeSession(
      model, usesProfile: usesProfile, configuration: .init(responseTimeout: .seconds(1)))
    await #expect(throws: (any Error).self) {
      try await send("Too slow", to: session, streaming: streaming)
    }
    #expect(try await send("Next", to: session, streaming: streaming) == "next")
    #expect(model.state.promptTexts.last == ["Next"])

    guard !usesProfile else { return }
    let retryModel = LingeringModel()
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

  @Test("Stopping during a tool call leaves the next request clean", arguments: [false, true])
  func stopDuringToolCall(streaming: Bool) async throws {
    let model = LingeringModel(callsTool: true)
    let session = try AgentSession(
      model: model,
      tools: [LingeringTool(state: model.state)],
      instructions: Instructions("Help.")
    )
    let run = Task { try await send("Stop me", to: session, streaming: streaming) }
    await model.state.waitForFirstTool()

    run.cancel()
    await #expect(throws: (any Error).self) { try await run.value }

    #expect(try await send("Next", to: session, streaming: streaming) == "next")
    #expect(model.state.promptTexts.last == ["Next"])
    #expect(Array(try await session.transcript()).count == 3)
  }

  @Test("The preserve policy keeps the stopped prompt once")
  func preservePolicy() async throws {
    let model = LingeringModel()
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
    configuration: FoundationModelsAgentConfiguration = .default
  ) throws -> AgentSession {
    guard usesProfile else {
      return try AgentSession(
        model: model, instructions: Instructions("Help."), configuration: configuration)
    }
    return try AgentSession(
      checkpointCompatibilityID: "interrupted-v1", configuration: configuration
    ) {
      LanguageModelSession.Profile { Instructions("Help.") }.model(model)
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

/// Ignores cancellation of its first request, which stays open for another 300 ms.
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

  var promptTexts: [[String]] { requests.withLock { $0 } }

  func beginRequest(_ transcript: Transcript) -> Int {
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
}

private func waitForCancellationAndLinger() async {
  try? await Task.sleep(for: .seconds(60))
  await Task { try? await Task.sleep(for: .milliseconds(300)) }.value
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
    await waitForCancellationAndLinger()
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
    await waitForCancellationAndLinger()
    throw CancellationError()
  }
}

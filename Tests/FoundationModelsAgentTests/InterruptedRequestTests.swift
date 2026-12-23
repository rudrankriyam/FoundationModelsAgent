import Foundation
import FoundationModels
import FoundationModelsAgentTestSupport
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
        responseTimeout: .seconds(60),
        retryPolicy: try .transient(maximumAttempts: 2, delay: .zero)
      )
    )
    let isFirst = Mutex(true)
    let expireFirst: @Sendable (Duration) async throws -> Void = { duration in
      let expires = isFirst.withLock { first in
        defer { first = false }
        return first
      }
      guard expires else { return try await Task.sleep(for: duration) }
      await model.state.waitForFirstRequest()
    }
    let answer = try await FoundationModelsAgentTimeoutClock.$sleep.withValue(expireFirst) {
      try await send("Retry", to: session, streaming: streaming)
    }
    #expect(answer == "next")
    #expect(model.state.contexts.count == 2)
    let first = try #require(model.state.contexts.first ?? nil)
    let second = try #require(model.state.contexts.last ?? nil)
    let runID = first.lineage.runID.rawValue
    #expect(second.lineage.runID.rawValue == runID)

    let governed = try await GovernedCalls(lineage: first.lineage)

    await AgentSessionExecutionContext.$current.withValue(first) {
      await #expect(throws: FoundationModelsAgentError.self) { try await governed.callTool() }
      await #expect(throws: FoundationModelsAgentError.self) { try await governed.callInProfile() }
      #expect(await governed.runtime.activeRunID() == nil)
    }
    #expect(governed.toolRuns == 0)
    #expect(await !governed.runtime.hasStartedToolInvocation(runID: runID))
    #expect(
      await governed.recorder.events(for: runID).allSatisfy { $0.attributes["tool"] == nil })

    try await AgentSessionExecutionContext.$current.withValue(second) {
      try await governed.callTool()
      try await governed.callInProfile()
    }
    #expect(governed.toolRuns == 1)
  }

  @Test("An approval that arrives during the next attempt does not run the tool")
  func lateApproval() async throws {
    let first = AgentSessionExecutionContextValue(
      lineage: .root(), childBudget: ChildAgentInvocationBudget(), maximumChildDepth: .max)
    // Ends the first attempt while its call waits for the approval.
    let governed = try await GovernedCalls(lineage: first.lineage) { first.attempt.end() }

    await AgentSessionExecutionContext.$current.withValue(first) {
      await #expect(throws: CancellationError.self) { try await governed.callTool() }
    }
    #expect(governed.toolRuns == 0)

    let profileCall = AgentSessionExecutionContextValue(
      lineage: first.lineage, childBudget: first.childBudget, maximumChildDepth: .max)
    let profile = try await GovernedCalls(lineage: first.lineage) { profileCall.attempt.end() }
    await AgentSessionExecutionContext.$current.withValue(profileCall) {
      await #expect(throws: CancellationError.self) { try await profile.callInProfile() }
    }
  }

  @Test(
    "A tool does not run when its attempt ends while an event is handled",
    arguments: [
      (FoundationModelsAgentEventKind.toolExecutionStarted, nil),
      (.toolExecutionStarted, Duration.seconds(5)),
      (.profileToolAllowed, nil),
      (.nativeToolCallRecorded, nil),
    ])
  func attemptEndsDuringEvent(
    kind: FoundationModelsAgentEventKind, executionTimeout: Duration?
  ) async throws {
    let calls = ToolRunCount()
    let tool = CountedTool { calls.value.withLock { $0 += 1 } }
    let model = RecordedLanguageModel(steps: [
      .toolCall(name: tool.name, argumentsJSON: #"{"value":"x"}"#), .response(text: "done"),
    ])
    let instrumentation = AgentSessionInstrumentationConfiguration(
      sink: ClosureAgentSessionInstrumentationSink { event in
        guard event.sourceEventKind == kind else { return }
        AgentSessionExecutionContext.current?.attempt.end()
      })
    let session =
      kind == .toolExecutionStarted
      ? try AgentSession(
        model: model,
        tools: [tool],
        toolConfiguration: .init(executionTimeout: executionTimeout),
        instrumentation: instrumentation
      )
      : try AgentSession(
        checkpointCompatibilityID: "ended-v1",
        toolGovernance: kind == .profileToolAllowed
          ? .init(trusting: DynamicProfileToolRegistry(tools: [tool])) : nil,
        instrumentation: instrumentation
      ) {
        LanguageModelSession.Profile { tool }.model(model)
      }

    await #expect(throws: (any Error).self) { try await session.respond(to: "Go") }

    #expect(calls.value.withLock { $0 } == 0)
    let events = try #require(await session.lastRun()).events.map(\.kind)
    #expect(events.contains(kind))
    if kind == .toolExecutionStarted { #expect(events.contains(.toolExecutionFailed)) }
    if kind == .profileToolAllowed { #expect(events.contains(.profileToolApprovalFailed)) }
  }

  @Test(
    "A stopped attempt cannot call a tool while its request unwinds", arguments: [false, true])
  func callWhileUnwinding(streaming: Bool) async throws {
    let model = LingeringModel()
    defer { model.state.release() }
    let session = try makeSession(
      model, usesProfile: false, configuration: .init(responseTimeout: .seconds(60)))
    let (unwinding, finishUnwinding) = AsyncStream<Void>.makeStream()
    // The request cannot finish unwinding before its timeout does, and this one ignores the stop.
    let heldTimeout: @Sendable (Duration) async throws -> Void = { _ in
      await Task { for await _ in unwinding {} }.value
    }
    let run = Task {
      try await FoundationModelsAgentTimeoutClock.$sleep.withValue(heldTimeout) {
        try await send("Go", to: session, streaming: streaming)
      }
    }
    await model.state.waitForFirstRequest()
    let context = try #require(model.state.contexts.first ?? nil)
    let governed = try await GovernedCalls(lineage: context.lineage)

    run.cancel()
    let clock = ContinuousClock()
    let limit = clock.now.advanced(by: .seconds(5))
    while context.attempt.isCurrent, clock.now < limit {
      try await Task.sleep(for: .milliseconds(1))
    }
    await AgentSessionExecutionContext.$current.withValue(context) {
      await #expect(throws: (any Error).self) { try await governed.callTool() }
      await #expect(throws: (any Error).self) { try await governed.callInProfile() }
    }
    #expect(governed.toolRuns == 0)

    finishUnwinding.finish()
    await #expect(throws: (any Error).self) { try await run.value }
  }

  @Test(
    "The output of a profile tool is recorded when its attempt has ended", arguments: [false, true])
  func outputAfterAttempt(governed: Bool) async throws {
    let tool = CountedTool { AgentSessionExecutionContext.current?.attempt.end() }
    let model = RecordedLanguageModel(steps: [
      .toolCall(name: tool.name, argumentsJSON: #"{"value":"x"}"#), .response(text: "done"),
    ])
    let session = try AgentSession(
      checkpointCompatibilityID: "output-v1",
      toolGovernance: governed
        ? .init(trusting: DynamicProfileToolRegistry(tools: [tool])) : nil
    ) {
      LanguageModelSession.Profile { tool }.model(model)
    }

    await #expect(throws: (any Error).self) { try await session.respond(to: "Go") }

    let events = try #require(await session.lastRun()).events.map(\.kind)
    #expect(events.contains(.nativeToolOutputRecorded))
    #expect(model.recorder.capturedTranscripts().count == 1)
  }

  @Test("A child consultation ends with its parent's attempt, an independent session does not")
  func nestedSessions() async throws {
    let parent = AgentSessionExecutionContextValue(
      lineage: .root(), childBudget: ChildAgentInvocationBudget(), maximumChildDepth: .max)
    let calls = ToolRunCount()
    let tool = CountedTool { calls.value.withLock { $0 += 1 } }
    let makeSession: @Sendable () throws -> AgentSession = {
      try AgentSession(
        model: RecordedLanguageModel(steps: [
          .toolCall(name: tool.name, argumentsJSON: #"{"value":"x"}"#), .response(text: "done"),
        ]),
        tools: [tool],
        toolConfiguration: .init(
          policy: ApprovalRequiredToolPolicy(
            provider: ClosureFoundationModelsAgentApprovalProvider { _ in
              parent.attempt.end()
              return .approve
            }))
      )
    }
    let definition = try ChildAgentDefinition(
      identifier: "nested_child", description: "Uses a tool."
    ) { _ in
      try makeSession()
    }
    let consultation = ChildAgentTool(definition: definition)

    try await AgentSessionExecutionContext.$current.withValue(parent) {
      let result = try await consultation.call(arguments: ChildAgentRequest(task: "Go"))
      #expect(result.status != .succeeded)
      #expect(calls.value.withLock { $0 } == 0)

      #expect(try await makeSession().respond(to: "Go").content == "done")
      #expect(calls.value.withLock { $0 } == 1)
    }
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

/// Calls the governed tool and the profile hook directly, without a native session.
private final class GovernedCalls: Sendable {
  let runtime = FoundationModelsAgentToolRuntime(maximumCallsPerRun: nil)
  let recorder = FoundationModelsAgentEventRecorder(
    observers: [],
    redactionPolicy: .standard,
    deliveryConfiguration: .default,
    instrumentationConfiguration: .disabled
  )
  private let runs: ToolRunCount
  private let tool: FoundationModelsAgentGovernedTool
  private let profileRuntime: DynamicProfileToolGovernanceRuntime
  private let arguments: GeneratedContent

  var toolRuns: Int { runs.value.withLock { $0 } }

  init(
    lineage: AgentRunLineage, beforeApproval: @escaping @Sendable () -> Void = {}
  ) async throws {
    let runs = ToolRunCount()
    self.runs = runs
    let counted = CountedTool { runs.value.withLock { $0 += 1 } }
    arguments = try GeneratedContent(json: #"{"value":"x"}"#)
    tool = FoundationModelsAgentGovernedTool(
      base: FoundationModelsAgentAnyTool(counted),
      manifest: try FoundationModelsAgentToolManifest(tool: counted),
      configuration: .init(
        policy: ApprovalRequiredToolPolicy(
          provider: ClosureFoundationModelsAgentApprovalProvider { _ in
            beforeApproval()
            return .approve
          })),
      runtime: runtime,
      recorder: recorder
    )
    profileRuntime = DynamicProfileToolGovernanceRuntime(
      configuration: try .init(
        trusting: DynamicProfileToolRegistry(tools: [counted]),
        authorizer: ClosureDynamicProfileToolAuthorizer { _ in
          beforeApproval()
          return .allow
        }))
    let runID = lineage.runID.rawValue
    await recorder.begin(lineage: lineage, message: "Run started.")
    await runtime.begin(runID: runID)
    await profileRuntime.begin(runID: runID, recorder: recorder)
  }

  func callTool() async throws { _ = try await tool.call(arguments: arguments) }

  func callInProfile() async throws {
    try await profileRuntime.authorize(
      Transcript.ToolCall(id: "call_0", toolName: tool.name, arguments: arguments))
  }
}

private final class ToolRunCount: Sendable {
  let value = Mutex(0)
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

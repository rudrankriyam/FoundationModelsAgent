import Foundation
import FoundationModels
import Synchronization
import Testing

@testable import FoundationModelsAgent

@Suite("Native session settlement")
struct NativeSettlementTests {
  @Test("The next request waits for a stopped stream to finish")
  func stopThenSend() async throws {
    let model = LingeringModel(linger: .milliseconds(50))
    let session = try AgentSession(model: model)
    let run = Task { try await session.respondStreaming(to: Prompt("Stop me")) { _ in } }
    await model.state.waitForFirstRequest()

    run.cancel()
    await #expect(throws: (any Error).self) { _ = try await run.value }

    #expect(try await session.respond(to: "Next").content == "next")
    let transcript = try await session.transcript()
    #expect(Array(transcript).count == 2)
  }

  @Test("A timed-out stream can be retried")
  func retryAfterStreamTimeout() async throws {
    let model = LingeringModel(linger: .milliseconds(50))
    let session = try AgentSession(
      model: model,
      configuration: .init(
        responseTimeout: .seconds(1),
        retryPolicy: try .transient(maximumAttempts: 2, delay: .zero)
      )
    )

    let response = try await session.respondStreaming(to: Prompt("Retry")) { _ in }
    #expect(response.content == "next")
  }

  @Test("A session that never finishes stays leased instead of overlapping")
  func unsettledSessionStaysLeased() async throws {
    let model = LingeringModel(linger: nil)
    let session = try AgentSession(model: model)
    await session.setNativeSettlementTimeout(.milliseconds(20))
    let run = Task { try await session.respondStreaming(to: Prompt("Stop me")) { _ in } }
    await model.state.waitForFirstRequest()
    run.cancel()
    await #expect(throws: (any Error).self) { _ = try await run.value }

    await #expect {
      _ = try await session.respond(to: "Too early")
    } throws: { error in
      guard case .concurrentOperation = error as? FoundationModelsAgentError else { return false }
      return true
    }

    model.state.finishFirstRequest()
    var content: String?
    while content == nil {
      do {
        content = try await session.respond(to: "Next").content
      } catch FoundationModelsAgentError.concurrentOperation {
        await Task.yield()
      }
    }
    #expect(content == "next")
    #expect(Array(try await session.transcript()).count == 2)
  }
}

/// Keeps its first request open after cancellation for `linger`, or until the test finishes it.
private struct LingeringModel: LanguageModel {
  let linger: Duration?
  let state = LingeringModelState()
  let capabilities = LanguageModelCapabilities([.guidedGeneration])
  var executorConfiguration: LingeringExecutor.Configuration { .init(state: state) }
  typealias Executor = LingeringExecutor
}

private final class LingeringModelState: Sendable {
  private let requests = Mutex(0)
  private let started = AsyncStream<Void>.makeStream()
  private let released = AsyncStream<Void>.makeStream()

  func beginRequest() -> Int {
    started.continuation.yield()
    return requests.withLock { count in
      count += 1
      return count
    }
  }

  func waitForFirstRequest() async {
    for await _ in started.stream { return }
  }

  func waitForRelease() async {
    let stream = released.stream
    await Task { for await _ in stream { return } }.value
  }

  func finishFirstRequest() {
    released.continuation.yield()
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
    if state.beginRequest() == 1 {
      try? await Task.sleep(for: .seconds(60))
      if let linger = model.linger {
        await Task { try? await Task.sleep(for: linger) }.value
      } else {
        await state.waitForRelease()
      }
      throw CancellationError()
    }
    await channel.send(.response(action: .appendText("next", tokenCount: 1)))
  }
}

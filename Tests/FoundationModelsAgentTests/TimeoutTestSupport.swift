import FoundationModelsAgentTestSupport

@testable import FoundationModelsAgent

/// Expires every timeout in `operation` once `model` has received a request.
func withTimeouts<Value>(
  expiringAfterRequestTo model: RecordedLanguageModel,
  operation: () async throws -> Value
) async rethrows -> Value {
  let untilRequested: @Sendable (Duration) async throws -> Void = { _ in
    while model.recorder.capturedTranscripts().isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
  }
  return try await FoundationModelsAgentTimeoutClock.$sleep.withValue(untilRequested) {
    try await operation()
  }
}

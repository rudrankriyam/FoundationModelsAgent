import Foundation
import FoundationModels
import FoundationModelsAgent

public actor FoundationModelsAgentMemoryCoordinator: AgentSessionPlugin {
  private static let memorySearchToolNames: Set<String> = [
    "foundationmodelsagent_search_memory",
    ["core", "agent_search_memory"].joined(),
  ]

  public nonisolated let identifier = "foundationmodelsagent.memory"
  public nonisolated let scope: FoundationModelsAgentMemoryScope
  public nonisolated let searchTool: FoundationModelsAgentMemorySearchTool
  public nonisolated let failurePolicies: FoundationModelsAgentPluginFailurePolicies

  public nonisolated var tools: [any Tool] { [searchTool] }

  private let store: any FoundationModelsAgentMemoryStore
  private let runtime: FoundationModelsAgentMemoryRuntime
  private let consolidator: (any FoundationModelsAgentMemoryConsolidator)?
  private let consolidationWorker: FoundationModelsAgentMemoryConsolidationWorker?
  private var consolidationGeneration: UInt64 = 0
  private var pendingEpisodeCaptures = 0
  private var episodeCaptureWaiters: [CheckedContinuation<Void, Never>] = []

  public init(
    scope: FoundationModelsAgentMemoryScope,
    store: any FoundationModelsAgentMemoryStore,
    disclosurePolicy: FoundationModelsAgentMemoryDisclosurePolicy,
    index: (any FoundationModelsAgentMemoryIndex)? = nil,
    consolidator: (any FoundationModelsAgentMemoryConsolidator)? = nil,
    approvalProvider: any FoundationModelsAgentMemoryApprovalProvider =
      DeferFoundationModelsAgentMemoryApprovalProvider(),
    retrievalConfiguration: FoundationModelsAgentMemoryRetrievalConfiguration = .default,
    failurePolicies: FoundationModelsAgentPluginFailurePolicies = .default,
    observers: [any FoundationModelsAgentMemoryObserver] = []
  ) {
    let runtime = FoundationModelsAgentMemoryRuntime(
      scope: scope,
      store: store,
      index: index,
      disclosurePolicy: disclosurePolicy,
      retrievalConfiguration: retrievalConfiguration,
      observers: observers
    )
    self.scope = scope
    self.store = store
    self.runtime = runtime
    self.searchTool = FoundationModelsAgentMemorySearchTool(runtime: runtime)
    self.consolidator = consolidator
    self.failurePolicies = failurePolicies
    if let consolidator {
      let worker = FoundationModelsAgentMemoryConsolidationWorker(
        scope: scope,
        store: store,
        consolidator: consolidator,
        approvalProvider: approvalProvider,
        runtime: runtime
      )
      self.consolidationWorker = worker
      Task { await worker.resume() }
    } else {
      self.consolidationWorker = nil
    }
  }

  public func prepare(for request: FoundationModelsAgentPluginRequest) async throws
    -> FoundationModelsAgentPluginPreparation
  {
    guard request.mode == .explicitModel,
      let query = request.contextQuery?.trimmingCharacters(in: .whitespacesAndNewlines),
      !query.isEmpty
    else {
      return .empty
    }

    var results = try await runtime.search(query: query)
    guard !results.isEmpty else { return .empty }
    await runtime.emit(
      .init(
        kind: .contextInjected,
        scope: scope,
        attributes: ["record_count": String(results.count)]
      )
    )
    results = try await runtime.stillDisclosable(results)
    guard !results.isEmpty else { return .empty }
    let context = await runtime.format(results)
    return FoundationModelsAgentPluginPreparation(
      contextBlocks: [
        FoundationModelsAgentContextBlock(
          id: FoundationModelsAgentMemoryContextFormatter.blockID(for: results),
          content: context,
          attributes: ["record_count": String(results.count)]
        )
      ],
      events: results.map {
        FoundationModelsAgentPluginEvent(
          name: "memory_retrieved",
          message: "FoundationModelsAgent memory record was selected for context.",
          attributes: ["record_id": $0.id.uuidString.lowercased()]
        )
      }
    )
  }

  public func didComplete(_ completion: FoundationModelsAgentPluginCompletion) async throws
    -> [FoundationModelsAgentPluginEvent]
  {
    guard let capture = Self.captureEpisode(from: completion) else { return [] }
    beginEpisodeCapture()
    defer { finishEpisodeCapture() }
    var episode = try FoundationModelsAgentMemoryRecord(
      scope: scope,
      kind: .episode,
      content: capture.content,
      source: FoundationModelsAgentMemorySource(
        kind: .conversation,
        runID: completion.runID,
        transcriptEntryIDs: capture.transcriptEntryIDs,
        assetReferences: capture.assetReferences,
        metadata: ["session_mode": completion.mode.rawValue]
      ),
      observedAt: Date(),
      authority: .assistantInference,
      confidence: 1,
      importance: 0.5,
      sensitivity: .personal,
      status: .active,
      retention: .persistent,
      indexState: runtime.hasIndex ? .pending : .notConfigured
    )
    let job = consolidator.map {
      _ in FoundationModelsAgentMemoryConsolidationJob(scope: scope, episodeID: episode.id)
    }
    try await store.saveEpisode(episode, enqueueing: job)
    episode = await runtime.indexAfterCanonicalWrite(episode)
    await runtime.emit(
      .init(kind: .episodePersisted, scope: scope, recordID: episode.id)
    )
    await consolidationWorker?.resume()
    return [
      FoundationModelsAgentPluginEvent(
        name: "memory_episode_persisted",
        message: "FoundationModelsAgent persisted the completed run as an episode.",
        attributes: ["record_id": episode.id.uuidString.lowercased()]
      )
    ]
  }

  public func didFail(_ failure: FoundationModelsAgentPluginFailure) async
    -> [FoundationModelsAgentPluginEvent]
  {
    []
  }

  @discardableResult
  public func remember(
    _ content: String,
    kind: FoundationModelsAgentMemoryKind = .fact,
    source: FoundationModelsAgentMemorySource = .init(kind: .application),
    authority: FoundationModelsAgentMemoryAuthority = .trustedApplication,
    confidence: Double = 1,
    importance: Double = 0.5,
    sensitivity: FoundationModelsAgentMemorySensitivity = .personal,
    validFrom: Date? = nil,
    validUntil: Date? = nil,
    retention: FoundationModelsAgentMemoryRetention = .persistent
  ) async throws -> FoundationModelsAgentMemoryRecord {
    let record = try FoundationModelsAgentMemoryRecord(
      scope: scope,
      kind: kind,
      content: content,
      source: source,
      validFrom: validFrom,
      validUntil: validUntil,
      authority: authority,
      confidence: confidence,
      importance: importance,
      sensitivity: sensitivity,
      retention: retention,
      indexState: runtime.hasIndex ? .pending : .notConfigured
    )
    return try await runtime.persist(record)
  }

  @discardableResult
  public func correct(
    recordIDs: [UUID],
    with content: String,
    kind: FoundationModelsAgentMemoryKind = .fact,
    source: FoundationModelsAgentMemorySource = .init(kind: .correction),
    confidence: Double = 1,
    importance: Double = 1,
    sensitivity: FoundationModelsAgentMemorySensitivity = .personal,
    validFrom: Date? = nil,
    validUntil: Date? = nil,
    retention: FoundationModelsAgentMemoryRetention = .persistent
  ) async throws -> FoundationModelsAgentMemoryRecord {
    let correction = try FoundationModelsAgentMemoryRecord(
      scope: scope,
      kind: kind,
      content: content,
      source: source,
      validFrom: validFrom,
      validUntil: validUntil,
      authority: .explicitUserCorrection,
      confidence: confidence,
      importance: importance,
      sensitivity: sensitivity,
      retention: retention,
      supersedes: recordIDs,
      indexState: runtime.hasIndex ? .pending : .notConfigured
    )
    try await store.applyCorrection(correction, superseding: recordIDs)
    for id in recordIDs {
      await runtime.removeDerivative(id: id)
      await runtime.emit(
        .init(
          kind: .recordSuperseded,
          scope: scope,
          recordID: id,
          attributes: ["superseded_by": correction.id.uuidString.lowercased()]
        )
      )
    }
    return await runtime.indexAfterCanonicalWrite(correction)
  }

  @discardableResult
  public func approve(_ candidateID: UUID) async throws -> FoundationModelsAgentMemoryRecord {
    try await runtime.approve(candidateID)
  }

  public func reject(_ candidateID: UUID, reason: String? = nil) async throws {
    try await runtime.reject(candidateID, reason: reason)
  }

  public func search(
    _ query: String,
    maximumResults: Int? = nil
  ) async throws -> [FoundationModelsAgentMemorySearchResult] {
    try await runtime.search(query: query, maximumResults: maximumResults)
  }

  public func pendingCandidates() async throws -> [FoundationModelsAgentMemoryCandidate] {
    try await store.candidates(in: scope, status: .pending)
  }

  public func consolidationFailures() async throws -> [FoundationModelsAgentMemoryConsolidationJob]
  {
    try await store.consolidationJobs(in: scope, statuses: [.failed])
  }

  public func retryFailedConsolidation() async throws {
    consolidationGeneration &+= 1
    try await consolidationWorker?.retryFailed()
  }

  public func resumeConsolidation() async {
    await consolidationWorker?.resume()
  }

  public func flush() async {
    while true {
      let generation = consolidationGeneration
      await waitForEpisodeCaptures()
      await consolidationWorker?.flush()
      await runtime.flushIndexRepairs()
      guard pendingEpisodeCaptures == 0, consolidationGeneration == generation else {
        continue
      }
      return
    }
  }

  public func forget(_ id: UUID, reason: String? = nil) async throws {
    let exportDirectories = try await store.exportDirectories(in: scope)
    _ = try await store.tombstone(id: id, in: scope, reason: reason)
    await runtime.emit(.init(kind: .recordTombstoned, scope: scope, recordID: id))
    await runtime.removeDerivative(id: id)
    for path in exportDirectories {
      try FoundationModelsAgentMemoryMarkdownExporter.remove(
        recordID: id,
        scope: scope,
        from: URL(fileURLWithPath: path)
      )
    }
  }

  public func purge(_ id: UUID) async throws {
    let exportDirectories = try await store.exportDirectories(in: scope)
    if try await store.record(id: id, in: scope) != nil {
      _ = try await store.tombstone(id: id, in: scope, reason: "hard_purge")
    }
    await runtime.removeDerivative(id: id)
    try await store.purge(id: id, in: scope)
    for path in exportDirectories {
      try FoundationModelsAgentMemoryMarkdownExporter.remove(
        recordID: id,
        scope: scope,
        from: URL(fileURLWithPath: path)
      )
    }
    await runtime.emit(.init(kind: .recordPurged, scope: scope, recordID: id))
  }

  public func purge() async throws {
    let exportDirectories = try await store.exportDirectories(in: scope)
    for record in try await store.records(in: scope) where record.status != .tombstoned {
      _ = try await store.tombstone(id: record.id, in: scope, reason: "scope_purge")
    }
    await runtime.removeAllDerivatives()
    for path in exportDirectories {
      try FoundationModelsAgentMemoryMarkdownExporter.removeAll(
        scope: scope,
        from: URL(fileURLWithPath: path)
      )
    }
    try await store.purge(scope: scope)
    await runtime.emit(.init(kind: .scopePurged, scope: scope))
  }

  public func rebuildIndexes() async throws {
    try await runtime.rebuildIndex()
  }

  @discardableResult
  public func exportMarkdown(
    to directory: URL,
    exportedAt: Date = Date(),
    configuration: FoundationModelsAgentMemoryMarkdownExportConfiguration = .default
  ) async throws -> FoundationModelsAgentMemoryMarkdownManifest {
    let directory = directory.standardizedFileURL
    try await store.registerExportDirectory(directory.path, in: scope)
    return try FoundationModelsAgentMemoryMarkdownExporter.export(
      records: try await store.records(in: scope),
      scope: scope,
      to: directory,
      exportedAt: exportedAt,
      configuration: configuration
    )
  }

  private func beginEpisodeCapture() {
    consolidationGeneration &+= 1
    pendingEpisodeCaptures += 1
  }

  private func finishEpisodeCapture() {
    pendingEpisodeCaptures -= 1
    guard pendingEpisodeCaptures == 0 else { return }
    let waiters = episodeCaptureWaiters
    episodeCaptureWaiters.removeAll()
    for waiter in waiters { waiter.resume() }
  }

  private func waitForEpisodeCaptures() async {
    guard pendingEpisodeCaptures > 0 else { return }
    await withCheckedContinuation { continuation in
      episodeCaptureWaiters.append(continuation)
    }
  }

  private static func captureEpisode(
    from completion: FoundationModelsAgentPluginCompletion
  ) -> EpisodeCapture? {
    var lines: [String] = []
    var entryIDs: [String] = []
    var assets: [String] = []
    var capturedResponse = false

    for entry in completion.transcriptEntries {
      switch entry {
      case .instructions, .reasoning:
        continue
      case .prompt(let prompt):
        entryIDs.append(prompt.id)
        let rendered = render(prompt.segments, assetReferences: &assets)
        if !rendered.isEmpty { lines.append("USER:\n\(rendered)") }
      case .toolCalls(let calls):
        let visibleCalls = calls.filter { !memorySearchToolNames.contains($0.toolName) }
        guard !visibleCalls.isEmpty else { continue }
        entryIDs.append(calls.id)
        for call in visibleCalls {
          lines.append("TOOL_CALL \(call.toolName):\n\(call.arguments.jsonString)")
        }
      case .toolOutput(let output):
        guard !memorySearchToolNames.contains(output.toolName) else { continue }
        entryIDs.append(output.id)
        let rendered = render(output.segments, assetReferences: &assets)
        if !rendered.isEmpty {
          lines.append("TOOL_OUTPUT \(output.toolName):\n\(rendered)")
        }
      case .response(let response):
        entryIDs.append(response.id)
        let rendered = render(
          response.segments,
          preservesReplayPlaceholders: TranscriptReplayMetadata.record(in: response.metadata)
            != nil,
          assetReferences: &assets
        )
        if !rendered.isEmpty {
          lines.append("ASSISTANT:\n\(rendered)")
          capturedResponse = true
        }
      default:
        continue
      }
    }

    if !capturedResponse {
      let fallback: String
      if case .string(let value) = completion.rawContent.kind {
        fallback = value
      } else {
        fallback = completion.rawContent.jsonString
      }
      if !fallback.isEmpty { lines.append("ASSISTANT:\n\(fallback)") }
    }

    let content = lines.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !content.isEmpty else { return nil }
    return EpisodeCapture(
      content: content,
      transcriptEntryIDs: entryIDs,
      assetReferences: Array(Set(assets)).sorted()
    )
  }

  private static func render(
    _ segments: [Transcript.Segment],
    preservesReplayPlaceholders: Bool = false,
    assetReferences: inout [String]
  ) -> String {
    segments.compactMap { segment -> String? in
      switch segment {
      case .text(let text):
        if preservesReplayPlaceholders, text.content.isEmpty {
          return "[provider segment id=\(text.id)]"
        }
        return text.content
      case .structure(let structure):
        return structure.content.jsonString
      case .attachment(let attachment):
        let reference: String
        switch attachment.content {
        case .image(let image):
          reference = image.url?.absoluteString ?? "attachment:\(attachment.id)"
        default:
          reference = "attachment:\(attachment.id)"
        }
        assetReferences.append(reference)
        return "[asset id=\(attachment.id) reference=\(reference)]"
      @unknown default:
        return nil
      }
    }.joined(separator: "\n")
  }
}

private struct EpisodeCapture: Sendable {
  let content: String
  let transcriptEntryIDs: [String]
  let assetReferences: [String]
}

actor FoundationModelsAgentMemoryRuntime {
  let scope: FoundationModelsAgentMemoryScope
  let hasIndex: Bool

  private let store: any FoundationModelsAgentMemoryStore
  private let index: (any FoundationModelsAgentMemoryIndex)?
  private let disclosurePolicy: FoundationModelsAgentMemoryDisclosurePolicy
  private let retrievalConfiguration: FoundationModelsAgentMemoryRetrievalConfiguration
  private let observers: [any FoundationModelsAgentMemoryObserver]
  private var indexRepairTasks: [UUID: Task<Void, Never>] = [:]

  init(
    scope: FoundationModelsAgentMemoryScope,
    store: any FoundationModelsAgentMemoryStore,
    index: (any FoundationModelsAgentMemoryIndex)?,
    disclosurePolicy: FoundationModelsAgentMemoryDisclosurePolicy,
    retrievalConfiguration: FoundationModelsAgentMemoryRetrievalConfiguration,
    observers: [any FoundationModelsAgentMemoryObserver]
  ) {
    self.scope = scope
    self.store = store
    self.index = index
    self.hasIndex = index != nil
    self.disclosurePolicy = disclosurePolicy
    self.retrievalConfiguration = retrievalConfiguration
    self.observers = observers
  }

  func persist(_ record: FoundationModelsAgentMemoryRecord) async throws
    -> FoundationModelsAgentMemoryRecord
  {
    try await store.save(record)
    return await indexAfterCanonicalWrite(record)
  }

  func approve(_ candidateID: UUID) async throws -> FoundationModelsAgentMemoryRecord {
    guard let candidate = try await store.candidate(id: candidateID, in: scope) else {
      throw FoundationModelsAgentMemoryError.candidateNotFound(candidateID)
    }
    guard candidate.status == .pending else {
      throw FoundationModelsAgentMemoryError.invalidCandidateDecision
    }
    guard let episode = try await store.record(id: candidate.sourceRecordID, in: scope) else {
      throw FoundationModelsAgentMemoryError.recordNotFound(candidate.sourceRecordID)
    }
    guard episode.isActive else {
      throw FoundationModelsAgentMemoryError.sourceRecordInactive(episode.id)
    }
    let draft = candidate.draft
    let record = try FoundationModelsAgentMemoryRecord(
      scope: scope,
      kind: draft.kind,
      content: draft.content,
      source: FoundationModelsAgentMemorySource(
        kind: .conversation,
        runID: episode.source.runID,
        transcriptEntryIDs: episode.source.transcriptEntryIDs,
        assetReferences: episode.source.assetReferences,
        metadata: ["candidate_id": candidate.id.uuidString.lowercased()]
      ),
      observedAt: episode.observedAt,
      validFrom: draft.validFrom,
      validUntil: draft.validUntil,
      authority: draft.authority,
      confidence: draft.confidence,
      importance: draft.importance,
      sensitivity: draft.sensitivity,
      indexState: hasIndex ? .pending : .notConfigured
    )
    try await store.approveCandidate(id: candidateID, as: record, in: scope)
    let indexed = await indexAfterCanonicalWrite(record)
    await emit(
      .init(
        kind: .candidateApproved,
        scope: scope,
        recordID: indexed.id,
        candidateID: candidateID
      )
    )
    return indexed
  }

  func reject(_ candidateID: UUID, reason: String?) async throws {
    try await store.rejectCandidate(id: candidateID, in: scope, reason: reason)
    await emit(.init(kind: .candidateRejected, scope: scope, candidateID: candidateID))
  }

  func indexAfterCanonicalWrite(
    _ record: FoundationModelsAgentMemoryRecord
  ) async -> FoundationModelsAgentMemoryRecord {
    guard let index else { return record }
    var updated = record
    do {
      try await index.upsert(record)
      updated.indexState = .indexed
      updated.updatedAt = Date()
      try await store.save(updated)
      await emit(.init(kind: .indexingRepaired, scope: scope, recordID: record.id))
    } catch {
      updated.indexState = .pending
      updated.updatedAt = Date()
      try? await store.save(updated)
      await emit(
        .init(
          kind: .indexingFailed,
          scope: scope,
          recordID: record.id,
          attributes: ["error_type": String(reflecting: Swift.type(of: error))]
        )
      )
      scheduleIndexRepair(recordID: record.id)
    }
    return updated
  }

  func search(
    query: String,
    maximumResults: Int? = nil
  ) async throws -> [FoundationModelsAgentMemorySearchResult] {
    let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else { return [] }
    let maximum = min(
      max(1, maximumResults ?? retrievalConfiguration.maximumRecords),
      retrievalConfiguration.maximumRecords
    )
    let overfetch = maximum * retrievalConfiguration.overfetchMultiplier
    await emit(
      .init(
        kind: .retrievalStarted,
        scope: scope,
        attributes: ["maximum_results": String(maximum)]
      )
    )

    var relevance: [UUID: Double] = [:]
    var disclosableIDs: Set<UUID> = []
    var candidateIDs: Set<UUID> = []
    // The store's lexical search first, then the optional index.
    let sources: [(any FoundationModelsAgentMemoryIndex)?] = index.map { [nil, $0] } ?? [nil]
    for source in sources {
      var limit = overfetch
      var previousCount = 0
      while true {
        let candidates: [FoundationModelsAgentMemorySearchCandidate]
        if let source {
          do {
            candidates = try await source.search(query: query, in: scope, limit: limit)
          } catch {
            await emit(
              .init(
                kind: .indexingFailed,
                scope: scope,
                attributes: [
                  "operation": "search",
                  "error_type": String(reflecting: Swift.type(of: error)),
                ]
              )
            )
            break
          }
        } else {
          candidates = try await store.lexicalSearch(query: query, in: scope, limit: limit)
        }
        let ids = Set(candidates.map(\.id))
        let unread = Array(ids.subtracting(candidateIDs))
        disclosableIDs.formUnion(try await disclosableRecords(ids: unread).map(\.id))
        candidateIDs.formUnion(ids)
        merge(candidates.filter { disclosableIDs.contains($0.id) }, into: &relevance)

        let (nextLimit, overflow) = limit.multipliedReportingOverflow(by: 4)
        guard ids.intersection(disclosableIDs).count < maximum, candidates.count >= limit,
          candidates.count > previousCount, !overflow
        else {
          break
        }
        previousCount = candidates.count
        limit = nextLimit
      }
    }

    // A record can be forgotten, purged or corrected while the searches above are suspended.
    let current = try await disclosableRecords(ids: Array(disclosableIDs))
    let results = current.map {
      FoundationModelsAgentMemorySearchResult(record: $0, relevance: relevance[$0.id, default: 0])
    }.sorted(by: Self.resultsBefore).prefix(maximum).map { $0 }

    await emit(
      .init(
        kind: .retrievalFiltered,
        scope: scope,
        attributes: [
          "candidate_count": String(candidateIDs.count),
          "filtered_count": String(candidateIDs.count - current.count),
        ]
      )
    )
    await emit(
      .init(
        kind: .retrievalCompleted,
        scope: scope,
        attributes: ["record_count": String(results.count)]
      )
    )
    return try await stillDisclosable(results)
  }

  /// Records can change while a slow observer handles an event.
  func stillDisclosable(_ results: [FoundationModelsAgentMemorySearchResult]) async throws
    -> [FoundationModelsAgentMemorySearchResult]
  {
    let currentIDs = Set(try await disclosableRecords(ids: results.map(\.id)).map(\.id))
    return results.filter { currentIDs.contains($0.id) }
  }

  private func disclosableRecords(ids: [UUID]) async throws -> [FoundationModelsAgentMemoryRecord] {
    let now = Date()
    return try await store.records(ids: ids, in: scope).filter {
      $0.status == .active && $0.isValid(at: now) && disclosurePolicy.allows($0.sensitivity)
    }
  }

  func format(_ results: [FoundationModelsAgentMemorySearchResult]) -> String {
    FoundationModelsAgentMemoryContextFormatter.format(
      results,
      maximumCharacters: retrievalConfiguration.maximumCharacters
    )
  }

  func removeDerivative(id: UUID) async {
    indexRepairTasks.removeValue(forKey: id)?.cancel()
    guard let index else { return }
    do {
      try await index.remove(id: id, in: scope)
    } catch {
      await emit(
        .init(
          kind: .indexingFailed,
          scope: scope,
          recordID: id,
          attributes: [
            "operation": "remove",
            "error_type": String(reflecting: Swift.type(of: error)),
          ]
        )
      )
    }
  }

  func removeAllDerivatives() async {
    for task in indexRepairTasks.values { task.cancel() }
    indexRepairTasks.removeAll()
    guard let index else { return }
    do {
      try await index.removeAll(in: scope)
    } catch {
      await emit(
        .init(
          kind: .indexingFailed,
          scope: scope,
          attributes: [
            "operation": "remove_all",
            "error_type": String(reflecting: Swift.type(of: error)),
          ]
        )
      )
    }
  }

  func rebuildIndex() async throws {
    guard let index else { return }
    for task in indexRepairTasks.values { task.cancel() }
    indexRepairTasks.removeAll()
    try await index.removeAll(in: scope)
    let now = Date()
    for record in try await store.records(in: scope)
    where record.status == .active && record.isValid(at: now) {
      do {
        try await index.upsert(record)
        try await store.updateIndexState(.indexed, for: record.id, in: scope)
        await emit(.init(kind: .indexingRepaired, scope: scope, recordID: record.id))
      } catch {
        try? await store.updateIndexState(.failed, for: record.id, in: scope)
        await emit(
          .init(
            kind: .indexingFailed,
            scope: scope,
            recordID: record.id,
            attributes: ["error_type": String(reflecting: Swift.type(of: error))]
          )
        )
      }
    }
  }

  func emit(_ event: FoundationModelsAgentMemoryEvent) async {
    for observer in observers {
      await observer.memoryDidEmit(event)
    }
  }

  func flushIndexRepairs() async {
    while !indexRepairTasks.isEmpty {
      let tasks = Array(indexRepairTasks.values)
      for task in tasks { await task.value }
    }
  }

  private func scheduleIndexRepair(recordID: UUID) {
    guard index != nil, indexRepairTasks[recordID] == nil else { return }
    indexRepairTasks[recordID] = Task { [weak self] in
      guard let self else { return }
      for attempt in 1...3 {
        if attempt > 1 {
          try? await Task.sleep(for: .milliseconds(250 * attempt))
        }
        guard !Task.isCancelled else { break }
        if await self.repairIndex(recordID: recordID, attempt: attempt) { break }
      }
      await self.finishIndexRepair(recordID: recordID)
    }
  }

  private func repairIndex(recordID: UUID, attempt: Int) async -> Bool {
    guard let index else { return true }
    do {
      guard let record = try await store.record(id: recordID, in: scope),
        record.status == .active,
        record.isValid(at: Date())
      else {
        return true
      }
      try await index.upsert(record)
      if Task.isCancelled {
        try? await index.remove(id: recordID, in: scope)
        return true
      }
      try await store.updateIndexState(.indexed, for: recordID, in: scope)
      await emit(
        .init(
          kind: .indexingRepaired,
          scope: scope,
          recordID: recordID,
          attributes: ["attempt": String(attempt)]
        )
      )
      return true
    } catch {
      if attempt == 3 {
        try? await store.updateIndexState(.failed, for: recordID, in: scope)
      }
      await emit(
        .init(
          kind: .indexingFailed,
          scope: scope,
          recordID: recordID,
          attributes: [
            "attempt": String(attempt),
            "terminal": String(attempt == 3),
            "error_type": String(reflecting: Swift.type(of: error)),
          ]
        )
      )
      return false
    }
  }

  private func finishIndexRepair(recordID: UUID) {
    indexRepairTasks.removeValue(forKey: recordID)
  }

  private func merge(
    _ candidates: [FoundationModelsAgentMemorySearchCandidate],
    into relevance: inout [UUID: Double]
  ) {
    for (index, candidate) in candidates.enumerated() {
      let reciprocalRank = 1 / Double(index + 1)
      relevance[candidate.id] = max(relevance[candidate.id, default: 0], reciprocalRank)
    }
  }

  private static func resultsBefore(
    _ lhs: FoundationModelsAgentMemorySearchResult,
    _ rhs: FoundationModelsAgentMemorySearchResult
  ) -> Bool {
    if lhs.relevance != rhs.relevance { return lhs.relevance > rhs.relevance }
    if lhs.record.authority.rank != rhs.record.authority.rank {
      return lhs.record.authority.rank > rhs.record.authority.rank
    }
    if lhs.record.observedAt != rhs.record.observedAt {
      return lhs.record.observedAt > rhs.record.observedAt
    }
    return lhs.id.uuidString < rhs.id.uuidString
  }
}

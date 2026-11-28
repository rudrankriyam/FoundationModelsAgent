import CryptoKit
import Foundation
import FoundationModels

public struct FoundationModelsAgentCheckpoint: Codable, Sendable {
  public static let currentFormatVersion = 1

  public let formatVersion: Int
  public let savedAt: Date
  public let compatibilityRevision: String
  public let transcript: Transcript

  public init(
    formatVersion: Int = Self.currentFormatVersion,
    savedAt: Date = Date(),
    compatibilityRevision: String,
    transcript: Transcript
  ) {
    self.formatVersion = formatVersion
    self.savedAt = savedAt
    self.compatibilityRevision = compatibilityRevision
    self.transcript = transcript
  }
}

public protocol FoundationModelsAgentCheckpointStore: Sendable {
  func loadCheckpoint(for key: String) async throws -> FoundationModelsAgentCheckpoint?
  func saveCheckpoint(_ checkpoint: FoundationModelsAgentCheckpoint, for key: String) async throws
  func removeCheckpoint(for key: String) async throws
}

public enum FoundationModelsAgentFileCheckpointTypeErasurePolicy: Sendable {
  /// Reject content that Foundation Models cannot restore with concrete Swift types.
  case rejectLossyContent
  /// Allow Foundation Models to decode custom content into erased representations.
  case allowFoundationModelsTypeErasure
}

public enum FoundationModelsAgentCheckpointStoreError: Error, LocalizedError, Sendable {
  case customSegmentRequiresRehydration(entryID: String)
  case typedMetadataRequiresRehydration(entryID: String)
  case unsupportedTranscriptEntry

  public var errorDescription: String? {
    switch self {
    case .customSegmentRequiresRehydration(let entryID):
      "Checkpoint entry '\(entryID)' contains a custom segment that requires a rehydration codec."
    case .typedMetadataRequiresRehydration(let entryID):
      "Checkpoint entry '\(entryID)' contains typed metadata that cannot be restored losslessly."
    case .unsupportedTranscriptEntry:
      "The checkpoint contains a transcript entry this FoundationModelsAgent version cannot validate."
    }
  }
}

public actor InMemoryCheckpointStore: FoundationModelsAgentCheckpointStore {
  private var checkpoints: [String: FoundationModelsAgentCheckpoint]

  public init(checkpoints: [String: FoundationModelsAgentCheckpoint] = [:]) {
    self.checkpoints = checkpoints
  }

  public func loadCheckpoint(for key: String) -> FoundationModelsAgentCheckpoint? {
    checkpoints[key]
  }

  public func saveCheckpoint(_ checkpoint: FoundationModelsAgentCheckpoint, for key: String) {
    checkpoints[key] = checkpoint
  }

  public func removeCheckpoint(for key: String) {
    checkpoints.removeValue(forKey: key)
  }
}

public actor FileCheckpointStore: FoundationModelsAgentCheckpointStore {
  private static let currentFilenameSuffix = "foundationmodelsagent-transcript.json"
  private static let legacyFilenameSuffix = ["core", "agent-transcript.json"].joined()

  private let directory: URL
  private let fileManager: FileManager
  private let encoder: JSONEncoder
  private let decoder: JSONDecoder
  private let typeErasurePolicy: FoundationModelsAgentFileCheckpointTypeErasurePolicy

  public init(
    directory: URL,
    fileManager: FileManager = .default,
    typeErasurePolicy: FoundationModelsAgentFileCheckpointTypeErasurePolicy = .rejectLossyContent
  ) {
    self.directory = directory
    self.fileManager = fileManager
    self.encoder = JSONEncoder()
    self.decoder = JSONDecoder()
    self.typeErasurePolicy = typeErasurePolicy
    encoder.outputFormatting = [.sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    decoder.dateDecodingStrategy = .iso8601
  }

  public func loadCheckpoint(for key: String) throws -> FoundationModelsAgentCheckpoint? {
    let currentURL = fileURL(for: key, filenameSuffix: Self.currentFilenameSuffix)
    let legacyURL = fileURL(for: key, filenameSuffix: Self.legacyFilenameSuffix)

    if fileManager.fileExists(atPath: currentURL.path) {
      do {
        return try decodeCheckpoint(at: currentURL).checkpoint
      } catch {
        guard fileManager.fileExists(atPath: legacyURL.path) else {
          throw error
        }
      }
    }

    guard fileManager.fileExists(atPath: legacyURL.path) else {
      return nil
    }

    let (checkpoint, data) = try decodeCheckpoint(at: legacyURL)
    try data.write(to: currentURL, options: .atomic)
    try fileManager.removeItem(at: legacyURL)
    return checkpoint
  }

  public func saveCheckpoint(_ checkpoint: FoundationModelsAgentCheckpoint, for key: String) throws
  {
    try validateForFilePersistence(checkpoint)
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    let data = try encoder.encode(checkpoint)
    try data.write(
      to: fileURL(for: key, filenameSuffix: Self.currentFilenameSuffix),
      options: .atomic
    )

    let legacyURL = fileURL(for: key, filenameSuffix: Self.legacyFilenameSuffix)
    if fileManager.fileExists(atPath: legacyURL.path) {
      try fileManager.removeItem(at: legacyURL)
    }
  }

  public func removeCheckpoint(for key: String) throws {
    for filenameSuffix in [Self.currentFilenameSuffix, Self.legacyFilenameSuffix] {
      let url = fileURL(for: key, filenameSuffix: filenameSuffix)
      if fileManager.fileExists(atPath: url.path) {
        try fileManager.removeItem(at: url)
      }
    }
  }

  private func fileURL(for key: String, filenameSuffix: String) -> URL {
    let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    return directory.appending(
      path: "\(digest).\(filenameSuffix)", directoryHint: .notDirectory)
  }

  private func decodeCheckpoint(
    at url: URL
  ) throws -> (checkpoint: FoundationModelsAgentCheckpoint, data: Data) {
    let data = try Data(contentsOf: url)
    let checkpoint = try decoder.decode(FoundationModelsAgentCheckpoint.self, from: data)
    try validateForFilePersistence(checkpoint)
    return (checkpoint, data)
  }

  private func validateForFilePersistence(_ checkpoint: FoundationModelsAgentCheckpoint) throws {
    guard case .rejectLossyContent = typeErasurePolicy else {
      return
    }

    for entry in checkpoint.transcript {
      switch entry {
      case .instructions(let instructions):
        try validate(segments: instructions.segments, entryID: instructions.id)
      case .prompt(let prompt):
        try validate(segments: prompt.segments, entryID: prompt.id)
      case .toolCalls:
        continue
      case .toolOutput(let output):
        try validate(segments: output.segments, entryID: output.id)
      case .response(let response):
        try validate(segments: response.segments, entryID: response.id)
      case .reasoning(let reasoning):
        try validate(segments: reasoning.segments, entryID: reasoning.id)
      default:
        #if canImport(FoundationModels, _version: 2.1)
          if #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, tvOS 27.2, *),
            case .data = entry
          {
            continue
          }
        #endif
        throw FoundationModelsAgentCheckpointStoreError.unsupportedTranscriptEntry
      }
    }
  }

  private func validate(segments: [Transcript.Segment], entryID: String) throws {
    for segment in segments {
      switch segment {
      case .text, .structure, .attachment:
        continue
      @unknown default:
        throw FoundationModelsAgentCheckpointStoreError.customSegmentRequiresRehydration(
          entryID: entryID)
      }
    }
  }
}

public enum FoundationModelsAgentTranscriptRetention: Sendable {
  case complete
  case latestHistoryEntries(Int)
  case custom(@Sendable (Transcript) async throws -> Transcript)

  func validate() throws {
    if case .latestHistoryEntries(let count) = self, count < 0 {
      throw FoundationModelsAgentError.invalidHistoryLimit(count)
    }
  }

  func prepareForPersistence(_ transcript: Transcript) async throws -> Transcript {
    switch self {
    case .complete:
      return transcript
    case .latestHistoryEntries(let count):
      guard transcript.history.count > count else {
        return transcript
      }
      var retained = transcript
      let completeTurns = Self.completeTurns(in: transcript.history)
      var retainedTurns: [[Transcript.Entry]] = []
      var retainedCount = 0
      for turn in completeTurns.reversed() {
        guard retainedCount + turn.count <= count else {
          break
        }
        retainedTurns.append(turn)
        retainedCount += turn.count
      }
      retained.history.replaceSubrange(
        retained.history.indices, with: retainedTurns.reversed().flatMap { $0 }
      )
      return retained
    case .custom(let transform):
      let retained = try await transform(transcript)
      try TranscriptReplayMetadata.validateRewrite(from: transcript, to: retained)
      return retained
    }
  }

  private static func completeTurns(
    in history: Transcript.HistoryView
  ) -> [[Transcript.Entry]] {
    var turns: [[Transcript.Entry]] = []
    var current: [Transcript.Entry] = []

    for entry in history {
      if case .prompt = entry {
        if !current.isEmpty {
          turns.append(current)
        }
        current = [entry]
      } else if !current.isEmpty {
        current.append(entry)
      }
    }
    if !current.isEmpty {
      turns.append(current)
    }
    return turns
  }
}

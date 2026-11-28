import Foundation
import FoundationModels

package enum TranscriptReplayMetadata {
  package static func record(in metadata: [String: GeneratedContent]) -> String? {
    guard case .string(let record) = metadata["claude.content"]?.kind, !record.isEmpty else {
      return nil
    }
    return record
  }

  static func hasOpaqueResponseBlocks(in metadata: [String: GeneratedContent]) -> Bool {
    guard let record = record(in: metadata) else { return false }
    guard let decoded = try? JSONDecoder().decode(StoredRecord.self, from: Data(record.utf8)) else {
      return true
    }
    return decoded.blocks.contains { $0.block.type != "text" }
  }

  static func validateRewrite(
    from original: some Sequence<Transcript.Entry>,
    to replacement: some Sequence<Transcript.Entry>
  ) throws {
    let originalEntries = Dictionary(grouping: entries(in: original).enumerated()) {
      $0.element.record
    }
    var lastOriginalIndex = -1
    for entry in entries(in: replacement) {
      guard let originals = originalEntries[entry.record] else { continue }
      guard
        let match = originals.first(where: {
          $0.offset > lastOriginalIndex && $0.element == entry
        })
      else {
        throw FoundationModelsAgentError.invalidContextTransform(
          "A rewritten or reordered transcript entry must clear or rebuild its provider replay metadata."
        )
      }
      lastOriginalIndex = match.offset
    }
  }

  private struct StoredRecord: Decodable {
    let blocks: [Item]

    struct Item: Decodable {
      let block: Block
    }

    struct Block: Decodable {
      let type: String
    }
  }

  private enum Content: Equatable {
    case response([Transcript.Segment])
    case reasoning([Transcript.Segment], Data?)
    case toolCall(id: String, name: String, arguments: String)
  }

  private struct Entry: Equatable {
    let record: String
    let content: Content
  }

  private static func entries(in entries: some Sequence<Transcript.Entry>) -> [Entry] {
    var records: [Entry] = []
    for entry in entries {
      switch entry {
      case .response(let response):
        if let record = record(in: response.metadata) {
          records.append(Entry(record: record, content: .response(response.segments)))
        }
      case .reasoning(let reasoning):
        if let record = record(in: reasoning.metadata) {
          records.append(
            Entry(record: record, content: .reasoning(reasoning.segments, reasoning.signature)))
        }
      case .toolCalls(let calls):
        for call in calls {
          if let record = record(in: call.metadata) {
            records.append(
              Entry(
                record: record,
                content: .toolCall(
                  id: call.id, name: call.toolName, arguments: call.arguments.jsonString)
              ))
          }
        }
      default:
        continue
      }
    }
    return records
  }
}

import Foundation

/// Physical documents sharing an extracted text. Snippets retain their own document and page.
public struct DocumentHitGroup: Identifiable, Sendable {
    public let id: String
    public let primary: ChunkSearchResult
    public let copies: [ChunkSearchResult]
    public let hits: [String: [ChunkSearchResult]]

    public static func make(_ results: [ChunkSearchResult]) -> [Self] {
        var docs: [String: [ChunkSearchResult]] = [:]
        var order: [String] = []
        var seen: Set<String> = []
        for hit in results where seen.insert(hit.id + "|" + hit.variantType).inserted {
            if docs[hit.documentId] == nil { order.append(hit.documentId) }
            docs[hit.documentId, default: []].append(hit)
        }
        var keys: [String] = []
        var groups: [String: [String]] = [:]
        for id in order {
            let hashes = Set((docs[id] ?? []).compactMap(\.documentTextHash).filter { !$0.isEmpty })
            // Multiple matching text variants do not identify one content-equivalent file.
            let key = hashes.count == 1 ? "hash:" + hashes.first! : "doc:" + id
            if groups[key] == nil { keys.append(key) }
            groups[key, default: []].append(id)
        }
        return keys.compactMap { key in
            guard let ids = groups[key], let id = ids.first, let primary = docs[id]?.first else { return nil }
            return Self(id: key, primary: primary, copies: ids.dropFirst().compactMap { docs[$0]?.first },
                        hits: Dictionary(uniqueKeysWithValues: ids.map { ($0, docs[$0] ?? []) }))
        }
    }
}

import Foundation
import SQLite

public enum DocumentDescriptionSource: String, Sendable {
    case notes = "document_note"
    case image = "image_description"
}

public struct DocumentImageDescription: Equatable, Sendable {
    public let text: String
    public let method: String
    public let sourceFileHash: String

    public init(text: String, method: String, sourceFileHash: String) {
        self.text = text
        self.method = method
        self.sourceFileHash = sourceFileHash
    }
}

extension DocumentIndexStore {
    public func imageDescription(documentId: String) throws -> DocumentImageDescription? {
        let db = try db()
        guard try db.scalar("SELECT 1 FROM sqlite_master WHERE name = 'document_image_descriptions'") != nil else { return nil }
        return try Self.firstRow(db, """
            SELECT content, method, source_file_hash FROM document_image_descriptions WHERE document_id = ?
            """, [documentId]) { row in
            DocumentImageDescription(text: row.string(0) ?? "", method: row.string(1) ?? "", sourceFileHash: row.string(2) ?? "")
        }
    }

    public func saveImageDescription(_ record: DocumentImageDescription, documentId: String,
                                     sourceURL: URL, mutationGuard: DocumentIndexMutationGuard) throws {
        let content = record.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { throw DocumentIndexError.invalidArgument("Описание изображения пустое.") }
        let before = DocumentSourceRevision(following: sourceURL)
        guard before != nil, try DocumentSourceRevision.fingerprint(sourceURL) == record.sourceFileHash,
              before == DocumentSourceRevision(following: sourceURL) else {
            throw DocumentIndexError.invalidArgument("Изображение изменилось. Подготовьте описание заново.")
        }
        try write { db in
            try validateMutation(mutationGuard, db: db)
            guard let document = try Self.document(db, id: documentId) else {
                throw DocumentIndexError.notFound("документ \(documentId)")
            }
            let location = try resolvedLocation(for: document)
            guard location.isOriginalAvailable,
                  location.fileURL.resolvingSymlinksInPath().standardizedFileURL.path == sourceURL.resolvingSymlinksInPath().standardizedFileURL.path,
                  before == DocumentSourceRevision(following: sourceURL) else {
                throw DocumentIndexError.invalidArgument("Исходное изображение изменилось или переместилось.")
            }
            try db.run("""
                INSERT INTO document_image_descriptions(document_id, content, method, source_file_hash, updated_at_iso)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(document_id) DO UPDATE SET content = excluded.content,
                    method = excluded.method, source_file_hash = excluded.source_file_hash, updated_at_iso = excluded.updated_at_iso
                """, documentId, content, record.method, record.sourceFileHash, Self.iso(Date()))
            if document.locationKind == .external {
                try Self.rememberExternalDirectory(db, file: sourceURL, documentID: documentId)
            }
            try validateMutation(mutationGuard, db: db)
        }
    }

    /// Finder text-search results from descriptions. They do not participate in text variants or embeddings.
    public func searchDocumentDescriptions(query: String, scope: SearchScope, limit: Int) throws -> [ChunkSearchResult] {
        let stems = RussianTextNormalizer.queryStems(from: query)
        guard !stems.isEmpty, limit > 0 else { return [] }
        let db = try db()
        guard try db.scalar("SELECT 1 FROM sqlite_master WHERE name = 'document_descriptions_fts'") != nil else { return [] }
        let area = ScopeSQL(scope: scope, includeCaseLinks: try currentCapabilities().supportsExplicitCaseDocuments)
        var result: [ChunkSearchResult] = []
        var seen: Set<String> = []
        for mode in DocumentSearchMatchMode.ftsCascade where result.count < limit {
            let match = DocumentSearchQuery.matchExpression(stems: stems, mode: mode)
            guard !match.isEmpty else { continue }
            let rows = try Self.allRows(db, """
                \(area.withClause)SELECT \(Self.documentColumns),
                    highlight(document_descriptions_fts, 0, char(1), char(2)),
                    highlight(document_descriptions_fts,
                        (SELECT cid FROM pragma_table_info('document_descriptions_fts') WHERE name = 'image'), char(1), char(2)),
                    m.notes, i.content
                FROM document_descriptions_fts JOIN documents d ON d.rowid = document_descriptions_fts.rowid
                LEFT JOIN document_user_metadata m ON m.document_id = d.id
                LEFT JOIN document_image_descriptions i ON i.document_id = d.id
                WHERE document_descriptions_fts MATCH ? AND \(area.predicate)
                ORDER BY rank, d.id LIMIT ?
                """, area.cteBindings + ["{notes image}: (\(match))"] + area.predicateBindings + [Int64(limit)]) { row in
                (try Self.parseDocument(row), [row.string(16), row.string(17)], [row.string(18), row.string(19)])
            }
            for (document, highlights, originals) in rows {
                for (index, source) in [DocumentDescriptionSource.notes, .image].enumerated() {
                    guard result.count < limit, highlights[index]?.contains("\u{1}") == true,
                          let content = originals[index] else { continue }
                    let id = "\(source.rawValue):\(document.id)"
                    guard seen.insert(id).inserted else { continue }
                    let location = try resolvedLocation(for: document)
                    result.append(ChunkSearchResult(id: id, chunkId: id, documentId: document.id, fileURL: location.fileURL,
                        fileName: document.fileName, relativePath: document.relativePath ?? document.absolutePath ?? document.fileName,
                        variantType: source.rawValue, documentTextHash: nil, content: content, utf16Start: 0,
                        utf16End: content.utf16.count, pageNumber: nil, score: 0, source: .lexical))
                }
            }
        }
        return result
    }
}

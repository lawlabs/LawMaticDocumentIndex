import Foundation
import SQLite

public struct IndexedDocumentReading: Sendable {
    public let document: IndexedDocument
    public let variant: TextVariantRecord?
    public let content: String?
    public let pages: [TextPageRange]
    public let extraction: ExtractionState?
    public let notes: String?
    public let imageDescription: DocumentImageDescription?

    public func text(on page: Int?) -> String? {
        guard let page else { return content }
        guard let content, let range = pages.first(where: { $0.pageNumber == page }) else { return nil }
        return DocumentIndexStore.slice(content, utf16Start: range.utf16Start, utf16End: range.utf16End)
    }
}

/// A portable excerpt. Local identifiers and fingerprints are for verifying citations.
public struct IndexedChatExcerpt: Equatable, Sendable {
    public let documentID: String
    public let generation: String?
    public let policy: String
    public let variant: String
    public let sourceHash: String?
    public let variantHash: String
    public let name: String
    public let text: String
    public let page: Int?
    public let availablePages: [Int]
}

extension DocumentIndexStore {
    private func pageRanges(documentID: String, variant: String, hash: String) throws -> [TextPageRange] {
        let pages: [TextPageRange] = try Self.allRows(try db(), """
            SELECT p.page_number, p.utf16_start, p.utf16_end FROM variant_pages p
            JOIN text_variants v ON v.id = p.variant_id
            WHERE v.document_id = ? AND v.variant_type = ? AND v.text_hash = ? AND v.is_current = 1
            ORDER BY p.page_number
            """, [documentID, variant, hash]) { row in
                guard let page = row.int(0), let start = row.int(1), let end = row.int(2), start >= 0, end >= start else {
                    throw DocumentIndexError.invalidArgument("Повреждены координаты страницы в индексе.")
                }
                return TextPageRange(pageNumber: page, utf16Start: start, utf16End: end)
            }
        return pages.isEmpty ? try textPages(hash: hash) : pages
    }

    func locatePages(_ hits: [ChunkSearchResult], query: String?) throws -> [ChunkSearchResult] {
        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines)
        let stems = Set(trimmed.map(RussianTextNormalizer.queryStems(from:)) ?? [])
        var cache: [String: [TextPageRange]] = [:]
        return try hits.map { original in
            var hit = original
            guard let hash = hit.documentTextHash else { return hit }
            let key = hit.documentId + "|" + hit.variantType
            let pages: [TextPageRange]
            if let cached = cache[key] { pages = cached }
            else {
                pages = try pageRanges(documentID: hit.documentId, variant: hit.variantType, hash: hash)
                cache[key] = pages
            }
            var start = hit.utf16Start
            var end = hit.utf16End
            if let trimmed, !trimmed.isEmpty {
                guard let match = RussianTextNormalizer.matchRange(in: hit.content, query: trimmed, stems: stems) else {
                    hit.pageNumber = nil // A match in the filename has no physical page.
                    return hit
                }
                start += match.location
                end = start + match.length
            }
            if !pages.isEmpty {
                let overlapping = pages.filter { $0.utf16Start < end && start < $0.utf16End }
                hit.pageNumber = overlapping.first?.pageNumber
                hit.lastPageNumber = overlapping.last?.pageNumber
            }
            return hit
        }
    }

    private func requireDocument(_ id: String, in scope: SearchScope) throws -> IndexedDocument {
        let area = ScopeSQL(scope: scope, includeCaseLinks: try currentCapabilities().supportsExplicitCaseDocuments)
        guard try db().scalar(area.withClause + "SELECT 1 FROM documents d WHERE d.id = ? AND " + area.predicate,
                              area.cteBindings + [id] + area.predicateBindings) != nil,
              let record = try document(id: id) else { throw DocumentIndexError.notFound("документ в выбранной области") }
        return record
    }

    public func reading(documentID: String, in scope: SearchScope, type: TextVariantType = .original) throws -> IndexedDocumentReading {
        var value: IndexedDocumentReading!
        try db().transaction(.deferred) {
            let record = try requireDocument(documentID, in: scope)
            let variant = try textVariant(documentId: documentID, type: type).flatMap { $0.isCurrent ? $0 : nil }
            value = try IndexedDocumentReading(document: record, variant: variant,
                content: variant.flatMap { try textContent(hash: $0.textHash) },
                pages: variant.map { try pageRanges(documentID: documentID, variant: type.rawValue, hash: $0.textHash) } ?? [],
                extraction: extractionState(documentId: documentID), notes: documentUserMetadata(documentId: documentID)?.notes,
                imageDescription: imageDescription(documentId: documentID))
        }
        return value
    }

    public func chatExcerpt(documentID: String, in scope: SearchScope, page: Int? = nil) throws -> IndexedChatExcerpt {
        var value: IndexedChatExcerpt!
        try db().transaction(.deferred) {
            let record = try requireDocument(documentID, in: scope)
            let metadata = try documentUserMetadata(documentId: documentID)
            let policy = metadata?.confidentiality ?? "public"
            var pages: [TextPageRange] = []
            let text: String
            let type: String
            let name: String
            var sourceHash: String?
            let variantHash: String
            switch policy {
            case "public":
                guard let variant = try textVariant(documentId: documentID, type: .original), variant.isCurrent,
                      let content = try textContent(hash: variant.textHash) else {
                    throw DocumentIndexError.invalidArgument("В индексе нет актуального исходного текста.")
                }
                variantHash = variant.textHash
                sourceHash = variant.textHash
                text = content
                type = "original"
                name = record.fileName
                pages = try pageRanges(documentID: documentID, variant: type, hash: variant.textHash)
            case "restricted":
                guard let source = try textVariant(documentId: documentID, type: .original), source.isCurrent,
                      let copy = try textVariant(documentId: documentID, type: .anonymized), copy.isCurrent,
                      copy.sourceVariantId == source.id,
                      let (run, _) = try latestAnonymizationRun(documentId: documentID), run.status == "reviewed",
                      run.sourceTextVariantId == source.id, run.resultTextVariantId == copy.id,
                      let data = run.rulesJSON?.data(using: .utf8),
                      let rules = try? JSONDecoder().decode([String: String].self, from: data),
                      rules["source_hash"] == source.textHash, rules["copy_hash"] == copy.textHash,
                      let prepared = rules["transport_text"], rules["transport_hash"] == Self.textHash(of: prepared) else {
                    throw DocumentIndexError.invalidArgument("Подтвердите обезличенную копию в актуальной версии Finder.")
                }
                sourceHash = source.textHash
                variantHash = copy.textHash
                text = prepared
                type = "anonymized"
                name = "Обезличенный документ"
                if rules["transport_hash"] == copy.textHash {
                    pages = try pageRanges(documentID: documentID, variant: type, hash: copy.textHash)
                }
            case "confidential":
                text = metadata?.notes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                variantHash = Self.textHash(of: text)
                type = DocumentDescriptionSource.notes.rawValue
                name = "Описание документа"
            default:
                throw DocumentIndexError.invalidArgument("Передача документа в ИИ запрещена.")
            }
            var excerpt = text
            if let page {
                guard let range = pages.first(where: { $0.pageNumber == page }) else {
                    throw DocumentIndexError.invalidArgument("В этом варианте текста нет выбранной страницы.")
                }
                excerpt = Self.slice(text, utf16Start: range.utf16Start, utf16End: range.utf16End)
            }
            guard !excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DocumentIndexError.invalidArgument("Разрешённый текст для передачи в ИИ отсутствует.")
            }
            value = try IndexedChatExcerpt(documentID: documentID, generation: indexGeneration(), policy: policy,
                variant: type, sourceHash: sourceHash, variantHash: variantHash, name: name, text: excerpt, page: page,
                availablePages: pages.map(\.pageNumber))
        }
        return value
    }
}

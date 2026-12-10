import Foundation
import Testing
@testable import LawMaticDocumentIndex

@Test("A closed Finder snapshot retains physical pages, scoped notes and physical copies")
func portableDocumentWindow() async throws {
    let db = TemporaryDatabase()
    let writer = try await db.openWriter()
    let root = try await writer.registerWorkspaceRoot(name: "Work", localPath: db.directoryURL.path)
    let prefix = "😀 Первая страница\n"
    let text = prefix + "Обязательство 89376"
    let boundary = prefix.utf16.count
    let pages = [TextPageRange(pageNumber: 1, utf16Start: 0, utf16End: boundary),
                 TextPageRange(pageNumber: 2, utf16Start: boundary, utf16End: text.utf16.count)]
    var ids: [String] = []
    for path in ["A/first.pdf", "A/copy.pdf", "B/outside.pdf"] {
        let doc = try await writer.upsertWorkspaceDocument(workspaceRootId: root.id, relativePath: path,
            fileSize: 1, fileModifiedAt: .now, fileHash: nil)
        ids.append(doc.id)
        _ = try await writer.attachText(documentId: doc.id, content: text, pages: pages)
        _ = try await writer.upsertDocumentUserMetadata(.init(documentId: doc.id, notes: "неустойка"))
    }
    // Identical contents may have different physical pagination.
    let copy = try #require(try await writer.textVariant(documentId: ids[1], type: .original))
    try db.rawConnection(readonly: false).run("INSERT INTO variant_pages VALUES (?, 7, 0, ?)", copy.id, Int64(text.utf16.count))
    await writer.close()
    let reader = try await db.openReader()
    let search = DocumentIndexSearch(store: reader)
    let scope = SearchScope.folderPath(workspaceRootId: root.id, relativePath: "A", recursive: true)
    for word in ["89376", "обязательствами", "обяза 89376"] {
        let response = try await search.searchDocuments(.init(query: word, scope: scope, limit: 1))
        let group = try #require(DocumentHitGroup.make(response.results).first)
        #expect(group.copies.count == 1)
        #expect(group.hits[ids[0]]?.first?.pageNumber == 2)
        #expect(group.hits[ids[1]]?.first?.pageNumber == 7)
    }
    let content = try await reader.reading(documentID: ids[0], in: scope)
    #expect(content.text(on: 2) == "Обязательство 89376")
    let notes = try await search.searchDocuments(.init(query: "неустойка", scope: scope))
    #expect(Set(notes.results.map(\.documentId)) == Set(ids.prefix(2)))
    #expect(notes.results.allSatisfy { $0.variantType == "document_note" })
    #expect(try await search.searchDocuments(.init(query: "неустойка", scope: scope, variantFilter: .anonymized)).results.isEmpty)
    await #expect(throws: DocumentIndexError.self) { try await reader.reading(documentID: ids[2], in: scope) }
    let chunk = try #require(try await reader.chunks(textHash: copy.textHash).first)
    let hydrated = try await reader.hydrateChunks(matches: [.init(chunkRowid: chunk.rowid, score: 1)], scope: scope)
    #expect(hydrated.first(where: { $0.documentId == ids[0] })?.lastPageNumber == 2)
}

@Test("Chat accepts only the current reviewed export or the permitted description")
func reviewedChatExcerpt() async throws {
    let db = TemporaryDatabase()
    let store = try await db.openWriter()
    let doc = try await store.upsertExternalDocument(absolutePath: "/tmp/synthetic.pdf", fileSize: 1,
        fileModifiedAt: .now, fileHash: nil)
    let source = try await store.attachText(documentId: doc.id, content: "Частное имя")
    let scope = SearchScope.documents(ids: [doc.id])
    #expect(try await store.chatExcerpt(documentID: doc.id, in: scope).text == "Частное имя")
    func policy(_ value: String) async throws {
        _ = try await store.upsertDocumentUserMetadata(.init(documentId: doc.id, notes: "Описание", confidentiality: value))
    }
    try await policy("restricted")
    await #expect(throws: DocumentIndexError.self) { try await store.chatExcerpt(documentID: doc.id, in: scope) }
    let copy = "Метка"
    let transport = "Лицо 1"
    let fields = ["source_hash": source.text.textHash, "copy_hash": DocumentIndexStore.textHash(of: copy),
                  "transport_text": transport, "transport_hash": DocumentIndexStore.textHash(of: transport)]
    let rules = String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
    _ = try await store.saveAnonymization(content: copy,
        run: .init(documentId: doc.id, status: "reviewed", rulesJSON: rules), entities: [], occurrences: [],
        expectedSourceTextHash: source.text.textHash)
    let excerpt = try await store.chatExcerpt(documentID: doc.id, in: scope)
    #expect(excerpt.text == transport && excerpt.name != doc.fileName && excerpt.variant == "anonymized")
    _ = try await store.attachText(documentId: doc.id, content: "Другая редакция")
    await #expect(throws: DocumentIndexError.self) { try await store.chatExcerpt(documentID: doc.id, in: scope) }
    try await policy("confidential")
    #expect(try await store.chatExcerpt(documentID: doc.id, in: scope).text == "Описание")
    try await policy("secret")
    await #expect(throws: DocumentIndexError.self) { try await store.chatExcerpt(documentID: doc.id, in: scope) }
}

@Test("A document limit includes the next file past forty highly ranked chunks")
func documentLimitCountsFiles() async throws {
    let db = TemporaryDatabase()
    let store = try await db.openWriter()
    for (i, content) in [String(repeating: " иск договор", count: 12_000), "исковое требование по договору"].enumerated() {
        let doc = try await store.upsertExternalDocument(absolutePath: "/tmp/synthetic-\(i).pdf", fileSize: 1,
            fileModifiedAt: .now, fileHash: nil)
        _ = try await store.attachText(documentId: doc.id, content: content)
    }
    let hits = try await DocumentIndexSearch(store: store).searchDocuments(.init(query: "договор", scope: .everything, limit: 2))
    let groups = DocumentHitGroup.make(hits.results)
    #expect(groups.count == 2)
    #expect(groups.allSatisfy { $0.copies.isEmpty })
    #expect(groups.contains { ($0.hits[$0.primary.documentId]?.count ?? 0) > 1 })
}

import Foundation
import Testing
@testable import LawMaticDocumentIndex

@Test("Старые ручные описания индексируются при открытии и индекс обновляется из SQLite")
func descriptionSearchBackfillsExistingMetadata() async throws {
    let temp = TemporaryDatabase()
    let initial = try await temp.openWriter()
    let root = try await initial.registerWorkspaceRoot(name: "Проверка", localPath: "/tmp/documents")
    let document = try await initial.upsertWorkspaceDocument(workspaceRootId: root.id,
        relativePath: "Дело/IMG_1087.jpg", fileSize: 20, fileModifiedAt: Date(), fileHash: nil)
    _ = try await initial.upsertDocumentUserMetadata(.init(documentId: document.id, notes: "Потёки на стене"))
    await initial.close()

    let raw = try temp.rawConnection(readonly: false)
    let metadataColumns = try raw.prepare("PRAGMA table_info(document_user_metadata)").compactMap { $0[1] as? String }
    #expect(metadataColumns == ["document_id", "notes", "importance", "confidentiality", "payload_json", "updated_at_iso"])
    let descriptionColumns = try raw.prepare("PRAGMA table_info(document_descriptions_fts)").compactMap { $0[1] as? String }
    #expect(descriptionColumns == ["notes", "image"])
    let triggers = try raw.prepare("SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'descriptions_%'")
        .compactMap { $0[0] as? String }
    for trigger in triggers { try raw.execute("DROP TRIGGER \(trigger)") }
    try raw.execute("DROP TABLE document_image_descriptions; DROP TABLE document_descriptions_fts;")

    let oldSnapshot = try await temp.openReader()
    #expect(try await oldSnapshot.searchDocumentDescriptions(query: "потеки", scope: .everything, limit: 10).isEmpty)
    let legacyWindow = try await DocumentIndexSearch(store: oldSnapshot).searchDocuments(.init(query: "потеки", scope: .everything))
    #expect(legacyWindow.results.map(\.documentId) == [document.id])
    #expect(try await DocumentIndexSearch(store: oldSnapshot).searchDocuments(.init(query: "потеки", scope: .externalOnly)).results.isEmpty)
    await oldSnapshot.close()

    let writer = try await temp.openWriter()
    let scope = SearchScope.folderPath(workspaceRootId: root.id, relativePath: "Дело", recursive: true)
    let match = try await writer.searchDocumentDescriptions(query: "потеки", scope: scope, limit: 10)
    #expect(match.map(\.documentId) == [document.id])
    #expect(match.first?.content == "Потёки на стене")
    #expect(match.first?.variantType == DocumentDescriptionSource.notes.rawValue)
    #expect(try await writer.searchDocumentDescriptions(query: "потеки", scope: .externalOnly, limit: 10).isEmpty)

    try raw.run("UPDATE document_user_metadata SET notes = ? WHERE document_id = ?", "Плесень", document.id)
    #expect(try await writer.searchDocumentDescriptions(query: "потеки", scope: scope, limit: 10).isEmpty)
    #expect(try await writer.searchDocumentDescriptions(query: "плесени", scope: scope, limit: 10).first?.documentId == document.id)
}

@Test("Ручная очистка отсутствующего оригинала удаляет описание ИИ, сохраняя ручные заметки")
func missingImageCleanupPreservesNotes() async throws {
    let temp = TemporaryDatabase()
    let store = try await temp.openWriter()
    let root = try await store.registerWorkspaceRoot(name: "Проверка", localPath: temp.directoryURL.path)
    let source = temp.directoryURL.appendingPathComponent("photo.png")
    try Data("synthetic source".utf8).write(to: source)
    let document = try await store.upsertWorkspaceDocument(workspaceRootId: root.id,
        relativePath: source.lastPathComponent, fileSize: 16, fileModifiedAt: Date(), fileHash: nil)
    _ = try await store.upsertDocumentUserMetadata(.init(documentId: document.id, notes: "Протечка"))
    let lease = DocumentIndexWriterLease()
    let generation = try #require(try await store.indexGeneration())
    let guardValue = DocumentIndexMutationGuard(indexGeneration: generation, epoch: lease.value, lease: lease)
    try await store.saveImageDescription(.init(text: "Лужа на полу", method: "test-model",
        sourceFileHash: try DocumentSourceRevision.fingerprint(source)), documentId: document.id,
        sourceURL: source, mutationGuard: guardValue)
    try FileManager.default.removeItem(at: source)
    #expect(try await store.searchDocumentDescriptions(query: "лужа", scope: .everything, limit: 10).first?.documentId == document.id)
    let removal = try await store.previewRemoval(.missingSources)
    #expect(try await store.clearMissingSourceTexts(removal, mutationGuard: guardValue) == 1)
    #expect(try await store.searchDocumentDescriptions(query: "лужа", scope: .everything, limit: 10).isEmpty)
    #expect(try await store.searchDocumentDescriptions(query: "протечка", scope: .everything, limit: 10).first?.documentId == document.id)
}

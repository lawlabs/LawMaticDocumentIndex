import Foundation
import SQLite
import Testing
@testable import LawMaticDocumentIndex

private struct SourceFixture {
    let temp: TemporaryDatabase
    let store: DocumentIndexStore
    let root: URL
    let guardValue: DocumentIndexMutationGuard
    let caseID: String

    init() async throws {
        temp = TemporaryDatabase()
        root = temp.directoryURL.appendingPathComponent("Work")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = try await temp.openWriter()
        let lease = DocumentIndexWriterLease()
        let generation = try #require(try await store.indexGeneration())
        guardValue = .init(indexGeneration: generation, epoch: lease.value, lease: lease)
        _ = try await store.registerWorkspaceRoot(id: "root", name: "Work", localPath: root.path)
        caseID = try await store.ensureCase(workspaceRootId: "root", rootFolderPath: "", title: "Основное").id
    }

    func index(_ path: String, text: String = "Контрольная поставка") async throws -> IndexedDocument {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return try await store.ingestFile(location: .workspace(rootId: "root", relativePath: path), fileSize: 1,
            modifiedAt: Date(), fileHash: path, content: text, extraction: .init(documentId: "", status: .complete),
            extractionStartedAt: Date().addingTimeInterval(-5))
    }
}

@Test("Обычное удаление сохраняет поиск. Ручная очистка удаляет текст и копии, сохраняя карточку и дела")
func missingSourceClearsOnlyContent() async throws {
    let f = try await SourceFixture()
    let duplicate = try await f.index("copy.txt")
    let doc = try await f.index("deleted/file.txt")
    let attached = try await f.store.ensureCase(workspaceRootId: "root", rootFolderPath: "other", title: "Присоединённое")
    _ = try await f.store.attachDocument(documentId: doc.id, toCase: attached.id)
    let metadata = try await f.store.upsertDocumentUserMetadata(.init(documentId: doc.id, notes: "Сохранить", confidentiality: "secret"))
    _ = try await f.store.attachText(documentId: doc.id, content: "Предыдущая редакция")
    let original = try await f.store.attachText(documentId: doc.id, content: "Контрольная поставка")
    _ = try await f.store.saveAnonymization(content: "Анонимный вариант", run: .init(documentId: doc.id, status: "reviewed"),
        entities: [.init(id: "party", runId: "", entityType: "person", originalValue: "Иванов", replacementValue: "[ФИО]")],
        occurrences: [], expectedSourceTextHash: original.variant.textHash)
    let db = try f.temp.rawConnection()
    #expect((try db.scalar("SELECT COUNT(*) FROM text_variant_history WHERE document_id = ?", doc.id) as? Int64 ?? 0) > 0)
    let page = ExtractionPageResult(pageNumber: 1, text: "Контрольная поставка", status: .complete)
    try await f.store.upsertExtractionPageResult(documentId: doc.id, sourceFileHash: "source", configId: "ocr", page: page)

    try FileManager.default.removeItem(at: f.root.appendingPathComponent("deleted"))
    #expect(try await f.store.searchChunksKeyword(query: "поставка", scope: .everything).hits.count == 2)
    let plan = try await f.store.previewRemoval(.missingSources)
    #expect(plan.items.map(\.document.id) == [doc.id])
    #expect(Set(try #require(plan.items.first).cases) == ["Основное", "Присоединённое"])
    let started = Date().addingTimeInterval(-10)
    #expect(try await f.store.clearMissingSourceTexts(plan, mutationGuard: f.guardValue) == 1)
    #expect(try await f.store.document(id: doc.id) != nil)
    #expect(try await f.store.documentUserMetadata(documentId: doc.id) == metadata)
    #expect(try await f.store.documentCaseLinks(documentId: doc.id).first?.caseId == attached.id)
    #expect(try await f.store.textVariants(documentId: doc.id).isEmpty)
    #expect(try await f.store.extractionPageResults(documentId: doc.id, sourceFileHash: "source", configId: "ocr").isEmpty)
    #expect(try await f.store.extractionState(documentId: doc.id) == nil)
    #expect(try await f.store.latestAnonymizationRun(documentId: doc.id) == nil)
    #expect(try db.scalar("SELECT COUNT(*) FROM anonymization_entities WHERE id = 'party'") as? Int64 == 0)
    #expect(try db.scalar("SELECT COUNT(*) FROM text_variant_history WHERE document_id = ?", doc.id) as? Int64 == 0)
    #expect(try db.scalar("SELECT COUNT(*) FROM texts WHERE content = 'Предыдущая редакция'") as? Int64 == 0)
    #expect(try await f.store.searchChunksKeyword(query: "поставка", scope: .everything).hits.map(\.documentId) == [duplicate.id])
    #expect(try await f.store.searchChunksKeyword(query: "анонимный", scope: .everything).hits.isEmpty)
    #expect(try await f.store.previewRemoval(.missingSources).items.isEmpty)
    #expect(try await f.store.clearMissingSourceTexts(plan, mutationGuard: f.guardValue) == 0)
    await #expect(throws: DocumentIndexError.self) {
        try await f.store.upsertExtractionPageResult(documentId: doc.id, sourceFileHash: "source", configId: "ocr", page: page, startedAt: started)
    }
}

@Test("Очистка перепроверяет восстановленный файл, привязку, заглушки iCloud и внешний путь другого Mac")
func missingSourceRechecksLocalEvidence() async throws {
    let f = try await SourceFixture()
    let fm = FileManager.default
    let doc = try await f.index("claim.txt")
    let url = f.root.appendingPathComponent("claim.txt")
    try fm.removeItem(at: url)
    let originalPlan = try await f.store.previewRemoval(.missingSources)
    #expect(originalPlan.items.map(\.document.id) == [doc.id])
    try Data("Восстановлен".utf8).write(to: url)
    #expect(try await f.store.clearMissingSourceTexts(originalPlan, mutationGuard: f.guardValue) == 0)
    try fm.removeItem(at: url)
    let placeholder = f.root.appendingPathComponent(".claim.txt.icloud")
    try Data().write(to: placeholder)
    #expect(try await f.store.previewRemoval(.missingSources).unverified == 1)
    #expect(try await f.store.clearMissingSourceTexts(originalPlan, mutationGuard: f.guardValue) == 0)
    try fm.removeItem(at: placeholder)
    try await f.store.setWorkspacePaths([:])
    #expect(try await f.store.previewRemoval(.missingSources).items.isEmpty)
    #expect(try await f.store.clearMissingSourceTexts(originalPlan, mutationGuard: f.guardValue) == 0)
    let other = f.temp.directoryURL.appendingPathComponent("Unconnected")
    try await f.store.setWorkspacePaths(["root": other.path])
    #expect(try await f.store.previewRemoval(.missingSources).unverified == 1)
    try fm.createDirectory(at: other, withIntermediateDirectories: true)
    #expect(try await f.store.clearMissingSourceTexts(originalPlan, mutationGuard: f.guardValue) == 0)
    let foreign = try await f.store.upsertExternalDocument(absolutePath: f.temp.directoryURL.appendingPathComponent("other-mac.txt").path,
        fileSize: 0, fileModifiedAt: Date(), fileHash: nil)
    _ = try await f.store.attachText(documentId: foreign.id, content: "Внешний договор")
    let local = f.temp.directoryURL.appendingPathComponent("local.txt")
    try Data().write(to: local)
    let known = try await f.store.ingestCaseDocument(location: .external(absolutePath: local.path), physicalRoot: nil, caseContext: nil,
        attachToCase: false, absolutePath: local.path, fileSize: 0, modifiedAt: Date(), fileHash: "hash",
        content: "Внешний источник", extraction: .init(documentId: "", status: .complete), startedAt: Date(), mutationGuard: f.guardValue)
    try fm.removeItem(at: local)
    let plan = try await f.store.previewRemoval(.missingSources)
    #expect(plan.unverified == 1)
    #expect(Set(plan.items.map(\.document.id)) == [doc.id, known.id])
    #expect(try await f.store.documentText(documentId: foreign.id) == "Внешний договор")
}

@Test("Чужой абсолютный путь в карточке не разрешает удалить другой файл на этом Mac")
func ambiguousExternalFileOnAnotherMac() async throws {
    let f = try await SourceFixture()
    let url = f.temp.directoryURL.appendingPathComponent("contract.txt")
    try Data("Мой документ".utf8).write(to: url)
    let doc = try await f.store.upsertExternalDocument(absolutePath: url.path, fileSize: 1, fileModifiedAt: Date(), fileHash: "another-file")
    #expect(try await f.store.previewRemoval(.documents([doc.id])).unverified == 1)
    #expect(try await f.store.previewRemoval(.files([url])).items.map(\.document.id) == [doc.id])
    _ = try await f.store.upsertExternalDocument(absolutePath: url.path, fileSize: 1, fileModifiedAt: Date(),
        fileHash: DocumentSourceRevision.fingerprint(url))
    #expect(try await f.store.previewRemoval(.documents([doc.id])).items.map(\.document.id) == [doc.id])
}

@Test("Совместное удаление перепроверяет дела и файл и откатывает SQLite при ошибке диска")
func combinedDeleteIsExplicit() async throws {
    let f = try await SourceFixture()
    let doc = try await f.index("one.txt")
    let url = f.root.appendingPathComponent("one.txt")
    let old = try #require(try await f.store.previewRemoval(.files([url])).items.first)
    let attachment = try await f.store.ensureCase(workspaceRootId: "root", rootFolderPath: "attached", title: "Новое дело")
    _ = try await f.store.attachDocument(documentId: doc.id, toCase: attachment.id)
    await #expect(throws: DocumentIndexError.self) {
        try await f.store.removeFileAndRecord(old, mutationGuard: f.guardValue) { _ in Issue.record("removed file after new attachment") }
    }
    let linked = try #require(try await f.store.previewRemoval(.documents([doc.id])).items.first)
    await #expect(throws: CocoaError.self) {
        try await f.store.removeFileAndRecord(linked, mutationGuard: f.guardValue) { _ in throw CocoaError(.fileWriteNoPermission) }
    }
    #expect(try await f.store.documentText(documentId: doc.id) != nil)
    try Data("replacement".utf8).write(to: url, options: .atomic)
    await #expect(throws: DocumentIndexError.self) {
        try await f.store.removeFileAndRecord(linked, mutationGuard: f.guardValue) { _ in Issue.record("removed replacement") }
    }
    let current = try #require(try await f.store.previewRemoval(.files([url])).items.first)
    try await f.store.removeFileAndRecord(current, mutationGuard: f.guardValue) { try FileManager.default.removeItem(at: $0) }
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(try await f.store.document(id: doc.id) == nil)
    #expect(try await f.store.documentCaseLinks(documentId: doc.id).isEmpty)
    #expect(try await f.store.searchChunksKeyword(query: "поставка", scope: .everything).hits.isEmpty)
}

@Test("Удаление записи после предпросмотра сохраняет оригинал и требует прежних привязок к делам")
func deleteOnlySelectedRecords() async throws {
    let f = try await SourceFixture()
    let record = try await f.index("claim.txt")
    let url = f.root.appendingPathComponent("claim.txt")
    let preview = try await f.store.previewRemoval(.files([url]))
    let other = try await f.store.ensureCase(workspaceRootId: "root", rootFolderPath: "other", title: "Второе дело")
    _ = try await f.store.attachDocument(documentId: record.id, toCase: other.id)
    #expect(try await f.store.removePreviewedRecords(preview, mutationGuard: f.guardValue) == 0)
    let revised = try await f.store.previewRemoval(.files([url]))
    #expect(try await f.store.removePreviewedRecords(revised, mutationGuard: f.guardValue) == 1)
    #expect(try String(contentsOf: url, encoding: .utf8) == "Контрольная поставка")
    #expect(try await f.store.document(id: record.id) == nil)
}

@Test("Другой писатель со старым результатом не возвращает предыдущий текст или метаданные")
func olderExtractionCannotOverwriteCommit() async throws {
    let f = try await SourceFixture()
    let first = try await f.index("doc.txt")
    _ = try await f.store.upsertDocumentUserMetadata(.init(documentId: first.id, notes: "Заметка", confidentiality: "secret"))
    let location = IndexedFileLocation.workspace(rootId: "root", relativePath: "doc.txt")
    let newer = Date()
    let other = try await f.temp.openWriter()
    _ = try await f.store.ingestCaseDocument(location: location, physicalRoot: nil, caseContext: nil, attachToCase: false,
        absolutePath: f.root.appendingPathComponent("doc.txt").path, fileSize: 2, modifiedAt: newer, fileHash: "new",
        content: "Новый текст", extraction: .init(documentId: "", status: .complete), startedAt: newer,
        mutationGuard: f.guardValue, initialMetadata: .init(documentId: "temporary", confidentiality: "public"))
    for status in [ExtractionStatus.complete, .failed] {
        await #expect(throws: DocumentIndexError.self) {
            _ = try await other.ingestFile(location: location, fileSize: 1, modifiedAt: newer, fileHash: "old",
                content: status == .complete ? "Старый текст" : "", extraction: .init(documentId: "", status: status),
                extractionStartedAt: newer.addingTimeInterval(-1))
        }
    }
    await #expect(throws: DocumentIndexError.self) {
        _ = try await other.ingestFile(location: location, fileSize: 2, modifiedAt: newer, fileHash: "new",
            content: "", extraction: .init(documentId: "", status: .failed), extractionStartedAt: newer.addingTimeInterval(1))
    }
    #expect(try await f.store.document(id: first.id)?.fileHash == "new")
    #expect(try await f.store.documentText(documentId: first.id) == "Новый текст")
    #expect(try await f.store.documentUserMetadata(documentId: first.id)?.confidentiality == "secret")
}

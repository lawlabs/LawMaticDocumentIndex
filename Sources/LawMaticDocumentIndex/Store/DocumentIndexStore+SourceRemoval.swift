import Darwin
import Foundation
import SQLite

public enum DocumentRemovalSelection: Sendable {
    case missingSources
    case files([URL])
    case documents([String])
}

public struct DocumentRemovalItem: Sendable, Equatable {
    public let document: IndexedDocument
    public let url: URL
    public let cases: [String]
    fileprivate let caseIDs: [String]
    fileprivate let presence: SourcePresence
}

public struct DocumentRemovalPreview: Sendable {
    public let items: [DocumentRemovalItem]
    public let unverified: Int
    public let generation: String
}

private enum SourcePresence: Sendable, Equatable {
    case present(DocumentSourceRevision)
    case missing(device: dev_t, directory: ino_t)
    case unverified
}

extension DocumentIndexStore {
    /// An absolute path in a shared database alone cannot identify a directory on this Mac.
    static func rememberExternalDirectory(_ db: Connection, file: URL, documentID: String) throws {
        var info = stat()
        guard lstat(file.path, &info) == 0,
              let identity = directoryIdentity(file.deletingLastPathComponent()) else { return }
        try db.run("""
            INSERT INTO external_source_directories(document_id, directory_identity) VALUES (?, ?)
            ON CONFLICT(document_id) DO UPDATE SET directory_identity = excluded.directory_identity
            """, documentID, identity)
    }

    private static func directoryIdentity(_ directory: URL) -> String? {
        var info = stat()
        guard stat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              let volume = try? directory.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString else { return nil }
        return "\(volume):\(info.st_ino)"
    }

    private func isKnownDirectory(of document: IndexedDocument, at url: URL, db: Connection) throws -> Bool {
        guard let known = try db.scalar("SELECT directory_identity FROM external_source_directories WHERE document_id = ?", document.id) as? String else {
            return false
        }
        return Self.directoryIdentity(url.deletingLastPathComponent()) == known
    }

    private func presence(of document: IndexedDocument, at url: URL, db: Connection) throws -> SourcePresence {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            let type = info.st_mode & S_IFMT
            return type == S_IFREG || type == S_IFLNK ? .present(DocumentSourceRevision(info)) : .unverified
        }
        guard errno == ENOENT else { return .unverified }

        let anchor: URL
        if let root = document.workspaceRootId, let path = localWorkspacePaths[root], !path.isEmpty {
            anchor = URL(fileURLWithPath: path, isDirectory: true)
        } else if document.locationKind == .external, try isKnownDirectory(of: document, at: url, db: db) {
            anchor = url.deletingLastPathComponent()
        } else {
            return .unverified
        }

        // Missing entries below an unmounted volume, a cloud provider or a symlink
        // cannot establish that the source has been deleted.
        let parts = url.standardizedFileURL.pathComponents
        let base = anchor.standardizedFileURL.pathComponents
        guard parts.starts(with: base), parts.count > base.count,
              stat(anchor.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              access(anchor.path, R_OK | X_OK) == 0 else { return .unverified }
        if parts.starts(with: ["/", "Volumes"]), parts.count > 2 {
            let mount = URL(fileURLWithPath: "/Volumes").appendingPathComponent(parts[2])
            guard (try? mount.resourceValues(forKeys: [.volumeURLKey]).volume?.standardizedFileURL.path) == mount.path else { return .unverified }
        }
        let resolved = anchor.resolvingSymlinksInPath().path
        if [url.path, resolved].contains(where: { $0.contains("/Library/CloudStorage/") || $0.contains("/Library/Mobile Documents/") }) {
            return .unverified
        }
        let anchorDevice = info.st_dev, anchorInode = info.st_ino
        var parent = anchor
        for part in parts.dropFirst(base.count) {
            guard info.st_flags & UInt32(SF_DATALESS) == 0, access(parent.path, R_OK | X_OK) == 0,
                  !FileManager.default.isUbiquitousItem(at: parent) else { return .unverified }
            let child = parent.appendingPathComponent(part)
            if lstat(child.path, &info) != 0 {
                guard errno == ENOENT else { return .unverified }
                let placeholder = parent.appendingPathComponent(".\(part).icloud")
                guard lstat(placeholder.path, &info) != 0, errno == ENOENT else { return .unverified }
                return .missing(device: anchorDevice, directory: anchorInode)
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { return .unverified }
            parent = child
        }
        return .unverified
    }

    private func removalItem(_ document: IndexedDocument, url: URL, presence: SourcePresence) throws -> DocumentRemovalItem {
        let linked = try documentCaseLinks(documentId: document.id).map(\.caseId)
        let ids = Set(linked + [document.caseId].compactMap { $0 }).sorted()
        let names = try ids.map { id in try caseRecord(id: id)?.title ?? id }
        return DocumentRemovalItem(document: document, url: url, cases: names, caseIDs: ids, presence: presence)
    }

    public func previewRemoval(_ selection: DocumentRemovalSelection) throws -> DocumentRemovalPreview {
        try requireWritable()
        guard let generation = try indexGeneration() else { throw DocumentIndexError.notOpen }
        let db = try db()
        var records: [IndexedDocument] = []
        var unverified = 0
        let missingOnly: Bool
        switch selection {
        case .missingSources:
            missingOnly = true
            let sql = """
                SELECT document_id FROM text_variants UNION SELECT document_id FROM text_variant_history
                UNION SELECT document_id FROM extraction_page_results UNION SELECT document_id FROM anonymization_runs
                UNION SELECT document_id FROM document_image_descriptions
                """
            records = try Self.allDocuments(db, "SELECT \(Self.documentColumnsUnaliased) FROM documents WHERE id IN (\(sql))", [])
        case .documents(let ids):
            missingOnly = false
            for id in Set(ids) {
                if let record = try document(id: id) { records.append(record) } else { unverified += 1 }
            }
        case .files(let urls):
            missingOnly = false
            for path in Set(urls.filter(\.isFileURL).map { $0.standardizedFileURL.path }) {
                let root = localWorkspacePaths.filter { path.hasPrefix($0.value == "/" ? "/" : $0.value + "/") }
                    .max { $0.value.count < $1.value.count }
                let indexed = try root.flatMap { id, base in
                    let prefixLength = base == "/" ? 1 : base.count + 1
                    return try document(workspaceRootId: id, relativePath: String(path.dropFirst(prefixLength)))
                }
                if let record = try indexed ?? document(absolutePath: path) { records.append(record) } else { unverified += 1 }
            }
        }
        var items: [DocumentRemovalItem] = []
        for record in records {
            guard let url = try fileURL(for: record) else { unverified += 1; continue }
            let state = try presence(of: record, at: url, db: db)
            // From a shared case card, the same absolute path on another Mac may name an unrelated file.
            // A selection in the file panel explicitly identifies the local object.
            if case .documents = selection, record.locationKind == .external, case .present = state,
               try !isKnownDirectory(of: record, at: url, db: db) {
                guard let hash = record.fileHash, (try? DocumentSourceRevision.fingerprint(url)) == hash else {
                    unverified += 1
                    continue
                }
            }
            switch (missingOnly, state) {
            case (true, .missing), (false, .present):
                items.append(try removalItem(record, url: url, presence: state))
            case (true, .present): break
            default: unverified += 1
            }
        }
        return DocumentRemovalPreview(items: items.sorted { $0.url.path < $1.url.path }, unverified: unverified, generation: generation)
    }

    private func stillMatches(_ item: DocumentRemovalItem, db: Connection) throws -> Bool {
        guard let current = try document(id: item.document.id), current == item.document,
              let url = try fileURL(for: current), url == item.url else { return false }
        let presence = try presence(of: current, at: url, db: db)
        return try presence == item.presence && removalItem(current, url: url, presence: presence).caseIDs == item.caseIDs
    }

    /// Preserves the card, confidentiality and all its case links.
    public func clearMissingSourceTexts(_ preview: DocumentRemovalPreview, mutationGuard: DocumentIndexMutationGuard) throws -> Int {
        try write { db in
            try validateMutation(mutationGuard, db: db)
            guard preview.generation == mutationGuard.indexGeneration else { throw DocumentIndexError.staleWriterGeneration }
            var count = 0
            for item in preview.items {
                guard case .missing = item.presence, try stillMatches(item, db: db) else { continue }
                let doc = item.document
                let hashes = try Self.currentTextHashes(db, documentId: doc.id)
                var removed = 0
                try db.run("DELETE FROM anonymization_runs WHERE document_id = ?", doc.id)
                removed += db.changes
                try db.run("DELETE FROM text_variants WHERE document_id = ?", doc.id)
                removed += db.changes
                try db.run("DELETE FROM text_variant_history WHERE document_id = ?", doc.id)
                removed += db.changes
                try db.run("DELETE FROM document_image_descriptions WHERE document_id = ?", doc.id)
                removed += db.changes
                try db.run("DELETE FROM extraction_page_results WHERE document_id = ?", doc.id)
                guard removed + db.changes > 0 else { continue }
                try Self.markRemoval(db, document: doc)
                try db.run("DELETE FROM extraction_state WHERE document_id = ?", doc.id)
                try db.run("DELETE FROM extraction_fingerprints WHERE document_id = ?", doc.id)
                try db.run("DELETE FROM index_jobs WHERE kind = 'extract' AND target = ?", doc.id)
                for hash in hashes { try Self.rebuildChunkFTS(db, textHash: hash) }
                count += 1
            }
            if count > 0 {
                _ = try collectOrphanTexts()
                _ = try completeStaleEmbedJobs()
            }
            try validateMutation(mutationGuard, db: db)
            return count
        }
    }

    public func removePreviewedRecords(_ preview: DocumentRemovalPreview, mutationGuard: DocumentIndexMutationGuard) throws -> Int {
        try write { db in
            try validateMutation(mutationGuard, db: db)
            guard preview.generation == mutationGuard.indexGeneration else { throw DocumentIndexError.staleWriterGeneration }
            let ids = try preview.items.compactMap { item -> String? in
                guard case .present = item.presence, try stillMatches(item, db: db) else { return nil }
                return item.document.id
            }
            guard !ids.isEmpty else { return 0 }
            let count = try removeDocuments(in: .documents(ids: ids))
            try validateMutation(mutationGuard, db: db)
            return count
        }
    }

    /// Holds the SQLite write lock across the last identity check and the filesystem action.
    /// A failed filesystem action rolls back the card, all variants and the deletion marker.
    public func removeFileAndRecord(_ item: DocumentRemovalItem, mutationGuard: DocumentIndexMutationGuard,
                                    removeFile: @Sendable (URL) throws -> Void) throws {
        var removedFile = false
        do {
            try write { db in
                try validateMutation(mutationGuard, db: db)
                guard case .present = item.presence, try stillMatches(item, db: db) else {
                    throw DocumentIndexError.invalidArgument("Файл, его расположение или список дел изменились. Обновите список.")
                }
                _ = try removeDocuments(in: .documents(ids: [item.document.id]))
                try validateMutation(mutationGuard, db: db)
                guard try presence(of: item.document, at: item.url, db: db) == item.presence else {
                    throw DocumentIndexError.invalidArgument("Файл изменился перед удалением. Обновите список.")
                }
                try removeFile(item.url)
                removedFile = true
            }
        } catch {
            if removedFile {
                throw DocumentIndexError.invalidArgument("Файл удалён, но SQLite не подтвердила удаление карточки. \(error.localizedDescription)")
            }
            throw error
        }
    }
}

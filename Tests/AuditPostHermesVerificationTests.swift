import XCTest
import Foundation
import CoreGraphics
import Darwin
@testable import OpenPhotobooth

@MainActor
final class AuditPostHermesVerificationTests: XCTestCase {
    func testV03FailedPostMigrationVerificationRollsBackVersionAndRows() throws {
        let db = try SQLiteDatabase(path: ":memory:")
        for sql in Schema.v1Statements {
            try db.run(sql.replacingOccurrences(of: "'session','frame','category','preset','photo'", with: "'session','frame','category','preset'"))
        }
        try db.run("ALTER TABLE sessions ADD COLUMN frame_name_at_capture TEXT")
        try db.run("ALTER TABLE sessions ADD COLUMN countdown_seconds INTEGER NOT NULL DEFAULT 3")
        try db.run("ALTER TABLE sessions ADD COLUMN intermission_seconds INTEGER NOT NULL DEFAULT 2")
        try db.run("INSERT INTO schema_migrations(version,applied_at_ms) VALUES(1,1),(2,2)")
        try db.run("INSERT INTO trash_items(id,root_type,root_id,display_name,deleted_at_ms,expires_at_ms,status) VALUES('old','preset','p','Old',1,2,'trashed')")
        try db.run("CREATE TRIGGER qa_post_migration_fault AFTER INSERT ON schema_migrations WHEN NEW.version=3 BEGIN DELETE FROM trash_items; END")
        XCTAssertThrowsError(try Schema.migrate(db))
        XCTAssertEqual(try db.scalarInt("SELECT MAX(version) FROM schema_migrations"), 2)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM trash_items WHERE id='old'"), 1)
        try db.run("DROP TRIGGER qa_post_migration_fault")
        try Schema.migrate(db)
        XCTAssertEqual(try db.scalarInt("SELECT MAX(version) FROM schema_migrations"), 3)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM trash_items WHERE id='old'"), 1)
    }

    func testV08ResumedCaptureAdvancesPersistedStatusAndIndex() async throws {
        let camera = FakeCameraService()
        let env = AppEnvironment(inMemory: true, camera: camera)
        await env.boot()
        _ = try await camera.selectAutoDevice()
        let frame = try XCTUnwrap(env.frames.listReadyFrames().first { $0.name == "Dải 3 ảnh" })
        let snapshot = try env.frames.createSnapshot(frameID: frame.id)
        let session = try env.engine.beginSession(snapshot: snapshot, mode: .manual, cameraID: nil,
            defaults: env.settings.sessionDefaultsSnapshot(), countdown: 0, interval: 0)
        try env.engine.startOrContinue()
        env.engine.pause()
        XCTAssertEqual(try env.sessions.getSession(id: session.id)?.status, .paused)
        try env.engine.resume()
        let deadline = ContinuousClock.now + .seconds(5)
        while env.engine.committedShots.count != 1 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(env.engine.committedShots.count, 1)
        XCTAssertEqual(try env.sessions.getSession(id: session.id)?.status, .inProgress)
        XCTAssertEqual(try env.sessions.getSession(id: session.id)?.currentCaptureIndex, 2)
        env.engine.keepSessionAndExit()
    }

    func testV10InvalidDeletingAssetsDoNotStarveGarbageCollection() throws {
        let env = AppEnvironment(inMemory: true)
        var goodID = ""
        for index in 0...200 {
            let asset = try env.assets.store(data: Data("GC bounded fixture \(index)".utf8),
                mediaType: "image/png", purpose: "background", ownerType: "frame_revision", ownerID: "gc-fixture")
            let url = try env.layout.absoluteURL(forRelativePath: asset.relativePath)
            if index < 200 {
                try FileManager.default.removeItem(at: url)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            } else { goodID = asset.id }
        }
        try env.assets.removeReferences(ownerType: "frame_revision", ownerID: "gc-fixture")
        try env.db.run("UPDATE assets SET storage_state='deleting'")
        _ = try env.assets.collectGarbage()
        _ = try env.assets.collectGarbage()
        XCTAssertNil(env.assets.assetInfo(assetID: goodID), "Two finite batches must reach the valid orphan after invalid rows")
    }

    func testV11RetiredBookmarkIsReapedAfterExportSessionPurge() async throws {
        let env = AppEnvironment(inMemory: true)
        await env.boot()
        let frame = try XCTUnwrap(env.frames.listReadyFrames().first)
        let snapshot = try env.frames.createSnapshot(frameID: frame.id)
        let session = try env.sessions.createSession(snapshot: snapshot, mode: .manual, cameraID: nil,
            defaults: env.settings.sessionDefaultsSnapshot())
        try env.layout.ensureSessionDirs(session.id)
        let bookmark = try env.trashRepo.saveBookmark(purpose: "exportFolder", blob: Data([1,2,3]), displayPath: nil)
        _ = try env.sessions.insertExportRecord(ExportRecordModel(sessionID: session.id,
            sessionRevisionNo: 1, format: .png, filename: "qa.png", destinationBookmarkID: bookmark,
            width: 1, height: 1))
        var use: TrashRepository.BookmarkUse? = try env.trashRepo.useBookmark(id: bookmark)
        XCTAssertNotNil(use)
        try env.trashRepo.deleteBookmark(id: bookmark)
        XCTAssertNotNil(try env.trashRepo.bookmark(id: bookmark))
        use = nil
        XCTAssertNotNil(try env.trashRepo.bookmark(id: bookmark))
        try env.trashService.trashSession(sessionID: session.id)
        let item = try XCTUnwrap(env.trashRepo.find(rootType: .session, rootID: session.id))
        XCTAssertTrue(env.trashService.purge(item))
        XCTAssertNil(try env.trashRepo.bookmark(id: bookmark))
    }

    func testHF4PresetFailureCannotMarkSeedComplete() throws {
        let env = AppEnvironment(inMemory: true)
        try env.db.run("CREATE TRIGGER qa_seed_preset_fail BEFORE INSERT ON presets BEGIN SELECT RAISE(ABORT, 'QA preset seed failure'); END")
        XCTAssertThrowsError(try FrameSeeder.seedIfNeeded(db: env.db, frameRepo: env.frames,
            presetRepo: env.presets, assets: env.assets))
        XCTAssertEqual(try env.db.scalarInt("SELECT COUNT(*) FROM app_state WHERE key='seedVersion'"), 0)
        try env.db.run("DROP TRIGGER qa_seed_preset_fail")
        try FrameSeeder.seedIfNeeded(db: env.db, frameRepo: env.frames, presetRepo: env.presets, assets: env.assets)
        XCTAssertEqual(try env.presets.listPresets().count, 8)
    }

    func testHF4AmbiguousLegacySeedRowsArePreserved() throws {
        let env = AppEnvironment(inMemory: true)
        let user = try env.frames.createEmptyFrame(name: "Dải 3 ảnh", categoryID: nil, canvasWidth: 512, canvasHeight: 768)
        let original = try env.frames.getFrame(id: user.id)
        try FrameSeeder.seedIfNeeded(db: env.db, frameRepo: env.frames, presetRepo: env.presets, assets: env.assets)
        XCTAssertEqual(try env.frames.getFrame(id: user.id), original)
        try FrameSeeder.seedIfNeeded(db: env.db, frameRepo: env.frames, presetRepo: env.presets, assets: env.assets)
        XCTAssertEqual(try env.frames.getFrame(id: user.id), original)
    }

    func testV15LargeLayerImportKeepsMainQueueResponsive() async throws {
        let data = try await Task.detached { () throws -> Data in
            let context = try XCTUnwrap(CGContext(data: nil, width: 8000, height: 5000,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.7, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 8000, height: 5000))
            return try ExportService.encode(cg: XCTUnwrap(context.makeImage()), format: .png, quality: 95)
        }.value
        let env = AppEnvironment(inMemory: true)
        let source = env.layout.rootURL.appendingPathComponent("large-layer.png")
        try data.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let frame = try env.frames.createConfiguredFrame(name: "Layer latency", categoryID: nil,
            draft: FrameRevision(frameID: "", revisionNo: 1, canvasWidth: 512, canvasHeight: 768),
            slots: [FrameSlot(captureIndex: 1, x: 0, y: 0, width: 1, height: 1)], stagedOwnerID: IDFactory.new())
        let vm = FrameEditorViewModel(env: env)
        vm.load(frameID: frame.id)
        let probe = MainQueueGapProbe()
        probe.start()
        defer { probe.stop() }
        try await Task.sleep(for: .milliseconds(40))
        let previousPreview = vm.previewImage
        await vm.importLayer(url: source, role: .frameBackground)
        let previewDeadline = ContinuousClock.now + .seconds(5)
        while (vm.previewImage == nil || vm.previewImage === previousPreview) && ContinuousClock.now < previewDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(vm.previewImage)
        XCTAssertFalse(vm.previewImage === previousPreview)
        print("V15 main queue max gap ms: \(probe.maxGapMilliseconds)")
        XCTAssertLessThanOrEqual(probe.maxGapMilliseconds, 100)
        XCTAssertNotNil(vm.backgroundAssetID)
        vm.discardEditor()
    }

    func testV15ClosingDuringLayerImportCannotPublishOrLeakStaging() async throws {
        let env = AppEnvironment(inMemory: true)
        let bytes = try ExportService.encode(cg: CGImage.createBlank(), format: .png, quality: 95)
        let source = env.layout.rootURL.appendingPathComponent("closed-layer.png")
        try bytes.write(to: source)
        let vm = FrameEditorViewModel(env: env)
        vm.load(frameID: nil)
        let task = Task { await vm.importLayer(url: source, role: .frameBackground) }
        // The worker cannot publish while this MainActor turn closes the editor.
        while !vm.isImportingLayer { await Task.yield() }
        XCTAssertFalse(vm.canSave)
        vm.discardEditor()
        await task.value
        XCTAssertNil(vm.backgroundAssetID)
        XCTAssertEqual(try env.db.scalarInt("SELECT COUNT(*) FROM asset_references WHERE owner_id LIKE 'editor-%'"), 0)
        XCTAssertFalse(vm.isImportingLayer)
    }

    func testNativeRetakeCommitRefreshesRetainedReviewBeforeCrop() async throws {
        let env = AppEnvironment(inMemory: true, camera: FakeCameraService())
        await env.boot()
        let frame = try XCTUnwrap(env.frames.listReadyFrames().first { $0.name == "Dải 3 ảnh" })
        let snapshot = try env.frames.createSnapshot(frameID: frame.id)
        let session = try env.sessions.createSession(snapshot: snapshot, mode: .manual,
            cameraID: nil, defaults: env.settings.sessionDefaultsSnapshot())
        let bytes = try ExportService.encode(cg: CGImage.createBlank(), format: .png, quality: 95)
        for index in snapshot.requiredIndices {
            _ = try await env.safetySave.savePhoto(sessionID: session.id, captureIndex: index,
                payloadData: bytes, requestID: "initial-\(index)", width: 8, height: 8,
                orientation: 1, codec: "png", colorProfile: nil)
        }
        let vm = ReviewViewModel(env: env)
        let loaded = await vm.load(sessionID: session.id)
        XCTAssertTrue(loaded)
        let old = try XCTUnwrap(vm.detail?.currentRevisions()[2])
        vm.selectPhoto(index: 2)
        let latest = try await env.safetySave.savePhoto(sessionID: session.id, captureIndex: 2,
            payloadData: bytes, requestID: "retake-2", width: 8, height: 8,
            orientation: 1, codec: "png", colorProfile: nil)
        XCTAssertNotEqual(old.id, latest.id)
        await vm.handleDomainEvent(.shotCommitted(sessionID: session.id, captureIndex: 2,
            photoRevisionID: latest.id), sessionID: session.id)
        XCTAssertEqual(vm.detail?.currentRevisions()[2]?.id, latest.id)
        vm.setCropMode(.fill)
        vm.updatePlacement(scale: 1.15, isFinal: true)
        let saved = await vm.flushPendingEdits()
        XCTAssertTrue(saved)
        let detail = try XCTUnwrap(env.sessions.getDetail(sessionID: session.id))
        let slot = try XCTUnwrap(snapshot.slots.first { $0.captureIndex == 2 })
        XCTAssertEqual(detail.placements[slot.id]?.scale, 1.15)
        XCTAssertNil(vm.saveErrorMessage)
    }

    func testV11RetirementSurvivesRepositoryReopenAndProtectsActiveUse() throws {
        let env = AppEnvironment(inMemory: true)
        let id = try env.trashRepo.saveBookmark(purpose: "exportFolder", blob: Data([1]), displayPath: nil)
        var use: TrashRepository.BookmarkUse? = try env.trashRepo.useBookmark(id: id)
        XCTAssertNotNil(use)
        try env.trashRepo.deleteBookmark(id: id)
        try env.trashRepo.reapRetiredBookmarks()
        XCTAssertNotNil(try env.trashRepo.bookmark(id: id))
        // Simulate a process restart after a deferred cleanup failure.
        try env.db.run("CREATE TRIGGER qa_bookmark_delete_fail BEFORE DELETE ON app_bookmarks BEGIN SELECT RAISE(ABORT,'QA bookmark cleanup failure'); END")
        use = nil
        XCTAssertNotNil(try env.trashRepo.bookmark(id: id))
        try env.db.run("DROP TRIGGER qa_bookmark_delete_fail")
        let reopened = TrashRepository(db: env.db)
        try reopened.reapRetiredBookmarks()
        XCTAssertNil(try reopened.bookmark(id: id))
        XCTAssertEqual(try env.db.scalarInt("SELECT COUNT(*) FROM app_state WHERE key GLOB 'retired_bookmark_*'"), 0)
    }

    func testV04FiniteMalformedStoredEntryIsRejectedWithoutDatabaseWrites() throws {
        var bytes = Data(repeating: 0, count: 30 + 16 * 1024 * 1024)
        bytes.replaceSubrange(0..<4, with: [0x50, 0x4b, 0x03, 0x04])
        let entry = ZipArchive.CentralEntry(name: "manifest.json", method: 0, crc32: 0,
            compressedSize: UInt32(bytes.count - 30), uncompressedSize: 1,
            localHeaderOffset: 0, externalAttributes: 0)
        XCTAssertThrowsError(try ZipArchive.extract(data: bytes, entry: entry, maxUncompressedBytes: 10_000_000))
    }

    func testV04StoredEntryRejectsOversizedCopyBeforeAllocation() throws {
        // Bounded 64MiB input: declared output is one byte, never a valid stored entry.
        var bytes = Data(repeating: 0xa5, count: 30 + 64 * 1024 * 1024)
        bytes.replaceSubrange(0..<4, with: [0x50, 0x4b, 0x03, 0x04])
        bytes.replaceSubrange(26..<30, with: [0,0,0,0])
        let entry = ZipArchive.CentralEntry(name: "manifest.json", method: 0, crc32: 0,
            compressedSize: UInt32(bytes.count - 30), uncompressedSize: 1,
            localHeaderOffset: 0, externalAttributes: 0)
        var before = rusage(); var after = rusage()
        XCTAssertEqual(getrusage(RUSAGE_SELF, &before), 0)
        XCTAssertThrowsError(try ZipArchive.extract(data: bytes, entry: entry, maxUncompressedBytes: 1))
        XCTAssertEqual(getrusage(RUSAGE_SELF, &after), 0)
        let growth = after.ru_maxrss - before.ru_maxrss
        print("V04 invalid stored entry peak RSS growth bytes: \(growth)")
        XCTAssertLessThan(growth, 8 * 1024 * 1024, "Reject inconsistent method0 sizes before copying the compressed payload")
    }

    func testV04FinitePackReadKeepsMainQueueResponsiveAndRejectsBeforeWrite() async throws {
        let env = AppEnvironment(inMemory: true)
        let file = env.layout.rootURL.appendingPathComponent("bounded-invalid.photoframepack")
        try await Task.detached { try Data(repeating: 0, count: 96 * 1024 * 1024).write(to: file) }.value
        defer { try? FileManager.default.removeItem(at: file) }
        let vm = FramePackImportViewModel(env: env)
        let probe = MainQueueGapProbe()
        probe.start()
        defer { probe.stop() }
        try await Task.sleep(for: .milliseconds(40))
        await vm.loadAndValidate(url: file)
        try await Task.sleep(for: .milliseconds(40))
        print("V04 bounded96MiB pack main queue max gap ms: \(probe.maxGapMilliseconds)")
        XCTAssertLessThanOrEqual(probe.maxGapMilliseconds, 100)
        guard case .failedBeforeWrite = vm.phase else { return XCTFail("Malformed pack must fail before import") }
        XCTAssertEqual(try env.db.scalarInt("SELECT COUNT(*) FROM frames"), 0)
        XCTAssertEqual(try env.db.scalarInt("SELECT COUNT(*) FROM asset_references"), 0)
    }

    func testV16ExportRejects301FramesAndLeavesLibraryUnchanged() throws {
        let env = AppEnvironment(inMemory: true)
        var ids: [String] = []
        for index in 0...300 {
            let frame = try env.frames.createConfiguredFrame(name: "Pack boundary \(index)", categoryID: nil,
                draft: FrameRevision(frameID: "", revisionNo: 1, canvasWidth: 512, canvasHeight: 768),
                slots: [FrameSlot(captureIndex: 1, x: 0, y: 0, width: 1, height: 1)], stagedOwnerID: IDFactory.new())
            ids.append(frame.id)
        }
        XCTAssertThrowsError(try env.packService.preparePack(name: "301", frameIDs: ids))
        XCTAssertEqual(try env.db.scalarInt("SELECT COUNT(*) FROM frames"), 301)
        XCTAssertEqual(try env.db.scalarInt("SELECT COUNT(*) FROM asset_references"), 0)
        XCTAssertTrue(try env.db.foreignKeyCheck().isEmpty)
    }

    func testV16ClassicZIPMetadataOverflowsReturnTypedFailure() throws {
        XCTAssertEqual(try ZipArchive.classicSize(Int(UInt32.max)), UInt32.max)
        XCTAssertThrowsError(try ZipArchive.classicSize(Int(UInt32.max) + 1))
        XCTAssertThrowsError(try ZipArchive.classicSize(-1))
        XCTAssertEqual(try ZipArchive.classicCount(Int(UInt16.max)), UInt16.max)
        XCTAssertThrowsError(try ZipArchive.classicCount(Int(UInt16.max) + 1))
        XCTAssertThrowsError(try ZipArchive.classicCount(-1))
        XCTAssertThrowsError(try ZipArchive.archive(entries: [.init(name: String(repeating: "x", count: 65_536), data: Data())]))
        let limit = ResourceLimits.maxPackUncompressedBytes
        XCTAssertEqual(try FramePackService.addingExportAssetBytes(1, to: limit - 1), limit)
        XCTAssertThrowsError(try FramePackService.addingExportAssetBytes(1, to: limit))
        XCTAssertThrowsError(try FramePackService.addingExportAssetBytes(1, to: Int.max))
        XCTAssertThrowsError(try FramePackService.addingExportAssetBytes(-1, to: 0))
    }

    func testPackExportRejectsChangedAssetBeforeProducingUnimportableArchive() async throws {
        let env = AppEnvironment(inMemory: true)
        await env.boot()
        let frame = try XCTUnwrap(env.frames.listReadyFrames().first { $0.name == "Dải 3 ảnh" })
        let revision = try XCTUnwrap(env.frames.getRevision(id: XCTUnwrap(frame.currentRevisionID)))
        let id = try XCTUnwrap(revision.backgroundAssetID)
        let info = try XCTUnwrap(env.assets.assetInfo(assetID: id))
        let file = try env.layout.absoluteURL(forRelativePath: info.relativePath)
        let original = try Data(contentsOf: file)
        defer { try? original.write(to: file) }
        let changed = try ExportService.encode(cg: CGImage.createBlank(), format: .png, quality: 95)
        XCTAssertNotEqual(Hashing.sha256Hex(changed), info.sha256)
        try changed.write(to: file)
        XCTAssertThrowsError(try env.packService.preparePack(name: "Changed asset", frameIDs: [frame.id]),
            "Export must not report success for a pack its own importer rejects")
        try original.write(to: file)
        let control = try env.packService.preparePack(name: "Restored asset", frameIDs: [frame.id])
        XCTAssertEqual(try env.packService.loadPack(data: control.data).entries.count, 1)
    }

    func testQA05IdentityAndLegacyChecksumMatrixIsIdempotent() async throws {
        let cases = ["valid", "legacy", "rowSHA", "intentSHA", "emptyIntentSHA", "root", "session", "index", "request", "path", "corrupt", "missing"]
        let bytes = try ExportService.encode(cg: CGImage.createBlank(), format: .png, quality: 95)
        for captureFirst in [false, true] {
            for scenario in cases {
                let env = AppEnvironment(inMemory: true)
                var defaults = env.settings.sessionDefaultsSnapshot()
                defaults.plannedCaptureCount = captureFirst ? 1 : nil
                var snapshot = FrameSnapshot(sourceFrameID: nil, sourceFrameRevisionID: nil,
                    canvasWidth: 512, canvasHeight: 768, background: nil, foreground: nil,
                    backgroundColorHex: "#00000000", slots: captureFirst ? [] : [SnapshotSlot(from: FrameSlot(captureIndex: 1, x: 0, y: 0, width: 1, height: 1))], snapshotHash: "")
                snapshot.snapshotHash = snapshot.hashForContent()
                let session = try env.sessions.createSession(snapshot: snapshot, mode: .manual, cameraID: nil, defaults: defaults)
                try env.layout.ensureSessionDirs(session.id)
                let path = "Sessions/\(session.id)/Originals/matrix.png"
                let file = try env.layout.absoluteURL(forRelativePath: path)
                try bytes.write(to: file)
                let request = IDFactory.new()
                let hash = Hashing.sha256Hex(bytes)
                let revision = try env.sessions.commitPhoto(sessionID: session.id, captureIndex: 1,
                    requestID: request, relativePath: path, sha256: scenario == "legacy" ? "" : hash,
                    width: 8, height: 8, orientation: 1, codec: "png", colorProfile: nil)
                if scenario == "rowSHA" { try env.db.run("UPDATE photo_revisions SET sha256='wrong' WHERE id=?", [.text(revision.id)]) }
                if scenario == "corrupt" { try Data([1,2,3]).write(to: file) }
                if scenario == "missing" { try FileManager.default.removeItem(at: file) }
                let intended = scenario == "path" ? path + ".wrong" : path
                let payload = SafetySaveService.SavePhotoIntentPayload(sessionID: scenario == "session" ? "other" : session.id,
                    captureIndex: scenario == "index" ? 2 : 1, requestID: scenario == "request" ? "other-request" : request,
                    intendedRelativePath: intended, tempRelativePath: intended + ".partial",
                    sha256: scenario == "emptyIntentSHA" ? "" : (scenario == "intentSHA" ? "wrong" : hash))
                let intent = try env.trashRepo.createIntent(opType: "savePhoto", rootID: scenario == "root" ? "other-root" : session.id,
                    payloadJSON: String(decoding: JSONEncoder().encode(payload), as: UTF8.self))
                let recovery = RecoveryService(db: env.db, layout: env.layout, sessions: env.sessions,
                    trashRepo: env.trashRepo, trashService: env.trashService)
                let report = await recovery.reconcileIntents()
                let valid = scenario == "valid" || scenario == "legacy"
                XCTAssertEqual(try env.trashRepo.getIntent(id: intent.id)?.status == .committed, valid, "\(captureFirst) \(scenario)")
                let after = try env.sessions.getDetail(sessionID: session.id)
                _ = await recovery.reconcileIntents()
                XCTAssertEqual(try env.sessions.getDetail(sessionID: session.id), after, "Recovery must not rewrite revisions/crop/current pointer")
                XCTAssertEqual(try env.db.scalarInt("SELECT COUNT(*) FROM photo_revisions"), 1)
                XCTAssertEqual(report.committedIntents, valid ? 1 : 0)
                if FileManager.default.fileExists(atPath: file.path), scenario != "corrupt" {
                    XCTAssertEqual(try Data(contentsOf: file), bytes)
                }
            }
        }
    }

    func testQA04UnicodeRestoreAcrossTwoDigitSuffixAndRollback() throws {
        let env = AppEnvironment(inMemory: true)
        let name = String(repeating: "ế", count: 80)
        let category = try env.frames.createCategory(name: name)
        try env.trashService.trashCategory(categoryID: category.id)
        _ = try env.frames.createCategory(name: name)
        for index in 1...9 { _ = try env.frames.createCategory(name: String(name.prefix(76)) + " (\(index))") }
        let item = try XCTUnwrap(env.trashRepo.find(rootType: .category, rootID: category.id))
        try env.db.run("CREATE TRIGGER qa_restore_category_fail BEFORE UPDATE OF lifecycle ON categories WHEN NEW.lifecycle='active' BEGIN SELECT RAISE(ABORT,'QA restore failure'); END")
        XCTAssertThrowsError(try env.trashService.restore(item))
        XCTAssertNotNil(try env.trashRepo.getItem(id: item.id))
        try env.db.run("DROP TRIGGER qa_restore_category_fail")
        try env.trashService.restore(item)
        let restored = try XCTUnwrap(env.db.query("SELECT name FROM categories WHERE id=?", [.text(category.id)]).first)
        XCTAssertEqual(restored["name"].stringValue, String(name.prefix(75)) + " (10)")
        XCTAssertEqual(restored["name"].stringValue.unicodeScalars.count, 80)
        XCTAssertNil(try env.trashRepo.getItem(id: item.id))
    }

    func testHF3RetakeSaveSafePointsClearCompletedRetryContext() async throws {
        for hold in [false, true] {
            let env = AppEnvironment(inMemory: true, camera: FakeCameraService())
            let frame = try env.frames.createConfiguredFrame(name: "Retake safe point", categoryID: nil,
                draft: FrameRevision(frameID: "", revisionNo: 1, canvasWidth: 512, canvasHeight: 768),
                slots: (1...3).map { FrameSlot(captureIndex: $0, x: 0.1, y: Double($0 - 1) * 0.3,
                    width: 0.8, height: 0.25) }, stagedOwnerID: IDFactory.new())
            let snapshot = try env.frames.createSnapshot(frameID: frame.id)
            let session = try env.sessions.createSession(snapshot: snapshot, mode: .manual, cameraID: nil,
                defaults: env.settings.sessionDefaultsSnapshot(), countdownSeconds: 0)
            let bytes = try ExportService.encode(cg: CGImage.createBlank(), format: .png, quality: 95)
            for index in 1...2 {
                _ = try await env.safetySave.savePhoto(sessionID: session.id, captureIndex: index,
                    payloadData: bytes, requestID: "seed-\(index)", width: 8, height: 8,
                    orientation: 1, codec: "png", colorProfile: nil)
            }
            let before = try XCTUnwrap(env.sessions.getDetail(sessionID: session.id))
            XCTAssertTrue(env.engine.adoptSession(record: before.session, snapshot: snapshot,
                committed: before.currentRevisions(), forReview: true))
            try env.engine.beginRetake(index: 1)
            let deadline = ContinuousClock.now + .seconds(5)
            while env.engine.state != .capturing(captureIndex: 1, kind: .retake),
                  env.engine.state != .persisting(captureIndex: 1, kind: .retake),
                  ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertTrue(env.engine.state == .capturing(captureIndex: 1, kind: .retake) ||
                          env.engine.state == .persisting(captureIndex: 1, kind: .retake))
            if hold { env.engine.holdAtSafePoint() } else { env.engine.pause() }
            while env.engine.committedShots[1]?.revisionNo != 2 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(env.engine.committedShots[1]?.revisionNo, 2)
            if hold { env.engine.releaseSafePointHold() }
            let after = try XCTUnwrap(env.sessions.getDetail(sessionID: session.id))
            XCTAssertTrue(env.engine.adoptSession(record: after.session, snapshot: snapshot,
                committed: after.currentRevisions(), forReview: false))
            XCTAssertTrue(env.engine.canCancelSession, "Saved retake must not leave a retry context after \(hold ? "navigation hold" : "pause")")
            env.engine.keepSessionAndExit()
        }
    }

    func testCropRetryFailureRetainsErrorAndDraftWithoutStuckSavingState() async throws {
        let env = AppEnvironment(inMemory: true)
        let frame = try env.frames.createConfiguredFrame(name: "Crop failure", categoryID: nil,
            draft: FrameRevision(frameID: "", revisionNo: 1, canvasWidth: 512, canvasHeight: 768),
            slots: [FrameSlot(captureIndex: 1, x: 0, y: 0, width: 1, height: 1)], stagedOwnerID: IDFactory.new())
        let snapshot = try env.frames.createSnapshot(frameID: frame.id)
        let session = try env.sessions.createSession(snapshot: snapshot, mode: .manual,
            cameraID: nil, defaults: env.settings.sessionDefaultsSnapshot())
        let bytes = try ExportService.encode(cg: CGImage.createBlank(), format: .png, quality: 95)
        _ = try await env.safetySave.savePhoto(sessionID: session.id, captureIndex: 1,
            payloadData: bytes, requestID: "crop-source", width: 8, height: 8,
            orientation: 1, codec: "png", colorProfile: nil)
        let vm = ReviewViewModel(env: env)
        let loaded = await vm.load(sessionID: session.id)
        XCTAssertTrue(loaded)
        vm.setCropMode(.fill)
        try env.db.run("CREATE TRIGGER qa_crop_retry_fail BEFORE UPDATE ON slot_placements BEGIN SELECT RAISE(ABORT,'QA crop retry failure'); END")
        vm.updatePlacement(scale: 1.2, isFinal: true)
        XCTAssertNotNil(vm.saveErrorMessage)
        await vm.retrySave()
        XCTAssertNotNil(vm.saveErrorMessage, "Failed retry must leave the existing retry control visible")
        XCTAssertTrue(vm.hasPendingEdits)
        XCTAssertFalse(vm.isSaving, "No write is in flight after a failed synchronous flush")
        try env.db.run("DROP TRIGGER qa_crop_retry_fail")
        await vm.retrySave()
        XCTAssertFalse(vm.hasPendingEdits)
        XCTAssertFalse(vm.isSaving)
        XCTAssertNil(vm.saveErrorMessage)
        let detail = try XCTUnwrap(env.sessions.getDetail(sessionID: session.id))
        XCTAssertEqual(detail.placements[snapshot.slots[0].id]?.scale, 1.2)
    }
}

private final class MainQueueGapProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let timer = DispatchSource.makeTimerSource(queue: .main)
    private var previous: UInt64 = 0
    private var maximum: UInt64 = 0
    func start() {
        lock.withLock { previous = DispatchTime.now().uptimeNanoseconds }
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                let now = DispatchTime.now().uptimeNanoseconds
                self.maximum = max(self.maximum, now - self.previous)
                self.previous = now
            }
        }
        timer.resume()
    }
    func stop() { timer.cancel() }
    var maxGapMilliseconds: Double { lock.withLock { Double(maximum) / 1_000_000 } }
}

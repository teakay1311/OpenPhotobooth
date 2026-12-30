import XCTest
import Foundation
import CoreGraphics
@testable import OpenPhotobooth

@MainActor
final class AuditPostHermesRegressionTests: XCTestCase {
    func testV14OutOfDomainCaptureIndicesReturnIssues() {
        for index in [0, -1, Int.max, Int.min] {
            let slots = [FrameSlot(captureIndex: index, x: 0, y: 0, width: 1, height: 1)]
            let issues = FrameValidator.validate(canvasWidth: 256, canvasHeight: 256,
                slots: slots, hasBackground: false, hasForeground: false,
                backgroundColorHex: "#FFFFFFFF")
            XCTAssertTrue(issues.contains { $0.code == "F-VAL-03" })
        }
    }
    private let auditRoot = FileManager.default.temporaryDirectory.appendingPathComponent("RenderAuditProbe", isDirectory: true)

    private func invalidGeometryPack(zOrder: Int) throws -> Data {
        let frame = PackFrame(frameId: "audit-invalid-geometry", name: "Audit invalid geometry", category: nil,
            canvas: PackCanvas(width: 256, height: 256),
            slots: [PackSlot(id: "audit-slot", captureIndex: 1, x: 2, y: 0, width: 0.5, height: 0.5,
                             rotationDegrees: 0, zOrder: zOrder, mask: "rectangle", cornerRadius: 0, cropMode: "fill")],
            assets: PackFrameAssets(background: nil, foreground: nil), backgroundColor: "#00000000",
            backgroundPlacement: nil, foregroundPlacement: nil, explicitWhite: nil)
        let manifest = PackManifest(schemaVersion: 1, packFormatVersion: 1,
            packId: "audit-invalid-geometry-pack", name: "Audit fixture", createdAt: "2026-11-21T00:00:00Z",
            frames: [frame], files: [])
        return try ZipArchive.archive(entries: [.init(name: "manifest.json", data: try JSONEncoder().encode(manifest))])
    }

    private func requireRejectedBeforeWrite(zOrder: Int) throws {
        let root = auditRoot.appendingPathComponent("runtime-\(UUID().uuidString)", isDirectory: true)
        let layout = try FileLayout(rootURL: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try SQLiteDatabase(path: ":memory:")
        try Schema.migrate(db, backupFolder: root.appendingPathComponent("backups", isDirectory: true))
        let assets = AssetStore(db: db, layout: layout)
        let frames = FrameRepository(db: db, assets: assets, layout: layout)
        let packs = FramePackService(frames: frames, assets: assets, layout: layout, db: db)
        let data = try invalidGeometryPack(zOrder: zOrder)
        let result = try FramePackService.validate(data: data)
        XCTAssertEqual(result.manifest.frames.count, 1)
        XCTAssertEqual(result.manifest.frames[0].slots[0].zOrder, zOrder)
        XCTAssertEqual(try frames.listFrames(includeTrashed: true).count, 0)
        FileHandle.standardError.write(Data("AUDIT-PACK validated zOrder=\(zOrder); entering applyImportDetailed\n".utf8))
        let statuses = try packs.applyImportDetailed(result: result,
            choices: [.init(packFrameID: "audit-invalid-geometry", policy: .copy, selected: true)], data: data)
        guard case .failedBeforeWrite(let message) = statuses["audit-invalid-geometry"] else {
            return XCTFail("Invalid external geometry must report failedBeforeWrite; got \(statuses)")
        }
        XCTAssertTrue(message.contains("canvas"), message)
        XCTAssertEqual(try frames.listFrames(includeTrashed: true).count, 0)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM frame_revisions"), 0)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM assets"), 0)
        FileHandle.standardError.write(Data("AUDIT-PACK rejected before write zOrder=\(zOrder): \(message)\n".utf8))
    }

    func testInvalidPackGeometryNormalZOrderReturnsTypedFailureBeforeWrite() throws {
        try requireRejectedBeforeWrite(zOrder: 0)
    }

    func testQA01ExtremePackInputFailsBeforeWrite() throws {
        try requireRejectedBeforeWrite(zOrder: Int.max)
    }
    func testHF10PackUsesOnlyManifestVerifiedAssets() async throws {
        let env = AppEnvironment(inMemory: true)
        await env.boot()
        let frame = try XCTUnwrap(env.frames.listReadyFrames().first { $0.name == "Dải 3 ảnh" })
        let rev = try XCTUnwrap(try env.frames.getRevision(id: XCTUnwrap(frame.currentRevisionID)))
        let fgID = try XCTUnwrap(rev.foregroundAssetID)
        let bgID = try XCTUnwrap(rev.backgroundAssetID)
        let fgInfo = try XCTUnwrap(env.assets.assetInfo(assetID: fgID))
        let bgData = try env.assets.loadData(assetID: bgID)
        let fgData = try env.assets.loadData(assetID: fgID)
        XCTAssertNotEqual(Hashing.sha256Hex(bgData), fgInfo.sha256)
        // A valid transparent PNG that would pass overlay validation if selected.
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.clear(CGRect(x: 0, y: 0, width: 64, height: 64))
        let transparentData = try ExportService.encode(cg: ctx.makeImage()!, format: .png, quality: 100)

        let original = try env.packService.buildPack(name: "shadow", frameIDs: [frame.id])
        let central = try ZipArchive.read(data: original)
        var entries: [ZipArchive.Entry] = []
        for entry in central {
            let data = try ZipArchive.extract(data: original, entry: entry, maxUncompressedBytes: 100_000_000)
            entries.append(.init(name: entry.name, data: data))
        }
        // Undeclared entries with a matching basename but different (valid) PNG bytes.
        for i in 0..<60 {
            entries.append(.init(name: "x\(i)/assets/\(fgInfo.sha256).png", data: transparentData))
        }
        let tampered = try ZipArchive.archive(entries: entries)
        let result = try env.packService.loadPack(data: tampered)
        let id = try XCTUnwrap(result.manifest.frames.first?.frameId)
        let statuses = try env.packService.applyImportDetailed(
            result: result,
            choices: [.init(packFrameID: id, policy: .copy, selected: true)],
            data: tampered)
        guard case .imported(let frameID)? = statuses[id] else {
            return XCTFail("Import failed: \(String(describing: statuses[id]))")
        }
        let imported = try XCTUnwrap(try env.frames.getFrame(id: frameID))
        let importedRev = try XCTUnwrap(try env.frames.getRevision(id: XCTUnwrap(imported.currentRevisionID)))
        let storedFG = try XCTUnwrap(env.assets.assetInfo(assetID: XCTUnwrap(importedRev.foregroundAssetID)))
        print("PACK_SHADOW_AUDIT declared=\(fgInfo.sha256.prefix(8)) imported=\(storedFG.sha256.prefix(8))")
        XCTAssertEqual(storedFG.sha256, fgInfo.sha256,
                       "Imported foreground must use the checksum-verified manifest asset")
        XCTAssertEqual(try env.assets.loadData(assetID: storedFG.id), fgData)
    }
    private var roots: [URL] = []

    private struct Fixture {
        let db: SQLiteDatabase
        let layout: FileLayout
        let frames: FrameRepository
        let sessions: SessionRepository
        let trashRepo: TrashRepository
        let trash: TrashService
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PersistenceAuditProbe-\(UUID().uuidString)", isDirectory: true)
        roots.append(root)
        let layout = try FileLayout(rootURL: root)
        let db = try SQLiteDatabase(path: ":memory:")
        try Schema.migrate(db)
        let assets = AssetStore(db: db, layout: layout)
        let frames = FrameRepository(db: db, assets: assets, layout: layout)
        let sessions = SessionRepository(db: db, layout: layout)
        let trashRepo = TrashRepository(db: db)
        let trash = TrashService(db: db, layout: layout, trashRepo: trashRepo, assets: assets)
        return Fixture(db: db, layout: layout, frames: frames, sessions: sessions, trashRepo: trashRepo, trash: trash)
    }

    override func tearDown() async throws {
        for root in roots { try FileManager.default.removeItem(at: root) }
        roots.removeAll()
    }

    private func emit(_ record: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
        print("PERSISTENCE_AUDIT_PROBE " + String(decoding: data, as: UTF8.self))
    }

    func testQA04CategoryRestoreBoundsAndLinks() throws {
        for repetition in 1...2 {
            for length in [76, 77, 80] {
                let f = try fixture()
                let name = String(repeating: "A", count: length)
                let original = try f.frames.createCategory(name: name)
                try f.trash.trashCategory(categoryID: original.id)
                let conflict = try f.frames.createCategory(name: name)
                let item = try XCTUnwrap(f.trashRepo.find(rootType: .category, rootID: original.id))
                var actualError: String?
                do { try f.trash.restore(item) }
                catch { actualError = error.localizedDescription }

                let originalRow = try XCTUnwrap(f.db.query("SELECT name,lifecycle FROM categories WHERE id=?", [.text(original.id)]).first)
                let conflictRow = try XCTUnwrap(f.db.query("SELECT name,lifecycle FROM categories WHERE id=?", [.text(conflict.id)]).first)
                let remainingItem = try f.trashRepo.getItem(id: item.id)
                let violations = try f.db.foreignKeyCheck()
                try emit([
                    "probe": "category_restore_name_boundary", "repetition": repetition,
                    "inputLength": length, "suffixNameLength": (name + " (1)").count,
                    "actualError": actualError as Any? ?? NSNull(),
                    "originalName": originalRow["name"].stringValue,
                    "originalLifecycle": originalRow["lifecycle"].stringValue,
                    "conflictLifecycle": conflictRow["lifecycle"].stringValue,
                    "trashStatus": remainingItem?.status.rawValue ?? "absent",
                    "foreignKeyViolations": violations
                ])
                XCTAssertNil(actualError)
                XCTAssertEqual(originalRow["name"].stringValue, String(name.prefix(76)) + " (1)")
                XCTAssertEqual(originalRow["lifecycle"].stringValue, "active")
                XCTAssertNil(remainingItem)
                XCTAssertEqual(conflictRow["name"].stringValue, name)
                XCTAssertEqual(conflictRow["lifecycle"].stringValue, "active")
                XCTAssertEqual(try f.db.scalarInt("SELECT COUNT(*) FROM categories"), 2)
                XCTAssertTrue(violations.isEmpty)
                XCTAssertNil(try f.db.integrityCheck())
            }
        }
    }

    private func png(red: CGFloat, blue: CGFloat) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 48,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: red, green: 0, blue: blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 48))
        return try ExportService.encode(cg: XCTUnwrap(context.makeImage()), format: .png, quality: 95)
    }

    /// Models a live save suspended between staging and promotion, not a process crash.
    /// Outcome fields are observations only; this probe does not assert quarantine/failure.
    func testQA02BootAndRecoveryPreserveActiveSave() async throws {
        for repetition in 1...2 {
            let f = try fixture()
            let frame = try f.frames.createEmptyFrame(name: "Live save probe", categoryID: nil,
                                                      canvasWidth: 256, canvasHeight: 384)
            let draft = FrameRevision(frameID: frame.id, revisionNo: 1, canvasWidth: 256, canvasHeight: 384)
            _ = try f.frames.commitRevision(frameID: frame.id, draft: draft,
                slots: [FrameSlot(captureIndex: 1, x: 0.1, y: 0.1, width: 0.8, height: 0.8)])
            let snapshot = try f.frames.createSnapshot(frameID: frame.id)
            let defaults = SessionDefaultsSnapshot(presetID: nil, presetName: nil,
                presetResolvedParameters: .neutral, presetIntensity: 0,
                color: .neutral, skinSmooth: 0, outputMirror: false)
            let session = try f.sessions.createSession(snapshot: snapshot, mode: .manual,
                cameraID: nil, defaults: defaults)
            try f.layout.ensureSessionDirs(session.id)
            let coordinator = OperationCoordinator.shared
            let liveSaveToken = try coordinator.acquire(key: "session:\(session.id)", reason: "QA live SafetySave between stage and promotion")
            defer { liveSaveToken.release() }
            let bytes = try png(red: 1, blue: 0)
            let path = "Sessions/\(session.id)/Originals/live-save.png"
            let payload = SafetySaveService.SavePhotoIntentPayload(sessionID: session.id,
                captureIndex: 1, requestID: IDFactory.new(), intendedRelativePath: path,
                tempRelativePath: path + ".partial", sha256: Hashing.sha256Hex(bytes))
            let intent = try f.trashRepo.createIntent(opType: "savePhoto", rootID: session.id,
                payloadJSON: String(decoding: JSONEncoder().encode(payload), as: UTF8.self))
            let partial = try f.layout.absoluteURL(forRelativePath: payload.tempRelativePath)
            try bytes.write(to: partial)
            try f.trashRepo.updateIntent(id: intent.id, status: .filesStaged)

            let beforeIntent = try XCTUnwrap(f.trashRepo.getIntent(id: intent.id))
            let beforeQuarantine = try FileManager.default.contentsOfDirectory(atPath: f.layout.quarantineDir.path)
            let beforeBusy = coordinator.isSessionBusy(session.id).busy
            XCTAssertTrue(beforeBusy)
            XCTAssertEqual(beforeIntent.status, .filesStaged)
            XCTAssertEqual(Hashing.sha256Hex(fileURL: partial), payload.sha256)
            XCTAssertNotNil(CGImage.createFrom(data: try Data(contentsOf: partial)))
            XCTAssertEqual(try f.db.scalarInt("SELECT COUNT(*) FROM photo_revisions"), 0)

            let recovery = RecoveryService(db: f.db, layout: f.layout, sessions: f.sessions,
                trashRepo: f.trashRepo, trashService: f.trash)
            let report = await recovery.runOnLaunch()
            let afterIntent = try XCTUnwrap(f.trashRepo.getIntent(id: intent.id))
            let afterQuarantine = try FileManager.default.contentsOfDirectory(at: f.layout.quarantineDir,
                includingPropertiesForKeys: nil)
            let newQuarantine = afterQuarantine.filter { !beforeQuarantine.contains($0.lastPathComponent) }
            let afterBusy = coordinator.isSessionBusy(session.id).busy
            let partialExistsAfter = FileManager.default.fileExists(atPath: partial.path)
            let observedHashes = newQuarantine.map { Hashing.sha256Hex(fileURL: $0) ?? "unreadable" }
            try emit([
                "probe": "launch_recovery_during_live_staged_save", "repetition": repetition,
                "model": "live save suspended after files_staged while session token remains held; not crash recovery",
                "beforeLockBusy": beforeBusy, "afterLockBusy": afterBusy,
                "beforeIntentStatus": beforeIntent.status.rawValue,
                "afterIntentStatus": afterIntent.status.rawValue,
                "beforePartialExists": true, "afterPartialExists": partialExistsAfter,
                "beforePartialSHA": payload.sha256,
                "newQuarantineFiles": newQuarantine.map(\.lastPathComponent),
                "newQuarantineSHA": observedHashes,
                "reportCommittedIntents": report.committedIntents,
                "reportQuarantinedFiles": report.quarantinedFiles,
                "reportOrphanedFiles": report.orphanedFiles,
                "reportIssues": report.issues,
                "reportHasProblems": report.hasProblems,
                "sessionStatusAfter": try f.sessions.getSession(id: session.id)?.status.rawValue ?? "absent",
                "photoRevisionCountAfter": try f.db.scalarInt("SELECT COUNT(*) FROM photo_revisions"),
                "foreignKeyViolations": try f.db.foreignKeyCheck()
            ])
            XCTAssertTrue(partialExistsAfter)
            XCTAssertEqual(afterIntent.status, .filesStaged)
            XCTAssertEqual(try f.sessions.getSession(id: session.id)?.status, .inProgress)
            XCTAssertEqual(report.quarantinedFiles, 0)
            XCTAssertEqual(report.orphanedFiles, 0)
            XCTAssertTrue(afterBusy, "The simulated live save still owns its session token")
            XCTAssertTrue(try f.db.foreignKeyCheck().isEmpty)
            XCTAssertNil(try f.db.integrityCheck())
        }
    }

    func testQA05RecoveryVerifiesIdentityAndBytes() async throws {
        for repetition in 1...2 {
            for replaceBytes in [false, true] {
                let f = try fixture()
                let frame = try f.frames.createEmptyFrame(name: "Framed probe", categoryID: nil,
                                                          canvasWidth: 256, canvasHeight: 384)
                let draft = FrameRevision(frameID: frame.id, revisionNo: 1, canvasWidth: 256, canvasHeight: 384)
                _ = try f.frames.commitRevision(frameID: frame.id, draft: draft,
                    slots: [FrameSlot(captureIndex: 1, x: 0.1, y: 0.1, width: 0.8, height: 0.8)])
                try f.frames.setValidationStatus(frameID: frame.id, status: .ready)
                let snapshot = try f.frames.createSnapshot(frameID: frame.id)
                let defaults = SessionDefaultsSnapshot(presetID: nil, presetName: nil,
                    presetResolvedParameters: .neutral, presetIntensity: 0,
                    color: .neutral, skinSmooth: 0, outputMirror: false)
                let session = try f.sessions.createSession(snapshot: snapshot, mode: .manual,
                    cameraID: nil, defaults: defaults)
                XCTAssertNil(session.defaults.plannedCaptureCount)
                try f.layout.ensureSessionDirs(session.id)
                let originalBytes = try png(red: 1, blue: 0)
                let otherBytes = try png(red: 0, blue: 1)
                XCTAssertNotEqual(Hashing.sha256Hex(originalBytes), Hashing.sha256Hex(otherBytes))
                let requestID = IDFactory.new()
                let path = "Sessions/\(session.id)/Originals/probe.png"
                let file = try f.layout.absoluteURL(forRelativePath: path)
                let payload = SafetySaveService.SavePhotoIntentPayload(sessionID: session.id,
                    captureIndex: 1, requestID: requestID, intendedRelativePath: path,
                    tempRelativePath: path + ".partial", sha256: Hashing.sha256Hex(originalBytes))
                XCTAssertNil(payload.resetCropSnapshotID)
                let intent = try f.trashRepo.createIntent(opType: "savePhoto", rootID: session.id,
                    payloadJSON: String(decoding: JSONEncoder().encode(payload), as: UTF8.self))
                try originalBytes.write(to: file)
                let revision = try f.sessions.commitPhoto(sessionID: session.id, captureIndex: 1,
                    requestID: requestID, relativePath: path, sha256: payload.sha256,
                    width: 32, height: 48, orientation: 1, codec: "png", colorProfile: nil)
                if replaceBytes { try otherBytes.write(to: file) }
                let actualBytes = try Data(contentsOf: file)
                XCTAssertNotNil(CGImage.createFrom(data: actualBytes), "Replacement remains a valid image")
                var verificationFailed = false
                do { _ = try f.sessions.verifiedPhotoImage(revision) }
                catch { verificationFailed = true }
                let recovery = RecoveryService(db: f.db, layout: f.layout, sessions: f.sessions,
                    trashRepo: f.trashRepo, trashService: f.trash)
                let report = await recovery.reconcileIntents()
                let actualStatus = try XCTUnwrap(f.trashRepo.getIntent(id: intent.id)).status
                let violations = try f.db.foreignKeyCheck()
                try emit([
                    "probe": "framed_committed_recovery", "repetition": repetition,
                    "replacedBytes": replaceBytes, "payloadSHA": payload.sha256,
                    "actualSHA": Hashing.sha256Hex(actualBytes),
                    "verifiedPhotoImageFailed": verificationFailed,
                    "reportCommittedIntents": report.committedIntents,
                    "reportIssues": report.issues, "reportHasProblems": report.hasProblems,
                    "intentStatus": actualStatus.rawValue,
                    "foreignKeyViolations": violations
                ])
                XCTAssertEqual(verificationFailed, replaceBytes)
                XCTAssertEqual(report.committedIntents, replaceBytes ? 0 : 1)
                XCTAssertEqual(report.hasProblems, replaceBytes)
                XCTAssertEqual(report.issues.isEmpty, !replaceBytes)
                XCTAssertEqual(actualStatus, replaceBytes ? .failed : .committed)
                XCTAssertEqual(try Data(contentsOf: file), actualBytes)
                XCTAssertTrue(violations.isEmpty)
                XCTAssertNil(try f.db.integrityCheck())
            }
        }
    }

    func testQA02CompletedBootIsNotRepeatedByNewWindow() async throws {
        let env = AppEnvironment(inMemory: true)
        await env.boot()
        let frame = try XCTUnwrap(env.frames.listReadyFrames().first)
        let snapshot = try env.frames.createSnapshot(frameID: frame.id)
        let session = try env.sessions.createSession(snapshot: snapshot, mode: .manual,
            cameraID: nil, defaults: env.settings.sessionDefaultsSnapshot())
        await env.boot()
        XCTAssertEqual(try env.sessions.getSession(id: session.id)?.status, .inProgress)
    }

    func testQA02FailedBootDefersCleanupAndCanRetry() async throws {
        let env = AppEnvironment(inMemory: true)
        try env.db.run("CREATE TRIGGER qa_seed_version_fail BEFORE INSERT ON app_state WHEN NEW.key='seedVersion' BEGIN SELECT RAISE(ABORT, 'QA seed version failure'); END")
        await env.boot()
        XCTAssertFalse(env.trashScheduler.isRunning)
        try env.db.run("DROP TRIGGER qa_seed_version_fail")
        await env.boot()
        XCTAssertTrue(env.trashScheduler.isRunning)
        XCTAssertEqual(try env.frames.listReadyFrames().count, 9)
    }

    func testV05RecoveryRetainsPendingFinalAfterDatabaseFailure() async throws {
        let env = AppEnvironment(inMemory: true)
        await env.boot()
        let frame = try XCTUnwrap(env.frames.listReadyFrames().first)
        let snapshot = try env.frames.createSnapshot(frameID: frame.id)
        let session = try env.sessions.createSession(snapshot: snapshot, mode: .manual,
            cameraID: nil, defaults: env.settings.sessionDefaultsSnapshot())
        try env.layout.ensureSessionDirs(session.id)
        let bytes = try png(red: 1, blue: 0)
        let path = "Sessions/\(session.id)/Originals/pending.png"
        let payload = SafetySaveService.SavePhotoIntentPayload(sessionID: session.id, captureIndex: 1,
            requestID: IDFactory.new(), intendedRelativePath: path, tempRelativePath: path + ".partial",
            sha256: Hashing.sha256Hex(bytes))
        let intent = try env.trashRepo.createIntent(opType: "savePhoto", rootID: session.id,
            payloadJSON: String(decoding: JSONEncoder().encode(payload), as: UTF8.self))
        let file = try env.layout.absoluteURL(forRelativePath: path)
        try bytes.write(to: file)
        try env.db.run("CREATE TRIGGER qa_commit_fail BEFORE INSERT ON photo_revisions BEGIN SELECT RAISE(ABORT, 'QA commit failure'); END")
        let recovery = RecoveryService(db: env.db, layout: env.layout, sessions: env.sessions,
            trashRepo: env.trashRepo, trashService: env.trashService)
        let failed = await recovery.runOnLaunch()
        XCTAssertFalse(failed.issues.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(Hashing.sha256Hex(fileURL: file), payload.sha256)
        XCTAssertNotEqual(try env.trashRepo.getIntent(id: intent.id)?.status, .failed)
        try env.db.run("DROP TRIGGER qa_commit_fail")
        let retried = await recovery.runOnLaunch()
        XCTAssertEqual(retried.committedIntents, 1)
        XCTAssertEqual(try env.trashRepo.getIntent(id: intent.id)?.status, .committed)
    }

    func testHF9ExistingSnapshotPinsAreRepairedForFramedSession() async throws {
        let env = AppEnvironment(inMemory: true)
        await env.boot()
        let frame = try XCTUnwrap(env.frames.listReadyFrames().first { $0.name == "Dải 3 ảnh" })
        let snapshot = try env.frames.createSnapshot(frameID: frame.id)
        try env.db.run("DELETE FROM asset_references WHERE owner_type='frame_snapshot' AND owner_id=?", [.text(snapshot.id)])
        _ = try env.sessions.createSession(snapshot: snapshot, mode: .manual, cameraID: nil,
            defaults: env.settings.sessionDefaultsSnapshot())
        XCTAssertEqual(try env.db.scalarInt("SELECT COUNT(*) FROM asset_references WHERE owner_type='frame_snapshot' AND owner_id=?", [.text(snapshot.id)]), 2)
    }

    func testHF9SnapshotPinsSurviveRelaunchAndSourcePurge() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SnapshotReopen-\(UUID().uuidString)")
        roots.append(root)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "SnapshotReopen-\(UUID().uuidString)"))
        let env = AppEnvironment(customRoot: root, customDefaults: defaults, camera: FakeCameraService())
        await env.boot()
        let frame = try XCTUnwrap(env.frames.listReadyFrames().first { $0.name == "Dải 3 ảnh" })
        let snapshot = try env.frames.createSnapshot(frameID: frame.id)
        let foreground = try XCTUnwrap(snapshot.foreground?.assetID)
        let bytes = try env.assets.loadData(assetID: foreground)
        _ = try env.sessions.createSession(snapshot: snapshot, mode: .manual, cameraID: nil,
            defaults: env.settings.sessionDefaultsSnapshot())
        try env.db.run("DELETE FROM asset_references WHERE owner_type='frame_snapshot' AND owner_id=?", [.text(snapshot.id)])
        env.trashScheduler.stop()
        let reopened = AppEnvironment(customRoot: root, customDefaults: defaults, camera: FakeCameraService())
        await reopened.boot()
        XCTAssertEqual(try reopened.db.scalarInt("SELECT COUNT(*) FROM asset_references WHERE owner_type='frame_snapshot' AND owner_id=?", [.text(snapshot.id)]), 2)
        try reopened.trashService.trashFrame(frameID: frame.id)
        let item = try XCTUnwrap(reopened.trashRepo.find(rootType: .frame, rootID: frame.id))
        XCTAssertTrue(reopened.trashService.purge(item))
        _ = try reopened.assets.collectGarbage()
        XCTAssertEqual(try reopened.assets.loadData(assetID: foreground), bytes)
        XCTAssertTrue(try reopened.db.foreignKeyCheck().isEmpty)
        reopened.trashScheduler.stop()
    }

    func testV06AssetReadsAndDedupeRejectEscapingSymlink() async throws {
        let env = AppEnvironment(inMemory: true)
        let bytes = try png(red: 1, blue: 0)
        let asset = try env.assets.store(data: bytes, mediaType: "image/png", purpose: "foreground",
            ownerType: "frame_revision", ownerID: "original")
        let path = try env.layout.absoluteURL(forRelativePath: asset.relativePath)
        let outside = env.layout.rootURL.deletingLastPathComponent().appendingPathComponent("OutsideSentinel-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: outside) }
        try bytes.write(to: outside)
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: outside)
        XCTAssertThrowsError(try env.assets.loadData(assetID: asset.id))
        XCTAssertThrowsError(try env.assets.store(data: bytes, mediaType: "image/png", purpose: "foreground",
            ownerType: "frame_revision", ownerID: "new-owner"))
        XCTAssertEqual(try env.db.scalarInt("SELECT COUNT(*) FROM asset_references WHERE owner_id='new-owner'"), 0)
        XCTAssertEqual(try Data(contentsOf: outside), bytes)
    }

    func testV07DedupeRestoresQuarantineOnlyWithVerifiedBytes() throws {
        let f = try fixture()
        let assets = AssetStore(db: f.db, layout: f.layout)
        let bytes = try png(red: 1, blue: 0)
        let asset = try assets.store(data: bytes, mediaType: "image/png", purpose: "foreground",
            ownerType: "frame_revision", ownerID: "first")
        try f.db.run("UPDATE assets SET storage_state='quarantined' WHERE id=?", [.text(asset.id)])
        let restored = try assets.store(data: bytes, mediaType: "image/png", purpose: "foreground",
            ownerType: "frame_revision", ownerID: "retry")
        XCTAssertEqual(restored.id, asset.id)
        XCTAssertEqual(try assets.loadData(assetID: restored.id), bytes)
        let file = try f.layout.absoluteURL(forRelativePath: asset.relativePath)
        try png(red: 0, blue: 1).write(to: file)
        try f.db.run("UPDATE assets SET storage_state='quarantined' WHERE id=?", [.text(asset.id)])
        XCTAssertThrowsError(try assets.store(data: bytes, mediaType: "image/png", purpose: "foreground",
            ownerType: "frame_revision", ownerID: "bad-retry"))
        XCTAssertEqual(try f.db.scalarInt("SELECT COUNT(*) FROM asset_references WHERE owner_id='bad-retry'"), 0)
    }

    func testV09NewAssetWriteRollsBackFileOnDatabaseFailure() throws {
        let f = try fixture()
        let assets = AssetStore(db: f.db, layout: f.layout)
        try f.db.run("CREATE TRIGGER qa_asset_fail BEFORE INSERT ON assets BEGIN SELECT RAISE(ABORT, 'QA asset insert failure'); END")
        XCTAssertThrowsError(try assets.store(data: png(red: 1, blue: 0), mediaType: "image/png",
            purpose: "foreground", ownerType: "frame_revision", ownerID: "failed"))
        let files = FileManager.default.enumerator(at: f.layout.rootURL.appendingPathComponent("Assets"),
            includingPropertiesForKeys: [.isRegularFileKey])?.allObjects as? [URL] ?? []
        XCTAssertTrue(files.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }.isEmpty)
        XCTAssertEqual(try f.db.scalarInt("SELECT COUNT(*) FROM assets"), 0)
    }
    private func jpegBytes() throws -> Data {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: 200, height: 200, bitsPerComponent: 8,
                            bytesPerRow: 0, space: cs,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        return try ExportService.encode(cg: ctx.makeImage()!, format: .jpeg, quality: 90)
    }

    func testHF1PasteStopsOnFailedDraftFlush() async throws {
        let env = AppEnvironment(inMemory: true)
        await env.boot()
        let frame = try XCTUnwrap(env.frames.listReadyFrames().first { $0.name == "Dải 3 ảnh" })
        let snap = try env.frames.createSnapshot(frameID: frame.id)
        let rec = try env.sessions.createSession(snapshot: snap, mode: .automatic, cameraID: nil,
                                                 defaults: env.settings.sessionDefaultsSnapshot())
        let jpeg = try jpegBytes()
        for idx in snap.requiredIndices.sorted() {
            _ = try await env.safetySave.savePhoto(sessionID: rec.id, captureIndex: idx,
                                                    payloadData: jpeg, requestID: "req-\(idx)",
                                                    width: 200, height: 200, orientation: 1,
                                                    codec: "jpeg", colorProfile: nil)
        }
        try env.sessions.setStatus(sessionID: rec.id, status: .reviewable)

        let vm = ReviewViewModel(env: env)
        await vm.load(sessionID: rec.id)
        vm.selectPhoto(index: 1)
        vm.setColorValue("exposure", 40) // 0.4
        let flushed = await vm.flushPendingEdits()
        XCTAssertTrue(flushed)
        vm.copyColorAdjustments()

        // Create a pending draft on photo 2 that cannot be saved yet.
        vm.selectPhoto(index: 2)
        vm.setColorValue("exposure", 80) // 0.8
        try env.db.run("""
            CREATE TRIGGER qa_paste_block_draft BEFORE INSERT ON photo_adjustments
            WHEN NEW.overrides_json LIKE '%0.8%'
            BEGIN SELECT RAISE(ABORT, 'QA draft failure'); END
            """)
        let beforePaste = try env.sessions.getDetail(sessionID: rec.id)?.overrides[2]
        await vm.pasteColorAdjustments()
        XCTAssertEqual(try env.sessions.getDetail(sessionID: rec.id)?.overrides[2], beforePaste,
                       "Paste must stop when pending draft cannot flush")
        try env.db.run("DROP TRIGGER qa_paste_block_draft")

        // A later flush (e.g. before export) must not overwrite what paste saved.
        _ = await vm.flushPendingEdits()
        XCTAssertEqual(try env.sessions.getDetail(sessionID: rec.id)?.overrides[2]?.color?.exposure ?? -1, 0.8, accuracy: 0.001)
        await vm.pasteColorAdjustments()
        _ = await vm.flushPendingEdits()
        let detail = try XCTUnwrap(try env.sessions.getDetail(sessionID: rec.id))
        let got = detail.overrides[2]?.color?.exposure ?? -1
        print("PASTE_AUDIT finalExposure=\(got)")
        XCTAssertEqual(got, 0.4, accuracy: 0.001,
                       "Pasted exposure must remain; failed pending draft must not overwrite it")
    }
    func testHF3RetakeThenContinueRemainsCancellable() async throws {
        let env = AppEnvironment(inMemory: true, camera: FakeCameraService())
        await env.boot()
        let frame = try XCTUnwrap(env.frames.listReadyFrames().first { $0.name == "Dải 3 ảnh" })
        let snap = try env.frames.createSnapshot(frameID: frame.id)
        let rec = try env.sessions.createSession(snapshot: snap, mode: .automatic, cameraID: "fake-built-in",
                                                 defaults: env.settings.sessionDefaultsSnapshot())
        let jpeg = try jpegBytes()
        for idx in [1, 2] { // slot 3 intentionally missing so the session can be resumed
            _ = try await env.safetySave.savePhoto(sessionID: rec.id, captureIndex: idx,
                                                    payloadData: jpeg, requestID: "r\(idx)",
                                                    width: 200, height: 200, orientation: 1,
                                                    codec: "jpeg", colorProfile: nil)
        }
        try env.sessions.setStatus(sessionID: rec.id, status: .reviewable)
        let before = try XCTUnwrap(try env.sessions.getDetail(sessionID: rec.id))
        let engine = env.engine
        XCTAssertTrue(engine.adoptSession(record: before.session, snapshot: snap,
                                          committed: before.currentRevisions(), forReview: true))
        try engine.beginRetake(index: 1)
        let deadline = ContinuousClock.now + .seconds(5)
        while engine.state != .reviewing && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(engine.state, .reviewing)

        let after = try XCTUnwrap(try env.sessions.getDetail(sessionID: rec.id))
        XCTAssertTrue(engine.adoptSession(record: after.session, snapshot: snap,
                                          committed: after.currentRevisions(), forReview: false))
        XCTAssertEqual(engine.state, .ready)
        XCTAssertFalse(engine.allShotsCommitted)
        XCTAssertTrue(engine.canCancelSession, "Resumed incomplete session must remain cancellable after a completed retake")
    }
    func testHF4SeedFailureRetryIsAtomicAndPreservesUserFrames() async throws {
        let env = AppEnvironment(inMemory: true)
        try env.db.run("""
            CREATE TRIGGER qa_seed_fail BEFORE INSERT ON frame_revisions
            WHEN (SELECT COUNT(*) FROM frame_revisions) >= 1
            BEGIN SELECT RAISE(ABORT, 'QA seed failure'); END
            """)
        _ = try? FrameSeeder.seedIfNeeded(db: env.db, frameRepo: env.frames,
                                          presetRepo: env.presets, assets: env.assets)
        try env.db.run("DROP TRIGGER qa_seed_fail")
        try FrameSeeder.seedIfNeeded(db: env.db, frameRepo: env.frames,
                                     presetRepo: env.presets, assets: env.assets)
        let ready = try env.frames.listReadyFrames()
        print("SEED_AUDIT readyCount=\(ready.count) allFrames=\(try env.frames.listFrames().map { "\($0.name):\($0.validationStatus.rawValue)" })")
        XCTAssertEqual(ready.count, 9, "Retry must finish configuring every built-in frame")
    }

    func testHF9CorruptSnapshotBlocksDestructiveCleanup() async throws {
        let env = AppEnvironment(inMemory: true)
        await env.boot()
        let frame = try XCTUnwrap(env.frames.listReadyFrames().first { $0.name == "Dải 3 ảnh" })
        let snapshot = try env.frames.createSnapshot(frameID: frame.id)
        let foreground = try XCTUnwrap(snapshot.foreground?.assetID)
        let bytes = try env.assets.loadData(assetID: foreground)
        _ = try env.sessions.createSession(snapshot: snapshot, mode: .manual, cameraID: nil,
            defaults: env.settings.sessionDefaultsSnapshot())
        try env.db.run("DELETE FROM asset_references WHERE owner_type='frame_snapshot' AND owner_id=?", [.text(snapshot.id)])
        try env.db.run("UPDATE frame_snapshots SET snapshot_json='{}' WHERE id=?", [.text(snapshot.id)])
        try env.trashService.trashFrame(frameID: frame.id)
        let item = try XCTUnwrap(env.trashRepo.find(rootType: .frame, rootID: frame.id))
        XCTAssertFalse(env.trashService.purge(item))
        XCTAssertNotNil(try env.frames.getFrame(id: frame.id))
        XCTAssertThrowsError(try env.assets.collectGarbage())
        XCTAssertEqual(try env.assets.loadData(assetID: foreground), bytes)
    }
    func testQA06EditorStagingCleanupPreservesSharedAssets() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("UIAuditProbe")
            .appendingPathComponent("probe-data-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "UIAuditProbe-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let env = AppEnvironment(inMemory: true, customRoot: root, customDefaults: defaults,
                                 camera: FakeCameraService())
        XCTAssertNil(env.launchError)
        let draft = FrameRevision(frameID: "", revisionNo: 1, canvasWidth: 512, canvasHeight: 768,
                                  backgroundColorHex: "#00000000")
        let frame = try env.frames.createConfiguredFrame(name: "UI audit normal editor",
            categoryID: nil, draft: draft, slots: FrameSeeder.slotsFor(spec: .photostrip),
            stagedOwnerID: IDFactory.new())
        let oldRevision = frame.currentRevisionID
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 512, height: 768,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 0.12, green: 0.34, blue: 0.56, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 512, height: 768))
        let bytes = try ExportService.encode(cg: XCTUnwrap(ctx.makeImage()), format: .png, quality: 95)
        let source = root.appendingPathComponent("layer.png")
        try bytes.write(to: source)

        env.openFrameEditor(frameID: frame.id)
        var vm: FrameEditorViewModel? = FrameEditorViewModel(env: env)
        weak var weakVM = vm
        vm?.load(frameID: frame.id)
        await vm?.importLayer(url: source, role: .frameBackground)
        let importedID = try XCTUnwrap(vm?.backgroundAssetID)
        let asset = try XCTUnwrap(env.assets.assetInfo(assetID: importedID))
        let assetURL = try env.layout.absoluteURL(forRelativePath: asset.relativePath)
        let stagedBefore = try env.db.scalarInt("SELECT COUNT(*) FROM asset_references WHERE owner_id LIKE 'editor-%'")
        XCTAssertEqual(stagedBefore, 1, "Probe must create one editor-only asset reference")
        env.frameEditorHasChanges = true
        env.pendingNavigationRoute = .frames
        env.confirmLeaveFrameEditor()
        // Mirrors normal FrameEditorView.onDisappear; imported-mode cleanup is intentionally absent.
        env.frameEditorDraft = nil
        env.frameEditorHasChanges = false
        env.frameEditorSaveHandler = nil
        vm = nil
        XCTAssertNil(weakVM, "The editor must actually be released before checking cleanup")
        let collected = try env.assets.collectGarbage()
        let stagedAfter = try env.db.scalarInt("SELECT COUNT(*) FROM asset_references WHERE owner_id LIKE 'editor-%'")
        let info: [String: Any] = ["stagedBefore": stagedBefore, "stagedAfter": stagedAfter,
            "collected": collected, "assetStillExists": FileManager.default.fileExists(atPath: assetURL.path),
            "frameRevisionUnchanged": try env.frames.getFrame(id: frame.id)?.currentRevisionID == oldRevision]
        let evidence = try JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys])
        print("UI_AUDIT_PROBE " + String(decoding: evidence, as: UTF8.self))
        XCTAssertEqual(stagedAfter, 0, "Discarding a normal editor must release its temporary imported assets")
        XCTAssertNil(env.assets.assetInfo(assetID: importedID), "Garbage collection must reclaim discarded editor-only assets")
        XCTAssertFalse(FileManager.default.fileExists(atPath: assetURL.path))
        XCTAssertEqual(try env.frames.getFrame(id: frame.id)?.currentRevisionID, oldRevision)
        XCTAssertTrue(try env.db.foreignKeyCheck().isEmpty)
    }

    func testQA03NumericDraftCommitsThroughEverySavePath() async throws {
        let env = AppEnvironment(inMemory: true, camera: FakeCameraService())
        let draft = FrameRevision(frameID: "", revisionNo: 1, canvasWidth: 512, canvasHeight: 768)
        let frame = try env.frames.createConfiguredFrame(name: "Numeric QA", categoryID: nil, draft: draft,
            slots: [FrameSlot(captureIndex: 1, x: 0.06, y: 0.06, width: 0.42, height: 0.42),
                    FrameSlot(captureIndex: 2, x: 0.52, y: 0.52, width: 0.42, height: 0.42)],
            stagedOwnerID: IDFactory.new())
        let vm = FrameEditorViewModel(env: env)
        vm.load(frameID: frame.id)
        let first = try XCTUnwrap(vm.slots.first?.id)
        let second = try XCTUnwrap(vm.slots.last?.id)
        vm.selectedSlotID = first
        vm.setNumericText("0,100", slotID: first, field: .x)
        XCTAssertTrue(vm.hasAnyChanges)
        XCTAssertTrue(vm.canSave)
        let saved = await vm.save()
        XCTAssertTrue(saved)
        let revision = try XCTUnwrap(env.frames.getFrame(id: frame.id)?.currentRevisionID)
        XCTAssertEqual(try env.frames.getSlots(revisionID: revision).first?.x ?? -1, 0.1, accuracy: 0.0001)
        let count = try env.db.scalarInt("SELECT COUNT(*) FROM frame_revisions WHERE frame_id=?", [.text(frame.id)])
        for text in ["", "NaN", "Infinity", "abc"] {
            vm.setNumericText(text, slotID: first, field: .x)
            let invalidSaved = await vm.save()
            XCTAssertFalse(invalidSaved)
            XCTAssertEqual(vm.numericText(slotID: first, field: .x), "0.100")
        }
        XCTAssertEqual(try env.db.scalarInt("SELECT COUNT(*) FROM frame_revisions WHERE frame_id=?", [.text(frame.id)]), count)
        vm.setNumericText("0.200", slotID: first, field: .x)
        vm.selectedSlotID = second
        XCTAssertEqual(vm.slots.first?.x ?? -1, 0.2, accuracy: 0.0001)
        XCTAssertEqual(vm.slots.last?.x ?? -1, 0.52, accuracy: 0.0001)
        vm.undo()
        XCTAssertEqual(vm.slots.first?.x ?? -1, 0.1, accuracy: 0.0001)
        vm.setNumericText("0.250", slotID: first, field: .x)
        vm.revertNumericDraft(slotID: first, field: .x)
        XCTAssertEqual(vm.numericText(slotID: first, field: .x), "0.100")
    }
}

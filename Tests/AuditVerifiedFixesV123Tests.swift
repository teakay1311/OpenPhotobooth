import XCTest
import Foundation
import CoreGraphics
@testable import OpenPhotobooth

@MainActor
final class AuditVerifiedFixesV123Tests: XCTestCase {
    private func image(width: Int = 256, height: Int = 384) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func frame(_ env: AppEnvironment) throws -> Frame {
        let draft = FrameRevision(frameID: "", revisionNo: 1, canvasWidth: 512, canvasHeight: 768,
                                  backgroundColorHex: "#00000000")
        let slots = FrameSeeder.slotsFor(spec: .photostrip)
        return try env.frames.createConfiguredFrame(name: "QA frame", categoryID: nil,
            draft: draft, slots: slots, stagedOwnerID: IDFactory.new())
    }

    private func sharedSlotSnapshot(_ env: AppEnvironment) throws -> FrameSnapshot {
        var snapshot = try env.frames.createSnapshot(frameID: frame(env).id)
        // Exercise the persisted snapshot format without changing frame editor validation.
        var duplicate = try XCTUnwrap(snapshot.slots.first { $0.captureIndex == 1 })
        duplicate.id = IDFactory.new()
        duplicate.zOrder = snapshot.slots.count
        snapshot.slots.append(duplicate)
        snapshot.snapshotHash = snapshot.hashForContent()
        let json = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        try env.db.run("UPDATE frame_snapshots SET snapshot_json=?, snapshot_hash=? WHERE id=?",
                       [.text(json), .text(snapshot.snapshotHash), .text(snapshot.id)])
        return snapshot
    }

    private func reviewableSession(_ env: AppEnvironment, snapshot: FrameSnapshot) async throws -> SessionDetail {
        let session = try env.sessions.createSession(snapshot: snapshot, mode: .manual,
            cameraID: nil, defaults: env.settings.sessionDefaultsSnapshot(),
            countdownSeconds: 0, intermissionSeconds: 0)
        let source = try image()
        let bytes = try ExportService.encode(cg: source, format: .png, quality: 95)
        for index in snapshot.requiredIndices.sorted() {
            _ = try await env.safetySave.savePhoto(sessionID: session.id, captureIndex: index,
                payloadData: bytes, requestID: IDFactory.new(), width: source.width, height: source.height,
                orientation: 1, codec: "png", colorProfile: "sRGB")
        }
        try env.sessions.setStatus(sessionID: session.id, status: .reviewable)
        return try XCTUnwrap(env.sessions.getDetail(sessionID: session.id))
    }

    func testBUG01GarbageCollectionRespectsFrameRevisionForeignKeys() async throws {
        let env = AppEnvironment(inMemory: true, camera: FakeCameraService())
        let frame = try frame(env)
        let owner = IDFactory.new()
        let bytes = try ExportService.encode(cg: image(), format: .png, quality: 95)
        let asset = try env.assets.store(data: bytes, mediaType: "image/png",
            purpose: "background", ownerType: "frame_revision", ownerID: owner)
        let url = try env.layout.absoluteURL(forRelativePath: asset.relativePath)

        let originalID = try XCTUnwrap(frame.currentRevisionID)
        var draft = try XCTUnwrap(env.frames.getRevision(id: originalID))
        draft.backgroundAssetID = asset.id
        let revision = try env.frames.commitRevision(frameID: frame.id, draft: draft,
            slots: env.frames.getSlots(revisionID: originalID))
        try env.assets.removeReferences(ownerType: "frame_revision", ownerID: owner)
        XCTAssertEqual(try env.db.scalarInt("SELECT COUNT(*) FROM asset_references WHERE asset_id=?", [.text(asset.id)]), 0)

        XCTAssertEqual(try env.assets.collectGarbage(), 0)
        XCTAssertEqual(try env.assets.loadData(assetID: asset.id), bytes)

        try env.db.run("UPDATE frame_revisions SET background_asset_id=NULL WHERE id=?", [.text(revision.id)])
        XCTAssertEqual(try env.assets.collectGarbage(), 1)
        XCTAssertNil(env.assets.assetInfo(assetID: asset.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(try env.db.foreignKeyCheck().isEmpty)
    }

    func testBUG02ExpiredChildrenDoNotStarveParentOrIndependentSession() async throws {
        let env = AppEnvironment(inMemory: true, camera: FakeCameraService())
        let snapshot = try env.frames.createSnapshot(frameID: frame(env).id)
        let parent = try await reviewableSession(env, snapshot: snapshot)
        let independent = try await reviewableSession(env, snapshot: snapshot)
        let photos = parent.currentRevisions().values.map { (shotID: $0.shotID, photoRevisionID: $0.id) }
        let children = try env.sessions.trashPhotos(sessionID: parent.session.id, pairs: photos)
        XCTAssertGreaterThanOrEqual(children.count, 2)
        let sessionIDs = [parent.session.id, independent.session.id]
        for id in sessionIDs {
            try env.trashService.trashSession(sessionID: id)
        }

        let now = Time.nowMs()
        try env.db.run("""
            UPDATE trash_items SET deleted_at_ms=?, expires_at_ms=
                CASE WHEN root_type='photo' THEN ? ELSE ? END
            """, [.int(now - TrashPolicy.retentionMs - 2_000), .int(now - 2_000), .int(now - 1_000)])
        let batch = try env.trashRepo.expired(nowMs: now, limit: 2)
        XCTAssertEqual(batch.map(\.rootType), [.session, .session])
        XCTAssertEqual(Set(batch.map(\.rootID)), Set(sessionIDs))
        XCTAssertEqual(env.trashService.purgeAll(items: batch, expiryCutoffMs: now), .init(success: 2))
        XCTAssertEqual(try env.trashRepo.totalCount(), 0)
        for id in sessionIDs {
            XCTAssertNil(try env.sessions.getSession(id: id))
            XCTAssertFalse(FileManager.default.fileExists(atPath: env.layout.trashSessionsDir.appendingPathComponent(id).path))
        }
        XCTAssertTrue(try env.db.foreignKeyCheck().isEmpty)
    }

    func testBUG03DiscardFailedReviewCapturePreservesCommittedPhotos() async throws {
        let cases: [(CaptureEngine.ShotKind, Bool, Bool)] = [
            (.retake, false, false), (.retake, true, false), (.retake, true, true),
            (.additional, false, false), (.additional, true, false)
        ]
        for (kind, alreadyCommitted, keepCrop) in cases {
            let env = AppEnvironment(inMemory: true, camera: FakeCameraService())
            let snapshot = try sharedSlotSnapshot(env)
            let seeded = try await reviewableSession(env, snapshot: snapshot)
            for slot in snapshot.slots {
                try env.sessions.setPlacement(sessionID: seeded.session.id, snapshotSlotID: slot.id,
                    placement: PhotoPlacement(scale: 1.5, offsetX: 0.1, offsetY: -0.1),
                    cropMode: .fit, manualOverride: true)
            }
            let before = try XCTUnwrap(env.sessions.getDetail(sessionID: seeded.session.id))
            let sessionID = before.session.id
            if kind == .additional {
                let photo = try XCTUnwrap(before.currentRevisions()[1])
                try env.sessions.trashPhotos(sessionID: sessionID, pairs: [(photo.shotID, photo.id)])
            }
            let engine = env.engine
            XCTAssertTrue(engine.adoptSession(record: before.session, snapshot: snapshot,
                                              committed: before.currentRevisions(), forReview: true))
            if alreadyCommitted {
                try env.db.run("""
                    CREATE TRIGGER reject_capture_commit BEFORE UPDATE ON operation_intents
                    WHEN NEW.op_type='savePhoto' AND NEW.status='committed'
                    BEGIN SELECT RAISE(ABORT, 'QA acknowledgement failure'); END
                    """)
            } else {
                try env.db.run("""
                    CREATE TRIGGER reject_capture_commit BEFORE INSERT ON photo_revisions
                    BEGIN SELECT RAISE(ABORT, 'QA photo commit failure'); END
                    """)
            }
            if kind == .retake {
                try engine.beginRetake(index: 1, keepCrop: keepCrop)
            } else {
                try engine.beginAdditionalShot(index: 1)
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while !engine.canDiscardFailedCapture && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(engine.canDiscardFailedCapture)
            XCTAssertTrue(env.coordinator.isSessionBusy(sessionID).busy)

            let intent = try XCTUnwrap(env.trashRepo.pendingIntents(opType: "savePhoto").first)
            let pending = try JSONDecoder().decode(SafetySaveService.SavePhotoIntentPayload.self,
                from: Data(intent.payloadJSON.utf8))
            let target = try env.layout.absoluteURL(forRelativePath: pending.intendedRelativePath)
            XCTAssertEqual(Hashing.sha256Hex(fileURL: target), pending.sha256)
            let preDiscard = try XCTUnwrap(env.sessions.getDetail(sessionID: sessionID))
            if alreadyCommitted {
                XCTAssertThrowsError(try engine.discardFailedCapture())
                XCTAssertTrue(engine.canDiscardFailedCapture)
                XCTAssertTrue(env.coordinator.isSessionBusy(sessionID).busy)
                XCTAssertEqual(Hashing.sha256Hex(fileURL: target), pending.sha256)
            }
            try env.db.run("DROP TRIGGER reject_capture_commit")

            try engine.discardFailedCapture()
            XCTAssertEqual(engine.state, .reviewing)
            XCTAssertFalse(engine.hasPhotoToSave)
            XCTAssertFalse(env.coordinator.isSessionBusy(sessionID).busy)
            XCTAssertTrue(try env.trashRepo.pendingIntents(opType: "savePhoto").isEmpty)
            XCTAssertEqual(try env.trashRepo.getIntent(id: intent.id)?.status, alreadyCommitted ? .committed : .failed)
            XCTAssertEqual(FileManager.default.fileExists(atPath: target.path), alreadyCommitted)

            let after = try XCTUnwrap(env.sessions.getDetail(sessionID: sessionID))
            XCTAssertEqual(after.currentRevisions(), preDiscard.currentRevisions())
            XCTAssertEqual(after.snapshot, before.snapshot)
            for slot in snapshot.slots {
                let placement = try XCTUnwrap(after.placements[slot.id])
                if slot.captureIndex == 1 && kind == .retake && alreadyCommitted && !keepCrop {
                    XCTAssertEqual(placement.id, before.placements[slot.id]?.id)
                    XCTAssertEqual(placement.cropMode, .autoFace)
                    XCTAssertEqual(placement.scale, 1)
                    XCTAssertEqual(placement.offsetX, 0)
                    XCTAssertEqual(placement.offsetY, 0)
                    XCTAssertFalse(placement.manualOverride)
                } else {
                    XCTAssertEqual(placement, before.placements[slot.id])
                }
            }
            XCTAssertEqual(after.session.status, kind == .additional && !alreadyCommitted ? .paused : .reviewable)
            for original in before.currentRevisions().values {
                XCTAssertEqual(Hashing.sha256Hex(fileURL: try env.sessions.fileURL(for: original)), original.sha256)
            }
            XCTAssertTrue(try env.db.foreignKeyCheck().isEmpty)
        }
    }

    func testBUG04RotatedFitLeavesTransparentMargins() async throws {
        let slot = FrameSlot(captureIndex: 1, x: 0.2, y: 0.2, width: 0.6, height: 0.6,
                             rotationDegrees: 90, defaultCropMode: .fit)
        let snapshot = FrameSnapshot(sourceFrameID: nil, sourceFrameRevisionID: nil,
            canvasWidth: 400, canvasHeight: 400, background: nil, foreground: nil,
            backgroundColorHex: "#00000000", slots: [SnapshotSlot(from: slot)], snapshotHash: "rotated-fit")
        let defaults = SessionDefaultsSnapshot(presetID: nil, presetName: nil, presetResolvedParameters: .neutral,
            presetIntensity: 0, color: .neutral, skinSmooth: 0, outputMirror: false)
        let model = CompositionModel(snapshot: snapshot, sources: [1: RenderSource(image: try image(width: 400, height: 100))],
            defaults: defaults, overrides: [:], placements: [:], cropModes: [:], assetImages: [:],
            options: RenderOptions(targetWidth: 400, targetHeight: 400, transparentBackground: true))
        let result = try CompositeRenderer.render(model: model)

        func alpha(x: Int, y: Int) throws -> UInt8 {
            var pixel = [UInt8](repeating: 0, count: 4)
            return try pixel.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 1, height: 1,
                    bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(result, in: CGRect(x: -x, y: -y, width: result.width, height: result.height))
                return buffer[3]
            }
        }
        XCTAssertEqual(try alpha(x: 100, y: 200), 0)
        XCTAssertEqual(try alpha(x: 300, y: 200), 0)
        XCTAssertEqual(try alpha(x: 200, y: 200), 255)
    }

    func testBUG05KioskNavigationDoesNotHoldCountdown() async throws {
        let env = AppEnvironment(inMemory: true, camera: FakeCameraService())
        let snapshot = try env.frames.createSnapshot(frameID: frame(env).id)
        let engine = env.engine
        _ = try engine.beginSession(snapshot: snapshot, mode: .automatic, cameraID: nil,
                                    defaults: env.settings.sessionDefaultsSnapshot(), countdown: 5, interval: 0)
        env.route = .capture
        env.showFullscreen = true
        try engine.startOrContinue()
        defer {
            engine.cancelCountdown()
            env.showFullscreen = false
        }
        env.requestNavigation(to: .library)
        XCTAssertEqual(env.route, .capture)
        XCTAssertEqual(engine.state, .countdown(remainingSeconds: 5, captureIndex: 1, kind: .normal))
        XCTAssertFalse(env.showLeaveCaptureConfirmation)
        XCTAssertNil(env.pendingNavigationRoute)
        XCTAssertNil(env.navigationHold)

        env.showFullscreen = false
        env.requestNavigation(to: .library)
        XCTAssertTrue(env.showLeaveCaptureConfirmation)
        XCTAssertEqual(env.pendingNavigationRoute, .library)
    }

    func testBUG06ClockStaysFrozenUntilWallClockIsCorrected() async throws {
        let clock = TestClock()
        let elapsed = TestClock()
        let epoch = ContinuousClock.now
        let start = clock.now()
        let monitor = ClockSanityMonitor(clock: clock, monotonicNow: {
            epoch + .seconds(elapsed.now().timeIntervalSince(start))
        })
        let env = AppEnvironment(inMemory: true, camera: FakeCameraService())
        let snapshot = try env.frames.createSnapshot(frameID: frame(env).id)
        let service = TrashService(db: env.db, layout: env.layout, trashRepo: env.trashRepo,
                                   assets: env.assets, clock: clock)
        let scheduler = TrashCleanupScheduler(trashService: service, trashRepo: env.trashRepo,
                                              clockSanity: monitor, clock: clock)
        let retained = try await reviewableSession(env, snapshot: snapshot).session.id
        let expired = try await reviewableSession(env, snapshot: snapshot).session.id
        for (id, days) in [(retained, 29), (expired, 31)] {
            try env.trashService.trashSession(sessionID: id)
            let deleted = Time.nowMs(clock) - Int64(days) * 86_400_000
            try env.db.run("UPDATE trash_items SET deleted_at_ms=?, expires_at_ms=? WHERE root_id=?",
                           [.int(deleted), .int(TrashPolicy.expiresAt(deletedAtMs: deleted)), .text(id)])
        }

        clock.advance(seconds: 35 * 86_400)
        XCTAssertNil(scheduler.runOnce(manual: false))
        clock.advance(seconds: 15)
        elapsed.advance(seconds: 15)
        XCTAssertNil(scheduler.runOnce(manual: false))
        XCTAssertTrue(monitor.isAutoPurgeFrozen)
        XCTAssertEqual(try env.trashRepo.totalCount(), 2)
        clock.set(start.addingTimeInterval(15))
        XCTAssertEqual(scheduler.runOnce(manual: false)?.success, 1)
        XCTAssertFalse(monitor.isAutoPurgeFrozen)
        XCTAssertNil(try env.sessions.getSession(id: expired))
        let retainedItem = try XCTUnwrap(env.trashRepo.find(rootType: .session, rootID: retained))

        clock.advance(seconds: -35 * 86_400)
        XCTAssertNil(scheduler.runOnce(manual: false))
        XCTAssertEqual(scheduler.runOnce(manual: true)?.success, 0)
        XCTAssertTrue(monitor.isAutoPurgeFrozen)
        XCTAssertEqual(service.restoreResult(retainedItem), .processed)

        elapsed.advance(seconds: 26 * 3_600)
        clock.set(elapsed.now())
        XCTAssertEqual(scheduler.runOnce(manual: false)?.success, 0)
        XCTAssertFalse(monitor.isAutoPurgeFrozen)
        XCTAssertNotNil(try env.sessions.getSession(id: retained))
        XCTAssertNil(try env.db.integrityCheck())
        XCTAssertTrue(try env.db.foreignKeyCheck().isEmpty)
    }

    func testDedupeRestoresDeletingAssetOnlyWithVerifiedBytes() throws {
        let env = AppEnvironment(inMemory: true, camera: FakeCameraService())
        let bytes = try ExportService.encode(cg: image(), format: .png, quality: 95)
        let owner = IDFactory.new()
        let asset = try env.assets.store(data: bytes, mediaType: "image/png",
            purpose: "background", ownerType: "frame_revision", ownerID: owner)
        let url = try env.layout.absoluteURL(forRelativePath: asset.relativePath)
        let originalOutsideAssets = env.layout.rootURL.appendingPathComponent("asset-fixture.png")
        try bytes.write(to: originalOutsideAssets)
        try env.db.run("UPDATE assets SET storage_state='deleting' WHERE id=?", [.text(asset.id)])
        try Data("Corrupt asset".utf8).write(to: url)

        func storeAnotherReference() throws -> AssetStore.StoredAsset {
            try env.assets.store(data: bytes, mediaType: "image/png",
                purpose: "background", ownerType: "frame_revision", ownerID: IDFactory.new())
        }
        XCTAssertThrowsError(try storeAnotherReference())
        try FileManager.default.removeItem(at: url)
        XCTAssertThrowsError(try storeAnotherReference())
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: originalOutsideAssets)
        XCTAssertThrowsError(try storeAnotherReference())
        XCTAssertEqual(try env.db.scalarInt("SELECT COUNT(*) FROM asset_references WHERE asset_id=? AND owner_id=?",
                                           [.text(asset.id), .text(owner)]), 1)
        XCTAssertEqual(try env.db.scalarInt("SELECT COUNT(*) FROM asset_references WHERE asset_id=?", [.text(asset.id)]), 1)

        try FileManager.default.removeItem(at: url)
        try bytes.write(to: url)
        XCTAssertEqual(try storeAnotherReference().id, asset.id)
        XCTAssertEqual(try env.db.query("SELECT storage_state FROM assets WHERE id=?",
                                        [.text(asset.id)]).first?["storage_state"].stringValue, "available")
        XCTAssertEqual(try env.db.scalarInt("SELECT COUNT(*) FROM asset_references WHERE asset_id=?", [.text(asset.id)]), 2)
        XCTAssertEqual(try env.assets.collectGarbage(), 0)
        XCTAssertEqual(try env.assets.loadData(assetID: asset.id), bytes)
        XCTAssertTrue(try env.db.foreignKeyCheck().isEmpty)
    }

    func testCropWriteFailureRollsBackPhotoAndRecoveryReplaysResetOnce() async throws {
        let env = AppEnvironment(inMemory: true, camera: FakeCameraService())
        let snapshot = try sharedSlotSnapshot(env)
        let sessionID = try await reviewableSession(env, snapshot: snapshot).session.id
        let slots = snapshot.slots.filter { $0.captureIndex == 1 }
        XCTAssertEqual(slots.count, 2)
        for slot in slots {
            try env.sessions.setPlacement(sessionID: sessionID, snapshotSlotID: slot.id,
                                          placement: PhotoPlacement(scale: 1.5), cropMode: .fit, manualOverride: true)
        }
        let before = try XCTUnwrap(env.sessions.getDetail(sessionID: sessionID))
        let bytes = try ExportService.encode(cg: image(), format: .png, quality: 95)
        let request = IDFactory.new()
        try env.db.run("""
            CREATE TRIGGER fail_crop_reset BEFORE UPDATE ON slot_placements
            WHEN NEW.manual_override=0 AND OLD.manual_override=1
            BEGIN SELECT RAISE(ABORT, 'QA crop write failure'); END
            """)
        do {
            _ = try await env.safetySave.savePhoto(sessionID: sessionID, captureIndex: 1,
                payloadData: bytes, requestID: request, width: 256, height: 384, orientation: 1,
                codec: "png", colorProfile: "sRGB", resetCropSnapshotID: snapshot.id)
            XCTFail("Crop write failure must roll back the photo revision")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("QA crop write failure"))
        }
        let rolledBack = try XCTUnwrap(env.sessions.getDetail(sessionID: sessionID))
        XCTAssertEqual(rolledBack.currentRevisions(), before.currentRevisions())
        XCTAssertEqual(rolledBack.session.revisionNo, before.session.revisionNo)
        XCTAssertEqual(rolledBack.placements, before.placements)
        XCTAssertEqual(try env.db.scalarInt("SELECT COUNT(*) FROM photo_revisions WHERE capture_request_id=?",
                                           [.text(request)]), 0)
        let intent = try XCTUnwrap(env.trashRepo.savePhotoIntent(sessionID: sessionID, requestID: request))
        let payload = try JSONDecoder().decode(SafetySaveService.SavePhotoIntentPayload.self,
                                               from: Data(intent.payloadJSON.utf8))
        XCTAssertEqual(payload.resetCropSnapshotID, snapshot.id)
        XCTAssertEqual(Hashing.sha256Hex(fileURL: try env.layout.absoluteURL(forRelativePath: payload.intendedRelativePath)),
                       payload.sha256)

        try env.db.run("DROP TRIGGER fail_crop_reset")
        let recovery = RecoveryService(db: env.db, layout: env.layout, sessions: env.sessions, trashRepo: env.trashRepo)
        var stale = payload
        stale.resetCropSnapshotID = IDFactory.new()
        let staleJSON = String(decoding: try JSONEncoder().encode(stale), as: UTF8.self)
        try env.db.run("UPDATE operation_intents SET payload_json=? WHERE id=?", [.text(staleJSON), .text(intent.id)])
        let rejected = await recovery.reconcileIntents()
        XCTAssertEqual(rejected.committedIntents, 0)
        XCTAssertEqual(rejected.issues.count, 1)
        XCTAssertEqual(try env.sessions.getDetail(sessionID: sessionID)?.currentRevisions(), before.currentRevisions())
        XCTAssertEqual(Hashing.sha256Hex(fileURL: try env.layout.absoluteURL(forRelativePath: payload.intendedRelativePath)),
                       payload.sha256)
        try env.db.run("UPDATE operation_intents SET payload_json=? WHERE id=?",
                       [.text(intent.payloadJSON), .text(intent.id)])

        let report = await recovery.reconcileIntents()
        XCTAssertEqual(report.committedIntents, 1)
        XCTAssertTrue(report.issues.isEmpty)
        let recovered = try XCTUnwrap(env.sessions.getDetail(sessionID: sessionID))
        let revision = try XCTUnwrap(recovered.currentRevisions()[1])
        XCTAssertEqual(revision.captureRequestID, request)
        XCTAssertEqual(recovered.snapshot, before.snapshot)
        for slot in slots {
            XCTAssertEqual(recovered.placements[slot.id]?.cropMode, .autoFace)
            XCTAssertEqual(recovered.placements[slot.id]?.manualOverride, false)
        }
        let preview = await env.renderBuilder.renderPreview(detail: recovered, maxDimension: 256, verifiedSources: true)
        XCTAssertNotNil(preview)
        let model = try await env.renderBuilder.buildModelStrict(detail: recovered, targetWidth: 256,
                                                                targetHeight: 384, transparentBackground: true)
        XCTAssertNotNil(model.sources[1])
        XCTAssertEqual(model.cropModes[slots[0].id], .fill) // Auto Face falls back to Fill for the solid-color fixture.
        let export = ExportService.ExportRequest(sessionID: sessionID, format: .png, quality: 95,
            width: 256, height: 384, filenameBase: "QA recovered retake", destinationFolder: env.layout.exportsTempDir)
        let (exportRecord, exportedURL) = try await env.exportService.export(detail: recovered, request: export)
        XCTAssertEqual(exportRecord.status, .success)
        XCTAssertEqual(exportRecord.sessionRevisionNo, recovered.session.revisionNo)
        XCTAssertNotNil(ImageNormalizer.uprightImage(url: exportedURL))

        let slot = slots[0]
        try env.sessions.setPlacement(sessionID: sessionID, snapshotSlotID: slot.id,
                                      placement: PhotoPlacement(scale: 2), cropMode: .fit, manualOverride: true)
        try env.trashRepo.updateIntent(id: intent.id, status: .rollbackRequired)
        let afterCommit = await recovery.reconcileIntents()
        XCTAssertEqual(afterCommit.committedIntents, 1)
        let repeated = await recovery.reconcileIntents()
        XCTAssertEqual(repeated.committedIntents, 0)
        let after = try XCTUnwrap(env.sessions.getDetail(sessionID: sessionID))
        XCTAssertEqual(after.currentRevisions()[1], revision)
        XCTAssertEqual(after.placements[slot.id]?.scale, 2)
        XCTAssertEqual(after.placements[slot.id]?.manualOverride, true)
        XCTAssertNil(try env.db.integrityCheck())
        XCTAssertTrue(try env.db.foreignKeyCheck().isEmpty)
    }

    func testDiscardQuarantinesCorruptFinalAndPartialAndRetriesIntentFailure() async throws {
        let env = AppEnvironment(inMemory: true, camera: FakeCameraService())
        let snapshot = try env.frames.createSnapshot(frameID: frame(env).id)
        let before = try await reviewableSession(env, snapshot: snapshot)
        let sessionID = before.session.id
        XCTAssertTrue(env.engine.adoptSession(record: before.session, snapshot: snapshot,
                                              committed: before.currentRevisions(), forReview: true))
        try env.db.run("""
            CREATE TRIGGER reject_discard_fixture BEFORE INSERT ON photo_revisions
            BEGIN SELECT RAISE(ABORT, 'QA photo write failure'); END
            """)
        try env.engine.beginRetake(index: 1)
        let deadline = ContinuousClock.now + .seconds(5)
        while !env.engine.canDiscardFailedCapture && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(env.engine.canDiscardFailedCapture)
        let intent = try XCTUnwrap(env.trashRepo.pendingIntents(opType: "savePhoto").first)
        let pending = try JSONDecoder().decode(SafetySaveService.SavePhotoIntentPayload.self,
                                               from: Data(intent.payloadJSON.utf8))
        let final = try env.layout.absoluteURL(forRelativePath: pending.intendedRelativePath)
        let partial = try env.layout.absoluteURL(forRelativePath: pending.tempRelativePath)
        let corruptFinal = Data("Bad final".utf8)
        let corruptPartial = Data("Bad partial".utf8)
        try corruptFinal.write(to: final)
        try corruptPartial.write(to: partial)
        try env.db.run("DROP TRIGGER reject_discard_fixture")
        let fm = FileManager.default
        let heldQuarantine = env.layout.quarantineDir.deletingLastPathComponent().appendingPathComponent("QA held quarantine")
        try fm.moveItem(at: env.layout.quarantineDir, to: heldQuarantine)
        XCTAssertThrowsError(try env.engine.discardFailedCapture())
        XCTAssertEqual(try Data(contentsOf: final), corruptFinal)
        XCTAssertEqual(try Data(contentsOf: partial), corruptPartial)
        XCTAssertTrue(env.engine.canDiscardFailedCapture)
        try fm.moveItem(at: heldQuarantine, to: env.layout.quarantineDir)

        try env.db.run("""
            CREATE TRIGGER reject_discard_intent BEFORE UPDATE ON operation_intents
            WHEN NEW.op_type='savePhoto' AND NEW.status='failed'
            BEGIN SELECT RAISE(ABORT, 'QA discard acknowledgement failure'); END
            """)

        XCTAssertThrowsError(try env.engine.discardFailedCapture())
        XCTAssertTrue(env.engine.canDiscardFailedCapture)
        XCTAssertTrue(env.coordinator.isSessionBusy(sessionID).busy)
        XCTAssertFalse(fm.fileExists(atPath: final.path))
        XCTAssertFalse(fm.fileExists(atPath: partial.path))
        let quarantined = try fm.contentsOfDirectory(at: env.layout.quarantineDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(Set(try quarantined.map { try Data(contentsOf: $0) }), [corruptFinal, corruptPartial])
        try env.db.run("DROP TRIGGER reject_discard_intent")
        try env.engine.discardFailedCapture()
        XCTAssertEqual(env.engine.state, .reviewing)
        XCTAssertFalse(env.coordinator.isSessionBusy(sessionID).busy)
        XCTAssertEqual(try env.trashRepo.getIntent(id: intent.id)?.status, .failed)
        let recovery = RecoveryService(db: env.db, layout: env.layout, sessions: env.sessions, trashRepo: env.trashRepo)
        let report = await recovery.reconcileIntents()
        XCTAssertEqual(report.committedIntents, 0)
        let after = try XCTUnwrap(env.sessions.getDetail(sessionID: sessionID))
        XCTAssertEqual(after.currentRevisions(), before.currentRevisions())
        XCTAssertEqual(after.placements, before.placements)
        for original in after.currentRevisions().values {
            XCTAssertEqual(Hashing.sha256Hex(fileURL: try env.sessions.fileURL(for: original)), original.sha256)
        }
        XCTAssertNil(try env.db.integrityCheck())
        XCTAssertTrue(try env.db.foreignKeyCheck().isEmpty)
    }
}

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
        return ZipArchive.archive(entries: [.init(name: "manifest.json", data: try JSONEncoder().encode(manifest))])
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
        let tampered = ZipArchive.archive(entries: entries)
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
}

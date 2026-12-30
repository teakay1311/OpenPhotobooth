import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Asset Store bất biến content-addressed (§6.5, §12.2, §16.3):
/// - bytes theo sha256, không đổi; tham chiếu qua asset_references với reachability thực.
/// - Không dùng refCount thủ công làm cơ sở xóa duy nhất (§16.3): GC tính lại bằng query.
public final class AssetStore: @unchecked Sendable {
    private let db: SQLiteDatabase
    private let layout: FileLayout
    private let queue = DispatchQueue(label: "vn.openphotobooth.assetstore", qos: .utility)

    public init(db: SQLiteDatabase, layout: FileLayout) {
        self.db = db
        self.layout = layout
    }

    public struct StoredAsset: Equatable {
        public var id: String
        public var sha256: String
        public var relativePath: String
        public var width: Int?
        public var height: Int?
    }

    /// Lưu asset (dedupe theo sha256). Trả về asset hiện có nếu trùng bytes.
    public func store(data: Data, mediaType: String, purpose: String,
                      ownerType: String, ownerID: String) throws -> StoredAsset {
        guard data.count <= ResourceLimits.maxAssetBytes else {
            throw AppError.resourceLimitExceeded("Tệp vượt \(ResourceLimits.maxAssetBytes / 1_000_000)MB")
        }
        let sha = Hashing.sha256Hex(data)
        let (width, height) = Self.imageDimensions(of: data)
        // Asset dedupe có bytes thiếu: UPDATE quarantine phải NẰM NGOÀI transaction
        // (trong transaction sẽ bị ROLLBACK khi throw → trạng thái không bao giờ persist).
        var quarantinedID: String?
        defer {
            if let qid = quarantinedID {
                try? db.run("UPDATE assets SET storage_state='quarantined' WHERE id=?", [.text(qid)])
                Log.store.error("Asset bytes thiếu (quarantined): \(qid.prefix(8), privacy: .public)")
            }
        }

        return try db.withTransaction { tx in
            // Dedupe theo sha256
            let existing = try tx.query("SELECT id, relative_path, width, height, storage_state FROM assets WHERE sha256 = ?", [.text(sha)])
            if let row = existing.first {
                let id = row["id"].stringValue
                let rel = row["relative_path"].stringValue
                let absURL = try self.layout.absoluteURL(forRelativePath: rel)
                if ["deleting", "quarantined"].contains(row["storage_state"].stringValue) {
                    let expected = layout.rootURL.resolvingSymlinksInPath().appendingPathComponent(rel)
                    guard rel.hasPrefix("Assets/"), absURL.resolvingSymlinksInPath().path == expected.path,
                          let values = try? absURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                          values.isRegularFile == true, values.isSymbolicLink != true else {
                        throw AppError.missingFrameAssets
                    }
                    let handle = try FileHandle(forReadingFrom: absURL)
                    defer { try? handle.close() }
                    guard try Hashing.sha256Hex(reading: handle) == sha else {
                        throw AppError.missingFrameAssets
                    }
                    try tx.run("UPDATE assets SET storage_state='available' WHERE id=?", [.text(id)])
                }
                // Bytes lỡ mất nhưng refs còn → mark quarantined và báo (§16.3), không xóa record
                if !FileManager.default.fileExists(atPath: absURL.path) {
                    quarantinedID = id   // defer sẽ persist SAU khi transaction rollback
                    throw AppError.missingFrameAssets
                }
                try tx.run("""
                    INSERT OR IGNORE INTO asset_references(asset_id, owner_type, owner_id, purpose)
                    VALUES(?, ?, ?, ?)
                    """, [.text(id), .text(ownerType), .text(ownerID), .text(purpose)])
                return StoredAsset(id: id, sha256: sha, relativePath: rel,
                                   width: row["width"].intValue, height: row["height"].intValue)
            }

            // Ghi file vào thư mục Assets/<prefix>/
            let ext = Self.extensionForMediaType(mediaType)
            let rel = "Assets/\(String(sha.prefix(2)))/\(sha).\(ext)"
            let dest = try self.layout.absoluteURL(forRelativePath: rel)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fileExisted = FileManager.default.fileExists(atPath: dest.path)
            do {
                try data.write(to: dest, options: .atomic)
                let id = IDFactory.new()
                try tx.run("""
                    INSERT INTO assets(id, sha256, relative_path, media_type, byte_size, width, height, created_at_ms, storage_state)
                    VALUES(?,?,?,?,?,?,?,?, 'available')
                    """, [.text(id), .text(sha), .text(rel), .text(mediaType), .int(Int64(data.count)),
                          width.map { .int(Int64($0)) } ?? .null,
                          height.map { .int(Int64($0)) } ?? .null,
                          .int(Time.nowMs())])
                try tx.run("""
                    INSERT INTO asset_references(asset_id, owner_type, owner_id, purpose)
                    VALUES(?, ?, ?, ?)
                    """, [.text(id), .text(ownerType), .text(ownerID), .text(purpose)])
                return StoredAsset(id: id, sha256: sha, relativePath: rel, width: width, height: height)
            } catch {
                // Still under the SQLite writer lock: no concurrent store can adopt this file.
                if !fileExisted { try? FileManager.default.removeItem(at: dest) }
                throw error
            }
        }
    }

    public func addReference(assetID: String, ownerType: String, ownerID: String, purpose: String) throws {
        try db.run("""
            INSERT OR IGNORE INTO asset_references(asset_id, owner_type, owner_id, purpose)
            VALUES(?,?,?,?)
            """, [.text(assetID), .text(ownerType), .text(ownerID), .text(purpose)])
    }

    public func removeReferences(ownerType: String, ownerID: String) throws {
        try db.run("DELETE FROM asset_references WHERE owner_type=? AND owner_id=?", [.text(ownerType), .text(ownerID)])
    }

    /// Đổi owner của references (dùng khi promote staging → revision thật).
    public func moveReferences(ownerType: String, fromOwnerID: String, toOwnerID: String) throws {
        try db.run("UPDATE asset_references SET owner_id=? WHERE owner_type=? AND owner_id=?",
                   [.text(toOwnerID), .text(ownerType), .text(fromOwnerID)])
    }

    public func loadData(assetID: String) throws -> Data {
        let rows = try db.query("SELECT relative_path, storage_state FROM assets WHERE id=?", [.text(assetID)])
        guard let row = rows.first else { throw AppError.notFound("asset \(assetID)") }
        guard row["storage_state"].stringValue != "quarantined" else { throw AppError.missingFrameAssets }
        let url = try layout.absoluteURL(forRelativePath: row["relative_path"].stringValue)
        return try Data(contentsOf: url)
    }

    public func loadImage(assetID: String) throws -> CGImage {
        let data = try loadData(assetID: assetID)
        guard let img = CGImage.createFrom(data: data) else { throw AppError.frameFileCorrupt }
        return img
    }

    func loadVerifiedImage(assetID: String) throws -> CGImage {
        guard let info = assetInfo(assetID: assetID) else { throw AppError.missingFrameAssets }
        let data = try loadData(assetID: assetID)
        guard Hashing.sha256Hex(data) == info.sha256,
              let image = CGImage.createFrom(data: data) else { throw AppError.frameFileCorrupt }
        return image
    }

    static func validatedFrameImage(_ data: Data, minimumDimension: Int = 1) throws
        -> (image: CGImage, mediaType: String) {
        guard data.count <= ResourceLimits.maxAssetBytes else {
            throw AppError.resourceLimitExceeded("Tệp ảnh vượt giới hạn dung lượng")
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              type == UTType.png.identifier || type == UTType.jpeg.identifier,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else {
            throw AppError.frameFileCorrupt
        }
        guard (minimumDimension...ResourceLimits.canvasMax).contains(width),
              (minimumDimension...ResourceLimits.canvasMax).contains(height),
              Double(width) * Double(height) <= ResourceLimits.maxMegapixels * 1_000_000 else {
            throw AppError.resourceLimitExceeded("Kích thước ảnh vượt giới hạn cho phép")
        }
        guard CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw AppError.frameFileCorrupt }
        return (image, type == UTType.png.identifier ? "image/png" : "image/jpeg")
    }

    static func validatedFrameImport(_ data: Data, minimumDimension: Int = 1) throws
        -> (image: CGImage, mediaType: String, orientation: Int?, width: Int, height: Int) {
        let validated = try validatedFrameImage(data, minimumDimension: minimumDimension)
        var orientation: Int?
        if validated.mediaType == "image/jpeg",
           let source = CGImageSourceCreateWithData(data as CFData, nil),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let value = properties[kCGImagePropertyOrientation] {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue == Double(number.intValue), (1...8).contains(number.intValue) else {
                throw AppError.invalidState("Hướng EXIF của ảnh JPEG không hợp lệ")
            }
            orientation = number.intValue == 1 ? nil : number.intValue
        }
        let swapped = orientation.map { (5...8).contains($0) } ?? false
        return (validated.image, validated.mediaType, orientation,
                swapped ? validated.image.height : validated.image.width,
                swapped ? validated.image.width : validated.image.height)
    }

    public func assetInfo(assetID: String) -> StoredAsset? {
        let rows = (try? db.query("SELECT id, sha256, relative_path, width, height FROM assets WHERE id=?", [.text(assetID)])) ?? []
        guard let r = rows.first else { return nil }
        return StoredAsset(id: r["id"].stringValue, sha256: r["sha256"].stringValue,
                           relativePath: r["relative_path"].stringValue,
                           width: r["width"].intValue, height: r["height"].intValue)
    }

    /// Repair legacy crash gaps before startup cleanup, even when a session is never reopened.
    func reconcileSnapshotReferences() throws {
        try db.withTransaction { tx in
            let rows = try tx.query("""
                SELECT fs.* FROM frame_snapshots fs
                WHERE EXISTS (SELECT 1 FROM sessions s WHERE s.active_frame_snapshot_id=fs.id)
                   OR EXISTS (SELECT 1 FROM slot_placements p WHERE p.frame_snapshot_id=fs.id)
                """)
            for row in rows {
                let snapshot = try JSONDecoder().decode(FrameSnapshot.self,
                    from: Data(row["snapshot_json"].stringValue.utf8))
                guard snapshot.id == row["id"].stringValue,
                      snapshot.snapshotHash == row["snapshot_hash"].stringValue,
                      snapshot.snapshotHash == snapshot.hashForContent() else {
                    throw AppError.invalidState("Chưa xác minh được snapshot \(row["id"].stringValue.prefix(8))")
                }
                for (layer, purpose) in [(snapshot.background, "background"), (snapshot.foreground, "foreground")] {
                    guard let layer else { continue }
                    if try tx.scalarInt("""
                        SELECT COUNT(*) FROM asset_references
                        WHERE asset_id=? AND owner_type='frame_snapshot' AND owner_id=? AND purpose=?
                        """, [.text(layer.assetID), .text(snapshot.id), .text(purpose)]) > 0 { continue }
                    guard let asset = try tx.query("SELECT sha256, relative_path, storage_state FROM assets WHERE id=?",
                        [.text(layer.assetID)]).first, asset["storage_state"].stringValue != "quarantined" else {
                        throw AppError.missingFrameAssets
                    }
                    let url = try layout.absoluteURL(forRelativePath: asset["relative_path"].stringValue)
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true,
                          let size = values.fileSize, size <= ResourceLimits.maxAssetBytes else {
                        throw AppError.missingFrameAssets
                    }
                    let data = try Data(contentsOf: url)
                    guard Hashing.sha256Hex(data) == asset["sha256"].stringValue else {
                        throw AppError.missingFrameAssets
                    }
                    _ = try Self.validatedFrameImage(data)
                    try tx.run("INSERT OR IGNORE INTO asset_references(asset_id,owner_type,owner_id,purpose) VALUES(?,'frame_snapshot',?,?)",
                        [.text(layer.assetID), .text(snapshot.id), .text(purpose)])
                }
            }
        }
    }

    /// GC (§12.2, §16.3): xóa bytes asset không còn references từ active/trashed/journal.
    /// Chỉ gọi sau purge; trả về số asset dọn được.
    public func collectGarbage() throws -> Int {
        try queue.sync {
            try reconcileSnapshotReferences()
            let unreferenced = """
                NOT EXISTS (SELECT 1 FROM asset_references r WHERE r.asset_id = a.id)
                AND NOT EXISTS (SELECT 1 FROM frame_revisions f WHERE f.background_asset_id = a.id
                                OR f.foreground_asset_id = a.id)
                AND NOT EXISTS (
                    SELECT 1 FROM operation_intents i
                    WHERE i.status IN ('prepared','files_staged','files_promoted','rollback_required')
                      AND (json_extract(CASE WHEN json_valid(i.payload_json) THEN i.payload_json ELSE '{}' END,
                                        '$.backgroundAssetID') = a.id
                           OR json_extract(CASE WHEN json_valid(i.payload_json) THEN i.payload_json ELSE '{}' END,
                                           '$.foregroundAssetID') = a.id)
                )
                """
            let candidates = try db.withTransaction { tx -> [(id: String, url: URL, expectedPath: String)] in
                let orphans = try tx.query("""
                    SELECT a.id, a.relative_path FROM assets a
                    WHERE a.storage_state IN ('available','deleting') AND \(unreferenced)
                    LIMIT 200
                    """)
                var pending: [(String, URL, String)] = []
                for row in orphans {
                    let id = row["id"].stringValue
                    let rel = row["relative_path"].stringValue
                    guard rel.hasPrefix("Assets/"), let url = try? layout.absoluteURL(forRelativePath: rel) else {
                        try tx.run("UPDATE assets SET storage_state='quarantined' WHERE id=?", [.text(id)])
                        continue
                    }
                    let expectedPath = layout.rootURL.resolvingSymlinksInPath().appendingPathComponent(rel).path
                    guard url.resolvingSymlinksInPath().path == expectedPath else {
                        try tx.run("UPDATE assets SET storage_state='quarantined' WHERE id=?", [.text(id)])
                        continue
                    }
                    // Persist the pending cleanup before touching any bytes. A process exit
                    // leaves this row retryable instead of orphaning the file forever.
                    try tx.run("UPDATE assets SET storage_state='deleting' WHERE id=? AND storage_state='available'",
                               [.text(id)])
                    pending.append((id, url, expectedPath))
                }
                return pending
            }

            var removedCount = 0
            for (id, url, expectedPath) in candidates {
                do {
                    let removed = try db.withTransaction { tx in
                        guard try tx.scalarInt("""
                            SELECT COUNT(*) FROM assets a
                            WHERE a.id=? AND a.storage_state='deleting' AND \(unreferenced)
                            """, [.text(id)]) == 1 else {
                            try tx.run("UPDATE assets SET storage_state='available' WHERE id=? AND storage_state='deleting'", [.text(id)])
                            return false
                        }
                        let currentURL = URL(fileURLWithPath: url.path)
                        guard currentURL.resolvingSymlinksInPath().path == expectedPath else {
                            try tx.run("UPDATE assets SET storage_state='quarantined' WHERE id=?", [.text(id)])
                            return false
                        }
                        // Keep the SQLite writer lock through file removal. Check foreign
                        // keys before touching bytes and roll back the row on I/O failure.
                        do {
                            let values = try currentURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                                try tx.run("UPDATE assets SET storage_state='quarantined' WHERE id=?", [.text(id)])
                                return false
                            }
                        } catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) {
                            // A previous cleanup may have removed the file before exiting.
                        }
                        try tx.run("DELETE FROM assets WHERE id=?", [.text(id)])
                        do {
                            try FileManager.default.removeItem(at: currentURL)
                        } catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) {
                            // No file remains to clean up.
                        }
                        return true
                    }
                    if removed { removedCount += 1 }
                } catch let error as CocoaError {
                    Log.store.error("Không thể dọn asset \(id.prefix(8)): \(error.localizedDescription, privacy: .private)")
                }
            }
            if removedCount > 0 {
                Log.store.info("Asset GC: dọn \(removedCount) asset không còn tham chiếu")
            }
            return removedCount
        }
    }

    public static func imageDimensions(of data: Data) -> (Int?, Int?) {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return (nil, nil) }
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return (nil, nil) }
        let w = props[kCGImagePropertyPixelWidth] as? Int
        let h = props[kCGImagePropertyPixelHeight] as? Int
        // Tôn trọng orientation khi tính kích thước hiển thị
        let orient = props[kCGImagePropertyOrientation] as? UInt32 ?? 1
        if (5...8).contains(orient) { return (h, w) }
        return (w, h)
    }

    public static func extensionForMediaType(_ mediaType: String) -> String {
        switch mediaType {
        case "image/png": return "png"
        case "image/jpeg": return "jpg"
        case UTType.png.identifier: return "png"
        case UTType.jpeg.identifier: return "jpg"
        default: return mediaType.hasPrefix("image/") ? String(mediaType.dropFirst(6)) : "bin"
        }
    }
}

extension CGImage {
    /// Decode raw pixels. Frame layers apply stored orientation and capture photos normalize separately.
    public static func createFrom(data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateImageAtIndex(src, 0, options as CFDictionary)
    }
}

extension SQLiteValue {
    var stringValue: String {
        if case .text(let t) = self { return t }
        return ""
    }
    var int64Value: Int64? {
        switch self {
        case .int(let v): return v
        case .real(let v): return Int64(v)
        default: return nil
        }
    }
    var intValue: Int? {
        switch self {
        case .int(let v): return Int(v)
        case .real(let v): return Int(v)
        default: return nil
        }
    }
    var doubleValue: Double? {
        switch self {
        case .real(let v): return v
        case .int(let v): return Double(v)
        default: return nil
        }
    }
    var boolValue: Bool {
        switch self {
        case .int(let v): return v != 0
        case .real(let v): return v != 0
        default: return false
        }
    }
}

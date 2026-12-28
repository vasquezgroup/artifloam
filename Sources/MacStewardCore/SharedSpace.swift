import Darwin
import Foundation

/// APFS lets copies share their blocks. `st_blocks` counts such a copy in full, although deleting it frees nothing.
/// The bytes only this file holds are what deleting it frees. Deleting every copy of a shared set frees the blocks too,
/// so a total made of these is a lower bound: "at least".
public enum SharedSpace {
    /// nil when the volume can't say (not APFS, or the file is gone).
    public static func freeableBytes(file path: String) -> UInt64? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        request.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        var buffer = [UInt8](repeating: 0, count: 64)
        guard getattrlist(path, &request, &buffer, buffer.count, UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW)) == 0 else { return nil }
        return buffer.withUnsafeBytes { raw in
            guard raw.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self).forkattr & attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) != 0 else { return nil }
            return UInt64(max(0, raw.loadUnaligned(fromByteOffset: 4 + MemoryLayout<attribute_set_t>.size, as: off_t.self)))
        }
    }
    /// What deleting `url` frees at least: files count only the blocks nothing else uses. Links are never followed.
    public static func freeableBytes(_ url: URL) -> UInt64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return 0 }
        if info.st_mode & S_IFMT != S_IFDIR { return freeableBytes(file: url.path) ?? UInt64(max(0, info.st_blocks)) * 512 }
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { return 0 }
        return freeableBytes(fd: fd)
    }
    /// Takes ownership of `fd`.
    private static func freeableBytes(fd: Int32) -> UInt64 {
        defer { close(fd) }
        var bytes: UInt64 = 0
        for entry in bulkEntries(fd, freeable: true).entries {
            if Task.isCancelled { break }
            if entry.isDirectory {
                let child = openat(fd, entry.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if child >= 0 { bytes += freeableBytes(fd: child) }
            } else if !entry.isSymlink { bytes += entry.freeable ?? entry.allocated }
        }
        return bytes
    }

    /// Makes `copies` use the blocks of `kept`. Every file stays in its place with its content, dates and permissions;
    /// only the duplicate blocks go. A copy that changed, is a link, or is on another volume is left alone.
    /// Returns the bytes freed and the paths that were left as they were.
    public static func share(kept: String, copies: [String], shouldStop: () -> Bool = { false }) -> (freed: UInt64, skipped: [String]) {
        guard let source = try? DuplicateFinder.hashed(kept) else { return (0, copies) }
        var freed: UInt64 = 0, skipped = [String]()
        for (index, path) in copies.enumerated() {
            if shouldStop() { skipped += copies[index...]; break }
            if path != kept, let bytes = shareOne(source, kept: kept, copy: path) { freed += bytes } else { skipped.append(path) }
        }
        return (freed, skipped)
    }
    /// Shares every copy in `groups` with one kept file. A file a process has open stays as it is: that process would go on
    /// writing to the old copy. Returns what each group freed and which paths were left alone.
    public static func share(_ groups: [DuplicateGroup], activity: ActivitySnapshot, progress: (Int, UInt64, String) -> Void = { _, _, _ in }, shouldStop: () -> Bool = { false }) -> [(id: String, freed: UInt64, skipped: [String])] {
        var results = [(id: String, freed: UInt64, skipped: [String])](), total: UInt64 = 0
        for group in groups {
            if shouldStop() { break }
            // The copies that share already keep their blocks; the others join them.
            let kept = group.sharedFiles.first ?? group.files[0]
            let others = group.files.filter { $0 != kept && !group.sharedFiles.contains($0) }
            let open = others.filter { !activity.reliable || activity.isActive(URL(fileURLWithPath: $0)) }
            let result = share(kept: kept, copies: others.filter { !open.contains($0) }, shouldStop: shouldStop)
            total += result.freed
            results.append((group.id, result.freed, result.skipped + open))
            progress(results.count, total, URL(fileURLWithPath: kept).lastPathComponent)
        }
        return results
    }
    private static func shareOne(_ source: DuplicateFinder.Hashed, kept: String, copy path: String) -> UInt64? {
        var before = stat()
        // More than one name for the same file: replacing one name would split them.
        guard lstat(path, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1, before.st_uid == getuid(),
              before.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND | UF_COMPRESSED) == 0,
              before.st_dev == source.device, before.st_ino != source.inode,
              let own = freeableBytes(file: path), own > 0,
              let found = try? DuplicateFinder.hashed(path), found.hash == source.hash, found.inode == before.st_ino else { return nil }
        let folder = (path as NSString).deletingLastPathComponent
        let temporary = folder + "/.artifloam-share-" + UUID().uuidString
        guard clonefile(kept, temporary, UInt32(CLONE_NOFOLLOW)) == 0 else { return nil }
        defer { unlink(temporary) } // Gone already once it has taken the copy's place.
        // The clone starts with the kept file's metadata; give it the copy's own: permissions, access list, attributes, dates.
        // COPYFILE_ALL without the data also drops nothing the copy had, because the clone's attributes are cleared first.
        clearAttributes(temporary)
        guard copyfile(path, temporary, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW)) == 0 else { return nil }
        // What is about to take its place holds the same bytes, and nobody wrote to either file meanwhile.
        guard let clone = try? DuplicateFinder.hashed(temporary), clone.hash == source.hash else { return nil }
        var now = stat()
        guard lstat(path, &now) == 0, now.st_ino == before.st_ino, now.st_size == before.st_size, now.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              now.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec, now.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec, now.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec,
              rename(temporary, path) == 0 else { return nil }
        return own
    }
    private static func clearAttributes(_ path: String) {
        let length = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        guard length > 0 else { return }
        var names = [CChar](repeating: 0, count: length)
        guard listxattr(path, &names, length, XATTR_NOFOLLOW) > 0 else { return }
        for name in names.split(separator: 0) { _ = removexattr(path, String(decoding: name.map(UInt8.init(bitPattern:)), as: UTF8.self), XATTR_NOFOLLOW) }
    }
}

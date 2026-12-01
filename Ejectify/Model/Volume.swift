//
//  Volume.swift
//  Ejectify
//
//  Created by Niels Mouthaan on 21/11/2020.
//

import Foundation
@preconcurrency import DiskArbitration

/// Represents a mounted volume discovered from Disk Arbitration metadata.
final class Volume {

    /// Describes how a volume should be grouped in the menu.
    enum Category {
        case internalVolume
        case external
        case diskImage

        /// Default auto-(un)mount state used when no user override exists yet.
        var defaultEnabled: Bool {
            self != .diskImage
        }
    }


    /// Shared Disk Arbitration session retained for the lifetime of the app so asynchronous callbacks are delivered reliably.
    nonisolated(unsafe) private static let diskArbitrationSession: DASession? = {
        guard let session = DiskArbitrationVolumeOperator.DiskArbitrationSessionFactory.makeSession(dispatchQueue: DispatchQueue.main) else {
            Log.volumeOperations.error("Failed to create Disk Arbitration session")
            return nil
        }
        return session
    }()

    /// Identifier used for persisted per-volume settings, falling back to best-effort metadata when no disk UUID exists.
    let id: String

    /// Disk Arbitration UUID used to validate disk resolution when available.
    let diskUUID: UUID?

    /// Disk Arbitration description key supplying the stable UUID for this volume.
    let diskUUIDKey: CFString

    /// Human-readable volume name displayed in UI and logs.
    let name: String

    /// Mounted volume URL used for notification correlation.
    let url: URL

    /// BSD disk identifier associated with this volume (for example `disk6s2`).
    let bsdName: String

    /// BSD identifier for the parent whole disk used to deduplicate eject requests.
    let wholeDiskBSDName: String

    /// Category used for grouping volumes in the status-bar menu.
    let category: Category

    /// Indicates whether Disk Arbitration reports the volume media as encrypted.
    let isEncrypted: Bool

    /// Indicates whether Disk Arbitration reports the volume kind as APFS.
    let isAPFS: Bool

    /// Privacy-safe volume correlation fields for logs.
    var logLabel: String {
        VolumeLogLabelFormatter.label(uuid: diskUUID, bsdName: bsdName)
    }

    /// Tracks whether this volume should be managed automatically, using a category-based default when no explicit user preference exists.
    var enabled: Bool {
        get {
            let key = "volume." + id
            guard let value = UserDefaults.standard.object(forKey: key) else {
                return category.defaultEnabled
            }

            if let boolValue = value as? Bool {
                return boolValue
            }

            return category.defaultEnabled
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "volume." + id)
        }
    }

    /// Creates a managed volume model from resolved Disk Arbitration metadata.
    init(
        id: String,
        diskUUID: UUID?,
        diskUUIDKey: CFString = kDADiskDescriptionVolumeUUIDKey,
        name: String,
        url: URL,
        bsdName: String,
        wholeDiskBSDName: String,
        category: Category,
        isEncrypted: Bool,
        isAPFS: Bool
    ) {
        self.id = id
        self.diskUUID = diskUUID
        self.diskUUIDKey = diskUUIDKey
        self.name = name
        self.url = url
        self.bsdName = bsdName
        self.wholeDiskBSDName = wholeDiskBSDName
        self.category = category
        self.isEncrypted = isEncrypted
        self.isAPFS = isAPFS
    }

    /// Returns currently mounted volumes that Ejectify can manage.
    static func mountedVolumes() -> [Volume] {
        guard let mountedVolumeURLs = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys:nil, options: []) else {
            Log.volumeOperations.warning("Failed to enumerate mounted volumes from FileManager")
            return []
        }

        return mountedVolumeURLs
            .compactMap(Volume.fromURL(url:))
    }

    /// Resolves a mounted volume URL to a `Volume` model when eligible.
    static func fromURL(url: URL) -> Volume? {
        guard let session = Volume.diskArbitrationSession else {
            return nil
        }

        // Only continue when Disk Arbitration can resolve this URL to a disk object.
        guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL) else {
            return nil
        }

        // Read metadata required for volume eligibility checks.
        guard let diskInfo = DADiskCopyDescription(disk) as? [NSString: Any] else {
            return nil
        }

        // Prefer Disk Arbitration metadata, but fall back to the mount point name for volumes whose filesystem label is empty.
        guard let name = displayName(for: url, diskInfo: diskInfo) else {
            return nil
        }

        // Require a BSD disk identifier for fast resolve attempts during mount/unmount operations.
        guard let bsdName = diskInfo[kDADiskDescriptionMediaBSDNameKey] as? String else {
            return nil
        }

        let identity = DiskArbitrationVolumeOperator.DiskUUIDResolver.identity(from: diskInfo)
        let diskUUID = identity?.uuid
        let id = diskUUID?.uuidString ?? fallbackID(name: name, bsdName: bsdName, diskInfo: diskInfo)

        let category: Category
        if disk.isDiskImage() {
            category = .diskImage
        } else if let isInternalDevice = diskInfo[kDADiskDescriptionDeviceInternalKey] as? Bool, isInternalDevice {
            category = .internalVolume
        } else {
            category = .external
        }

        let isMediaEjectable = (diskInfo[kDADiskDescriptionMediaEjectableKey] as? Bool) ?? false
        let isEncrypted = (diskInfo[kDADiskDescriptionMediaEncryptedKey] as? Bool) ?? false
        let isAPFS = (diskInfo[kDADiskDescriptionVolumeKindKey] as? String) == "apfs"

        // Include disk images, macOS-ejectable media, and external devices such as Thunderbolt SSDs whose media is not classified as ejectable but can still be unmounted.
        guard category == .diskImage || isMediaEjectable || category == .external else {
            return nil
        }

        if diskUUID == nil {
            Log.volumeOperations.info("Managing volume without Disk Arbitration UUID; \(VolumeLogLabelFormatter.label(uuid: nil, bsdName: bsdName))")
        }

        return Volume(
            id: id,
            diskUUID: diskUUID,
            diskUUIDKey: identity?.key ?? kDADiskDescriptionVolumeUUIDKey,
            name: name,
            url: url,
            bsdName: bsdName,
            wholeDiskBSDName: wholeDiskBSDName(for: disk, fallbackBSDName: bsdName),
            category: category,
            isEncrypted: isEncrypted,
            isAPFS: isAPFS
        )
    }

    /// Returns one representative volume per parent whole disk, preserving input order.
    static func uniqueWholeDiskRepresentatives(from volumes: [Volume]) -> [Volume] {
        var seenWholeDiskBSDNames: Set<String> = []

        return volumes.filter { volume in
            seenWholeDiskBSDNames.insert(volume.wholeDiskBSDName).inserted
        }
    }

    /// Resolves the parent whole-disk BSD identifier for a Disk Arbitration disk.
    private static func wholeDiskBSDName(for disk: DADisk, fallbackBSDName: String) -> String {
        guard let wholeDisk = DADiskCopyWholeDisk(disk),
              let wholeDiskInfo = DADiskCopyDescription(wholeDisk) as? [NSString: Any],
              let wholeDiskBSDName = wholeDiskInfo[kDADiskDescriptionMediaBSDNameKey] as? String,
              !wholeDiskBSDName.isEmpty else {
            return fallbackBSDName
        }

        return wholeDiskBSDName
    }

    /// Returns the best user-visible name for a mounted volume.
    static func displayName(for url: URL, diskInfo: [NSString: Any]) -> String? {
        if let volumeName = diskInfo[kDADiskDescriptionVolumeNameKey] as? String,
           let name = normalizedName(volumeName) {
            return name
        }

        if let resourceName = url.resourceName(for: .volumeLocalizedNameKey) {
            return resourceName
        }

        if let resourceName = url.resourceName(for: .volumeNameKey) {
            return resourceName
        }

        if let displayName = normalizedName(FileManager.default.displayName(atPath: url.path)) {
            return displayName
        }

        return normalizedName(url.lastPathComponent)
    }

    /// Trims unusable names from filesystem and metadata APIs.
    private static func normalizedName(_ name: String) -> String? {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalizedName.isEmpty ? nil : normalizedName
    }

    /// Builds a best-effort identifier for volumes whose filesystems do not expose Disk Arbitration UUID metadata.
    private static func fallbackID(name: String, bsdName: String, diskInfo: [NSString: Any]) -> String {
        let identityComponents = [
            "fallback",
            diskInfo[kDADiskDescriptionDeviceVendorKey] as? String,
            diskInfo[kDADiskDescriptionDeviceModelKey] as? String,
            diskInfo[kDADiskDescriptionMediaNameKey] as? String,
            diskInfo[kDADiskDescriptionMediaSizeKey].map { String(describing: $0) },
            diskInfo[kDADiskDescriptionVolumeKindKey] as? String,
            name,
            bsdName
        ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        return identityComponents.joined(separator: "|")
    }

}

private extension URL {

    /// Returns a non-empty string resource value for this URL.
    func resourceName(for key: URLResourceKey) -> String? {
        guard let value = try? resourceValues(forKeys: [key]) else {
            return nil
        }

        let name: String?
        switch key {
        case .volumeLocalizedNameKey:
            name = value.volumeLocalizedName
        case .volumeNameKey:
            name = value.volumeName
        default:
            name = nil
        }

        guard let name else {
            return nil
        }

        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalizedName.isEmpty ? nil : normalizedName
    }
}

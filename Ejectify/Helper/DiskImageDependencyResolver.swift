//
//  DiskImageDependencyResolver.swift
//  Ejectify
//
//  Created by Codex on 14/08/2026.
//

import Foundation

/// Discovers mounted disk image attachments and their backing-volume relationships.
enum DiskImageDependencyResolver {

    /// A mounted disk image attachment and the information required to detach or restore it.
    struct Attachment: Equatable, Sendable {
        let rootBSDName: String
        let deviceBSDNames: Set<String>
        let backingVolumeURL: URL?
        let relativeBackingPath: String?
        let isWritable: Bool
        let isEncrypted: Bool
        let hasShadow: Bool
        let mountedVolumeIDs: Set<String>

        /// Indicates whether an automatic detach can be reversed without losing attachment options.
        var supportsAutomaticRestore: Bool {
            guard let relativeBackingPath else {
                return false
            }
            return !hasShadow && backingVolumeURL != nil && !relativeBackingPath.isEmpty
        }
    }

    /// The result of attempting disk image dependency discovery.
    enum Result: Equatable, Sendable {
        case success([Attachment])
        case failure
    }

    /// A parsed image record used only while resolving its backing volume.
    struct ImageRecord: Equatable, Sendable {
        let rootBSDName: String
        let deviceBSDNames: Set<String>
        let backingFileURL: URL
        let isWritable: Bool
        let isEncrypted: Bool
        let hasShadow: Bool
    }

    /// Valid image records plus the number of malformed records skipped during parsing.
    struct ParsedInfo: Equatable, Sendable {
        let records: [ImageRecord]
        let skippedRecordCount: Int
    }

    /// Resolved attachments plus image devices whose backing volumes were unavailable.
    struct AttachmentResolution: Equatable, Sendable {
        let attachments: [Attachment]
        let unresolvedDeviceBSDNames: [Set<String>]
    }

    /// Runs `hdiutil` away from the main actor and resolves backing files to mounted volumes.
    static func resolve(mountedVolumes: [VolumeSnapshot]) async -> Result {
        return await Task.detached(priority: .utility) {
            resolveSynchronously(mountedVolumes: mountedVolumes)
        }.value
    }

    /// Parses structured `hdiutil info` output into temporary image records.
    static func parseInfo(terminationStatus: Int32, output: Data) -> ParsedInfo? {
        guard terminationStatus == 0,
              let propertyList = try? PropertyListSerialization.propertyList(from: output, format: nil),
              let root = propertyList as? [String: Any],
              let images = root["images"] as? [[String: Any]] else {
            return nil
        }

        var records: [ImageRecord] = []
        var skippedRecordCount = 0
        records.reserveCapacity(images.count)

        for image in images {
            guard let record = imageRecord(from: image) else {
                skippedRecordCount += 1
                continue
            }
            records.append(record)
        }

        return ParsedInfo(records: records, skippedRecordCount: skippedRecordCount)
    }

    /// Resolves every available backing volume while preserving unrelated successful attachments.
    static func resolveAttachments(
        from records: [ImageRecord],
        mountedVolumes: [VolumeSnapshot],
        backingVolumeResolver: (URL) -> URL?
    ) -> AttachmentResolution {
        var attachments: [Attachment] = []
        var unresolvedDeviceBSDNames: [Set<String>] = []
        attachments.reserveCapacity(records.count)

        for record in records {
            let backingVolumeURL = backingVolumeResolver(record.backingFileURL)
            let relativeBackingPath = backingVolumeURL.flatMap {
                relativePath(from: $0, to: record.backingFileURL)
            }

            if backingVolumeURL == nil || relativeBackingPath == nil {
                unresolvedDeviceBSDNames.append(record.deviceBSDNames)
            }

            let mountedVolumeIDs = Set(
                mountedVolumes.lazy
                    .filter { snapshot in
                        snapshot.category == .diskImage
                            && (record.deviceBSDNames.contains(snapshot.bsdName)
                                || record.deviceBSDNames.contains(snapshot.wholeDiskBSDName))
                    }
                    .map(\.id)
            )

            attachments.append(
                Attachment(
                    rootBSDName: record.rootBSDName,
                    deviceBSDNames: record.deviceBSDNames,
                    backingVolumeURL: backingVolumeURL,
                    relativeBackingPath: relativeBackingPath,
                    isWritable: record.isWritable,
                    isEncrypted: record.isEncrypted,
                    hasShadow: record.hasShadow,
                    mountedVolumeIDs: mountedVolumeIDs
                )
            )
        }

        return AttachmentResolution(
            attachments: attachments,
            unresolvedDeviceBSDNames: unresolvedDeviceBSDNames
        )
    }

    /// Immutable mounted-volume fields safe to pass to background discovery work and unit tests.
    struct VolumeSnapshot: Equatable, Sendable {
        let id: String
        let bsdName: String
        let wholeDiskBSDName: String
        let category: Volume.Category

        /// Captures only fields needed to associate a mounted volume with an image attachment.
        init(_ volume: Volume) {
            id = volume.id
            bsdName = volume.bsdName
            wholeDiskBSDName = volume.wholeDiskBSDName
            category = volume.category
        }

        /// Creates a snapshot directly for deterministic dependency tests.
        init(id: String, bsdName: String, wholeDiskBSDName: String, category: Volume.Category) {
            self.id = id
            self.bsdName = bsdName
            self.wholeDiskBSDName = wholeDiskBSDName
            self.category = category
        }
    }

    /// Parses one image dictionary without retaining unstructured command output.
    private static func imageRecord(from image: [String: Any]) -> ImageRecord? {
        guard let backingPath = image["image-path"] as? String,
              !backingPath.isEmpty,
              let systemEntities = image["system-entities"] as? [[String: Any]] else {
            return nil
        }

        let orderedBSDNames = systemEntities.compactMap { entity -> String? in
            guard let deviceEntry = entity["dev-entry"] as? String else {
                return nil
            }

            let bsdName = URL(fileURLWithPath: deviceEntry).lastPathComponent
            return bsdName.isEmpty ? nil : bsdName
        }

        guard let rootBSDName = orderedBSDNames.first,
              rootBSDName.range(of: "^disk[0-9]+$", options: .regularExpression) != nil else {
            return nil
        }

        let shadowPath = image["shadow-path"] as? String
        return ImageRecord(
            rootBSDName: rootBSDName,
            deviceBSDNames: Set(orderedBSDNames),
            backingFileURL: URL(fileURLWithPath: backingPath),
            isWritable: (image["writeable"] as? Bool) ?? false,
            isEncrypted: (image["image-encrypted"] as? Bool) ?? false,
            hasShadow: shadowPath?.isEmpty == false
        )
    }

    /// Returns a path relative to the backing volume without persisting the volume mount point.
    private static func relativePath(from volumeURL: URL, to fileURL: URL) -> String? {
        let volumeComponents = volumeURL.standardizedFileURL.pathComponents
        let fileComponents = fileURL.standardizedFileURL.pathComponents

        guard fileComponents.count > volumeComponents.count,
              fileComponents.prefix(volumeComponents.count).elementsEqual(volumeComponents) else {
            return nil
        }

        return fileComponents.dropFirst(volumeComponents.count).joined(separator: "/")
    }

    /// Invokes `hdiutil` and resolves available backing files without preserving absolute paths.
    private static func resolveSynchronously(mountedVolumes: [VolumeSnapshot]) -> Result {
        let process = Process()
        let outputPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["info", "-plist"]
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return .failure
        }

        let output = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard let parsedInfo = parseInfo(
            terminationStatus: process.terminationStatus,
            output: output
        ) else {
            return .failure
        }

        if parsedInfo.skippedRecordCount > 0 {
            Log.volumeOperations.warning(
                "Malformed disk image attachment records skipped; count=\(parsedInfo.skippedRecordCount)"
            )
        }

        let resolution = resolveAttachments(
            from: parsedInfo.records,
            mountedVolumes: mountedVolumes
        ) { backingFileURL in
            try? backingFileURL.resourceValues(forKeys: [.volumeURLKey]).volume
        }

        for unresolvedDeviceBSDNames in resolution.unresolvedDeviceBSDNames {
            let deviceBSDNames = unresolvedDeviceBSDNames.sorted().joined(separator: ",")
            Log.volumeOperations.warning(
                "Disk image backing volume could not be resolved; imageBSDNames=\(deviceBSDNames); dependency=skipped"
            )
        }

        return .success(resolution.attachments)
    }
}

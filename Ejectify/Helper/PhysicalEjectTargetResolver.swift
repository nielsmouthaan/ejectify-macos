//
//  PhysicalEjectTargetResolver.swift
//  Ejectify
//
//  Created by Codex on 14/08/2026.
//

import Foundation

/// Resolves mounted volumes to external physical whole disks suitable for ejection.
enum PhysicalEjectTargetResolver {

    /// Immutable volume fields used during physical-target discovery.
    struct Request: Equatable, Sendable {
        let volumeID: String
        let bsdName: String
    }

    /// Physical targets per selected volume plus requests that could not be resolved safely.
    struct Resolution: Equatable, Sendable {
        let targetsByVolumeID: [String: Set<String>]
        let unresolvedVolumeIDs: Set<String>
    }

    /// Structured fields used to follow APFS physical stores and validate final targets.
    struct DiskInfo: Equatable, Sendable {
        let deviceIdentifier: String
        let parentWholeDisk: String?
        let physicalStoreBSDNames: [String]
        let isWholeDisk: Bool
        let isInternal: Bool
        let virtualOrPhysical: String?

        /// Indicates whether this record represents a safe external physical eject target.
        var isExternalPhysicalWholeDisk: Bool {
            isWholeDisk
                && isInternal == false
                && virtualOrPhysical?.caseInsensitiveCompare("Physical") == .orderedSame
        }
    }

    /// Resolves all requests away from the main actor using structured `diskutil` output.
    static func resolve(requests: [Request]) async -> Resolution {
        await Task.detached(priority: .utility) {
            resolve(requests: requests, infoProvider: diskInfoSynchronously)
        }.value
    }

    /// Resolves requests using an injectable info provider for deterministic unit tests.
    static func resolve(
        requests: [Request],
        infoProvider: (String) -> DiskInfo?
    ) -> Resolution {
        var targetsByVolumeID: [String: Set<String>] = [:]
        var unresolvedVolumeIDs: Set<String> = []

        for request in requests {
            guard let sourceInfo = infoProvider(request.bsdName) else {
                unresolvedVolumeIDs.insert(request.volumeID)
                continue
            }

            let candidateWholeDiskNames: Set<String>
            if sourceInfo.physicalStoreBSDNames.isEmpty {
                if sourceInfo.isWholeDisk {
                    candidateWholeDiskNames = [sourceInfo.deviceIdentifier]
                } else if let parentWholeDisk = sourceInfo.parentWholeDisk {
                    candidateWholeDiskNames = [parentWholeDisk]
                } else {
                    unresolvedVolumeIDs.insert(request.volumeID)
                    continue
                }
            } else {
                var physicalWholeDisks: Set<String> = []
                var physicalStoreResolutionFailed = false

                for physicalStoreBSDName in sourceInfo.physicalStoreBSDNames {
                    guard let physicalStoreInfo = infoProvider(physicalStoreBSDName),
                          let parentWholeDisk = physicalStoreInfo.parentWholeDisk else {
                        physicalStoreResolutionFailed = true
                        break
                    }
                    physicalWholeDisks.insert(parentWholeDisk)
                }

                guard !physicalStoreResolutionFailed, !physicalWholeDisks.isEmpty else {
                    unresolvedVolumeIDs.insert(request.volumeID)
                    continue
                }
                candidateWholeDiskNames = physicalWholeDisks
            }

            let validatedTargets = Set(candidateWholeDiskNames.compactMap { candidate -> String? in
                guard let wholeDiskInfo = infoProvider(candidate),
                      wholeDiskInfo.isExternalPhysicalWholeDisk else {
                    return nil
                }
                return wholeDiskInfo.deviceIdentifier
            })

            guard validatedTargets.count == candidateWholeDiskNames.count else {
                unresolvedVolumeIDs.insert(request.volumeID)
                continue
            }
            targetsByVolumeID[request.volumeID] = validatedTargets
        }

        return Resolution(
            targetsByVolumeID: targetsByVolumeID,
            unresolvedVolumeIDs: unresolvedVolumeIDs
        )
    }

    /// Parses one `diskutil info -plist` response without retaining unstructured output.
    static func parseInfo(terminationStatus: Int32, output: Data) -> DiskInfo? {
        guard terminationStatus == 0,
              let propertyList = try? PropertyListSerialization.propertyList(from: output, format: nil),
              let dictionary = propertyList as? [String: Any],
              let deviceIdentifier = dictionary["DeviceIdentifier"] as? String,
              !deviceIdentifier.isEmpty else {
            return nil
        }

        let physicalStoreBSDNames = (dictionary["APFSPhysicalStores"] as? [[String: Any]])?
            .compactMap { $0["APFSPhysicalStore"] as? String } ?? []

        return DiskInfo(
            deviceIdentifier: deviceIdentifier,
            parentWholeDisk: dictionary["ParentWholeDisk"] as? String,
            physicalStoreBSDNames: physicalStoreBSDNames,
            isWholeDisk: (dictionary["WholeDisk"] as? Bool) ?? false,
            isInternal: (dictionary["Internal"] as? Bool) ?? true,
            virtualOrPhysical: dictionary["VirtualOrPhysical"] as? String
        )
    }

    /// Runs one structured `diskutil info` query for a BSD identifier.
    private static func diskInfoSynchronously(bsdName: String) -> DiskInfo? {
        let process = Process()
        let outputPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = ["info", "-plist", bsdName]
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        let output = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return parseInfo(terminationStatus: process.terminationStatus, output: output)
    }
}

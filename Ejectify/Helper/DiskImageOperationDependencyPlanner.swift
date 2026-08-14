//
//  DiskImageOperationDependencyPlanner.swift
//  Ejectify
//
//  Created by Codex on 14/08/2026.
//

import Foundation

/// Builds typed disk operations and dependencies from mounted image attachments and physical targets.
enum DiskImageOperationDependencyPlanner {

    /// The user-selected operation used to decide when a disk image must be detached.
    enum Operation: String, Sendable {
        case eject
        case unmount
    }

    /// One deduplicated operation executed by the batch scheduler.
    enum Target: Hashable, Sendable {
        case unmount(volumeID: String, bsdName: String)
        case detach(rootBSDName: String)
        case eject(wholeDiskBSDName: String)
        case unavailable(id: String, bsdName: String)

        /// Stable identity used by the dependency scheduler.
        var id: String {
            switch self {
            case .unmount(let volumeID, _):
                "unmount:\(volumeID)"
            case .detach(let rootBSDName):
                "detach:\(rootBSDName)"
            case .eject(let wholeDiskBSDName):
                "eject:\(wholeDiskBSDName)"
            case .unavailable(let id, _):
                "unavailable:\(id)"
            }
        }

        /// Privacy-safe BSD identifier used in operation logs.
        var logBSDName: String {
            switch self {
            case .unmount(_, let bsdName), .unavailable(_, let bsdName):
                bsdName
            case .detach(let rootBSDName), .eject(let rootBSDName):
                rootBSDName
            }
        }
    }

    /// One selected image detach that must finish before its selected host operation starts.
    struct Dependency: Hashable, Sendable {
        let prerequisiteTargetID: String
        let hostTargetID: String
        let prerequisiteBSDName: String
        let hostBSDName: String
    }

    /// A mounted but unchecked image on a selected host that remains untouched.
    struct UncheckedImage: Hashable, Sendable {
        let imageBSDName: String
        let hostBSDName: String
    }

    /// Typed targets, dependency edges, and support-relevant planning decisions for one batch.
    struct Plan: Equatable, Sendable {
        let targets: [Target]
        let prerequisitesByTarget: [String: Set<String>]
        let dependencies: [Dependency]
        let uncheckedImages: [UncheckedImage]
        let detachedAttachmentBSDNames: Set<String>
    }

    /// Creates a typed operation graph for all selected mounted volumes.
    static func makePlan(
        mountedVolumes: [Volume],
        targetVolumes: [Volume],
        attachments: [DiskImageDependencyResolver.Attachment],
        physicalEjectTargetsByVolumeID: [String: Set<String>],
        operation: Operation,
        requiresAutomaticRestore: Bool = false
    ) -> Plan {
        let selectedVolumeIDs = Set(targetVolumes.map(\.id))
        let attachmentByVolumeID = attachmentLookup(attachments: attachments)

        let detachedAttachmentBSDNames = Set(attachments.compactMap { attachment -> String? in
            let attachmentIsSelected = attachment.mountedVolumeIDs.contains(where: selectedVolumeIDs.contains)
            guard attachmentIsSelected else {
                return nil
            }

            if operation == .eject {
                return attachment.rootBSDName
            }

            if requiresAutomaticRestore, !attachment.supportsAutomaticRestore {
                return nil
            }

            guard let backingVolumeURL = attachment.backingVolumeURL,
                  let hostVolume = mountedVolumes.first(where: {
                      $0.url.standardizedFileURL == backingVolumeURL.standardizedFileURL
                  }), selectedVolumeIDs.contains(hostVolume.id) else {
                return nil
            }
            return attachment.rootBSDName
        })

        var targetsByID: [String: Target] = [:]
        var orderedTargetIDs: [String] = []
        var targetIDsByVolumeID: [String: Set<String>] = [:]

        func addTarget(_ target: Target, forVolumeID volumeID: String? = nil) {
            if targetsByID[target.id] == nil {
                targetsByID[target.id] = target
                orderedTargetIDs.append(target.id)
            }
            if let volumeID {
                targetIDsByVolumeID[volumeID, default: []].insert(target.id)
            }
        }

        for volume in targetVolumes {
            switch operation {
            case .unmount:
                if let attachment = attachmentByVolumeID[volume.id],
                   detachedAttachmentBSDNames.contains(attachment.rootBSDName) {
                    addTarget(.detach(rootBSDName: attachment.rootBSDName), forVolumeID: volume.id)
                } else {
                    addTarget(
                        .unmount(volumeID: volume.id, bsdName: volume.bsdName),
                        forVolumeID: volume.id
                    )
                }
            case .eject:
                if volume.category == .diskImage {
                    if let attachment = attachmentByVolumeID[volume.id] {
                        addTarget(.detach(rootBSDName: attachment.rootBSDName), forVolumeID: volume.id)
                    } else {
                        addTarget(
                            .unavailable(id: volume.id, bsdName: volume.bsdName),
                            forVolumeID: volume.id
                        )
                    }
                    continue
                }

                guard let physicalTargets = physicalEjectTargetsByVolumeID[volume.id],
                      !physicalTargets.isEmpty else {
                    addTarget(
                        .unavailable(id: volume.id, bsdName: volume.bsdName),
                        forVolumeID: volume.id
                    )
                    continue
                }

                for physicalTarget in physicalTargets.sorted() {
                    addTarget(.eject(wholeDiskBSDName: physicalTarget), forVolumeID: volume.id)
                }
            }
        }

        // Every selected mounted volume from a detached multi-volume image maps to the same detach target.
        for attachment in attachments where detachedAttachmentBSDNames.contains(attachment.rootBSDName) {
            let detachTarget = Target.detach(rootBSDName: attachment.rootBSDName)
            addTarget(detachTarget)
            for volumeID in attachment.mountedVolumeIDs where selectedVolumeIDs.contains(volumeID) {
                targetIDsByVolumeID[volumeID, default: []].insert(detachTarget.id)
            }
        }

        var prerequisitesByTarget: [String: Set<String>] = [:]
        var dependencies: Set<Dependency> = []
        var uncheckedImages: Set<UncheckedImage> = []

        for attachment in attachments {
            guard let backingVolumeURL = attachment.backingVolumeURL,
                  let hostVolume = mountedVolumes.first(where: {
                      $0.url.standardizedFileURL == backingVolumeURL.standardizedFileURL
                  }), selectedVolumeIDs.contains(hostVolume.id),
            let hostTargetIDs = targetIDsByVolumeID[hostVolume.id],
            !hostTargetIDs.isEmpty else {
                continue
            }

            let attachmentIsSelected = attachment.mountedVolumeIDs.contains(where: selectedVolumeIDs.contains)
            let detachTarget = Target.detach(rootBSDName: attachment.rootBSDName)

            guard attachmentIsSelected else {
                for hostTargetID in hostTargetIDs {
                    guard let hostTarget = targetsByID[hostTargetID] else {
                        continue
                    }
                    uncheckedImages.insert(
                        UncheckedImage(
                            imageBSDName: attachment.rootBSDName,
                            hostBSDName: hostTarget.logBSDName
                        )
                    )
                }
                continue
            }

            guard detachedAttachmentBSDNames.contains(attachment.rootBSDName),
                  targetsByID[detachTarget.id] != nil else {
                continue
            }

            for hostTargetID in hostTargetIDs where hostTargetID != detachTarget.id {
                guard let hostTarget = targetsByID[hostTargetID] else {
                    continue
                }
                prerequisitesByTarget[hostTargetID, default: []].insert(detachTarget.id)
                dependencies.insert(
                    Dependency(
                        prerequisiteTargetID: detachTarget.id,
                        hostTargetID: hostTargetID,
                        prerequisiteBSDName: attachment.rootBSDName,
                        hostBSDName: hostTarget.logBSDName
                    )
                )
            }
        }

        let targets = orderedTargetIDs.compactMap { targetsByID[$0] }
        return Plan(
            targets: targets,
            prerequisitesByTarget: prerequisitesByTarget,
            dependencies: dependencies.sorted {
                ($0.hostBSDName, $0.prerequisiteBSDName) < ($1.hostBSDName, $1.prerequisiteBSDName)
            },
            uncheckedImages: uncheckedImages.sorted {
                ($0.hostBSDName, $0.imageBSDName) < ($1.hostBSDName, $1.imageBSDName)
            },
            detachedAttachmentBSDNames: detachedAttachmentBSDNames
        )
    }

    /// Maps each mounted image-volume identity to its complete attachment.
    private static func attachmentLookup(
        attachments: [DiskImageDependencyResolver.Attachment]
    ) -> [String: DiskImageDependencyResolver.Attachment] {
        var attachmentByVolumeID: [String: DiskImageDependencyResolver.Attachment] = [:]
        for attachment in attachments {
            for volumeID in attachment.mountedVolumeIDs {
                attachmentByVolumeID[volumeID] = attachment
            }
        }
        return attachmentByVolumeID
    }
}

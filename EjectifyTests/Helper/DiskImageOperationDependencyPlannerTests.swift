//
//  DiskImageOperationDependencyPlannerTests.swift
//  EjectifyTests
//
//  Created by Codex on 14/08/2026.
//

import Foundation
import Testing

struct DiskImageOperationDependencyPlannerTests {

    @Test func ejectModeDetachesImageBeforeResolvedPhysicalDisk() {
        let host = makeVolume(id: "host", url: "/Volumes/Host", bsdName: "disk13s1")
        let image = makeVolume(
            id: "image",
            url: "/Volumes/Image",
            bsdName: "disk15s1",
            category: .diskImage
        )

        let plan = makePlan(
            mountedVolumes: [host, image],
            targetVolumes: [host, image],
            attachments: [attachment(rootBSDName: "disk14", imageVolumeIDs: ["image"], hostURL: "/Volumes/Host")],
            physicalTargets: ["host": ["disk12"]],
            operation: .eject
        )

        #expect(Set(plan.targets) == [.detach(rootBSDName: "disk14"), .eject(wholeDiskBSDName: "disk12")])
        #expect(plan.prerequisitesByTarget == ["eject:disk12": ["detach:disk14"]])
        #expect(plan.dependencies.first?.prerequisiteBSDName == "disk14")
        #expect(plan.dependencies.first?.hostBSDName == "disk12")
    }

    @Test func unmountModeReplacesImageVolumeWithAttachmentDetach() {
        let host = makeVolume(id: "host", url: "/Volumes/Host", bsdName: "disk2s1")
        let image = makeVolume(id: "image", url: "/Volumes/Image", bsdName: "disk8s1", category: .diskImage)

        let plan = makePlan(
            mountedVolumes: [host, image],
            targetVolumes: [host, image],
            attachments: [attachment(rootBSDName: "disk8", imageVolumeIDs: ["image"], hostURL: "/Volumes/Host")],
            operation: .unmount
        )

        #expect(Set(plan.targets) == [
            .unmount(volumeID: "host", bsdName: "disk2s1"),
            .detach(rootBSDName: "disk8")
        ])
        #expect(plan.prerequisitesByTarget == ["unmount:host": ["detach:disk8"]])
    }

    @Test func imageWithoutSelectedHostReceivesOrdinaryUnmount() {
        let host = makeVolume(id: "host", url: "/Volumes/Host", bsdName: "disk2s1")
        let image = makeVolume(id: "image", url: "/Volumes/Image", bsdName: "disk8s1", category: .diskImage)

        let plan = makePlan(
            mountedVolumes: [host, image],
            targetVolumes: [image],
            attachments: [attachment(rootBSDName: "disk8", imageVolumeIDs: ["image"], hostURL: "/Volumes/Host")],
            operation: .unmount
        )

        #expect(plan.targets == [.unmount(volumeID: "image", bsdName: "disk8s1")])
        #expect(plan.prerequisitesByTarget.isEmpty)
    }

    @Test func uncheckedImageDoesNotDelaySelectedHost() {
        let host = makeVolume(id: "host", url: "/Volumes/Host", bsdName: "disk2s1")
        let image = makeVolume(id: "image", url: "/Volumes/Image", bsdName: "disk8s1", category: .diskImage)

        let plan = makePlan(
            mountedVolumes: [host, image],
            targetVolumes: [host],
            attachments: [attachment(rootBSDName: "disk8", imageVolumeIDs: ["image"], hostURL: "/Volumes/Host")],
            physicalTargets: ["host": ["disk2"]],
            operation: .eject
        )

        #expect(plan.prerequisitesByTarget.isEmpty)
        #expect(plan.uncheckedImages == [.init(imageBSDName: "disk8", hostBSDName: "disk2")])
    }

    @Test func oneSelectedVolumeSelectsEntireMultiVolumeAttachment() {
        let host = makeVolume(id: "host", url: "/Volumes/Host", bsdName: "disk2s1")
        let firstImageVolume = makeVolume(
            id: "image-a",
            url: "/Volumes/Image A",
            bsdName: "disk8s1",
            category: .diskImage
        )
        let secondImageVolume = makeVolume(
            id: "image-b",
            url: "/Volumes/Image B",
            bsdName: "disk8s2",
            category: .diskImage
        )

        let plan = makePlan(
            mountedVolumes: [host, firstImageVolume, secondImageVolume],
            targetVolumes: [host, firstImageVolume],
            attachments: [
                attachment(
                    rootBSDName: "disk8",
                    imageVolumeIDs: ["image-a", "image-b"],
                    hostURL: "/Volumes/Host"
                )
            ],
            operation: .unmount
        )

        #expect(plan.targets.count(where: { $0 == .detach(rootBSDName: "disk8") }) == 1)
        #expect(plan.prerequisitesByTarget == ["unmount:host": ["detach:disk8"]])
    }

    @Test func unsupportedAutomaticRestoreFallsBackToVolumeUnmount() {
        let host = makeVolume(id: "host", url: "/Volumes/Host", bsdName: "disk2s1")
        let image = makeVolume(id: "image", url: "/Volumes/Image", bsdName: "disk8s1", category: .diskImage)
        let shadowAttachment = attachment(
            rootBSDName: "disk8",
            imageVolumeIDs: ["image"],
            hostURL: "/Volumes/Host",
            hasShadow: true
        )

        let plan = makePlan(
            mountedVolumes: [host, image],
            targetVolumes: [host, image],
            attachments: [shadowAttachment],
            operation: .unmount,
            requiresAutomaticRestore: true
        )

        #expect(Set(plan.targets) == [
            .unmount(volumeID: "host", bsdName: "disk2s1"),
            .unmount(volumeID: "image", bsdName: "disk8s1")
        ])
        #expect(plan.prerequisitesByTarget.isEmpty)
        #expect(plan.uncheckedImages.isEmpty)
    }

    @Test func nestedImagesCreateInnerOuterPhysicalChain() {
        let physicalHost = makeVolume(id: "physical", url: "/Volumes/Physical", bsdName: "disk13s1")
        let outerImage = makeVolume(id: "outer", url: "/Volumes/Outer", bsdName: "disk15s1", category: .diskImage)
        let innerImage = makeVolume(id: "inner", url: "/Volumes/Inner", bsdName: "disk17s1", category: .diskImage)

        let plan = makePlan(
            mountedVolumes: [physicalHost, outerImage, innerImage],
            targetVolumes: [physicalHost, outerImage, innerImage],
            attachments: [
                attachment(rootBSDName: "disk14", imageVolumeIDs: ["outer"], hostURL: "/Volumes/Physical"),
                attachment(rootBSDName: "disk16", imageVolumeIDs: ["inner"], hostURL: "/Volumes/Outer")
            ],
            physicalTargets: ["physical": ["disk12"]],
            operation: .eject
        )

        #expect(plan.prerequisitesByTarget == [
            "detach:disk14": ["detach:disk16"],
            "eject:disk12": ["detach:disk14"]
        ])
    }

    @Test func unresolvedImageEjectBecomesExplicitFailureTarget() {
        let image = makeVolume(id: "image", url: "/Volumes/Image", bsdName: "disk8s1", category: .diskImage)

        let plan = makePlan(
            mountedVolumes: [image],
            targetVolumes: [image],
            attachments: [],
            operation: .eject
        )

        #expect(plan.targets == [.unavailable(id: "image", bsdName: "disk8s1")])
    }

    @Test func imageWithUnresolvedBackingHostCanStillDetachInEjectMode() {
        let image = makeVolume(id: "image", url: "/Volumes/Image", bsdName: "disk8s1", category: .diskImage)
        let unresolvedAttachment = DiskImageDependencyResolver.Attachment(
            rootBSDName: "disk8",
            deviceBSDNames: ["disk8", "disk8s1"],
            backingVolumeURL: nil,
            relativeBackingPath: nil,
            isWritable: false,
            isEncrypted: false,
            hasShadow: false,
            mountedVolumeIDs: ["image"]
        )

        let plan = makePlan(
            mountedVolumes: [image],
            targetVolumes: [image],
            attachments: [unresolvedAttachment],
            operation: .eject
        )

        #expect(plan.targets == [.detach(rootBSDName: "disk8")])
        #expect(plan.prerequisitesByTarget.isEmpty)
    }

    private func makePlan(
        mountedVolumes: [Volume],
        targetVolumes: [Volume],
        attachments: [DiskImageDependencyResolver.Attachment],
        physicalTargets: [String: Set<String>] = [:],
        operation: DiskImageOperationDependencyPlanner.Operation,
        requiresAutomaticRestore: Bool = false
    ) -> DiskImageOperationDependencyPlanner.Plan {
        DiskImageOperationDependencyPlanner.makePlan(
            mountedVolumes: mountedVolumes,
            targetVolumes: targetVolumes,
            attachments: attachments,
            physicalEjectTargetsByVolumeID: physicalTargets,
            operation: operation,
            requiresAutomaticRestore: requiresAutomaticRestore
        )
    }

    private func makeVolume(
        id: String,
        url: String,
        bsdName: String,
        category: Volume.Category = .external
    ) -> Volume {
        Volume(
            id: id,
            diskUUID: nil,
            name: "Test Volume",
            url: URL(fileURLWithPath: url),
            bsdName: bsdName,
            wholeDiskBSDName: bsdName,
            category: category,
            isEncrypted: false,
            isAPFS: false
        )
    }

    private func attachment(
        rootBSDName: String,
        imageVolumeIDs: Set<String>,
        hostURL: String,
        hasShadow: Bool = false
    ) -> DiskImageDependencyResolver.Attachment {
        .init(
            rootBSDName: rootBSDName,
            deviceBSDNames: [rootBSDName],
            backingVolumeURL: URL(fileURLWithPath: hostURL),
            relativeBackingPath: "Image.dmg",
            isWritable: false,
            isEncrypted: false,
            hasShadow: hasShadow,
            mountedVolumeIDs: imageVolumeIDs
        )
    }
}

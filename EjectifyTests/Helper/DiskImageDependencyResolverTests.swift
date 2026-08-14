//
//  DiskImageDependencyResolverTests.swift
//  EjectifyTests
//
//  Created by Codex on 14/08/2026.
//

import Foundation
import Testing

struct DiskImageDependencyResolverTests {

    @Test func parsesAttachmentRootAndAllAPFSDevices() throws {
        let output = try makeInfoOutput(
            images: [
                imageDictionary(
                    path: "/Volumes/Host/Test.dmg",
                    devices: ["disk8", "disk8s1", "disk9", "disk9s1"],
                    isWritable: true,
                    isEncrypted: true
                )
            ]
        )

        let parsedInfo = try #require(
            DiskImageDependencyResolver.parseInfo(terminationStatus: 0, output: output)
        )
        let record = try #require(parsedInfo.records.first)

        #expect(parsedInfo.skippedRecordCount == 0)
        #expect(record.rootBSDName == "disk8")
        #expect(record.deviceBSDNames == ["disk8", "disk8s1", "disk9", "disk9s1"])
        #expect(record.isWritable)
        #expect(record.isEncrypted)
        #expect(record.hasShadow == false)
    }

    @Test func recognizesShadowBackedAttachment() throws {
        var image = imageDictionary(
            path: "/Volumes/Host/Test.dmg",
            devices: ["disk8", "disk8s1"]
        )
        image["shadow-path"] = "/private/tmp/Test.shadow"
        let parsedInfo = try #require(
            DiskImageDependencyResolver.parseInfo(
                terminationStatus: 0,
                output: makeInfoOutput(images: [image])
            )
        )

        #expect(parsedInfo.records.first?.hasShadow == true)
    }

    @Test func malformedImageDoesNotDiscardValidImage() throws {
        let output = try makeInfoOutput(
            images: [
                ["image-path": "/Volumes/Host/Malformed.dmg"],
                imageDictionary(
                    path: "/Volumes/Host/Valid.dmg",
                    devices: ["disk10", "disk10s1"]
                )
            ]
        )

        let parsedInfo = try #require(
            DiskImageDependencyResolver.parseInfo(terminationStatus: 0, output: output)
        )

        #expect(parsedInfo.records.count == 1)
        #expect(parsedInfo.records.first?.rootBSDName == "disk10")
        #expect(parsedInfo.skippedRecordCount == 1)
    }

    @Test func rejectsMalformedHdiutilOutput() {
        let parsedInfo = DiskImageDependencyResolver.parseInfo(
            terminationStatus: 0,
            output: Data("not a property list".utf8)
        )

        #expect(parsedInfo == nil)
    }

    @Test func rejectsFailedHdiutilCommand() throws {
        let parsedInfo = DiskImageDependencyResolver.parseInfo(
            terminationStatus: 1,
            output: try makeInfoOutput(images: [])
        )

        #expect(parsedInfo == nil)
    }

    @Test func rejectsRecordWithoutRootAttachmentDevice() throws {
        let output = try makeInfoOutput(
            images: [
                imageDictionary(
                    path: "/Volumes/Host/Test.dmg",
                    devices: ["disk8s1"]
                )
            ]
        )

        let parsedInfo = try #require(
            DiskImageDependencyResolver.parseInfo(terminationStatus: 0, output: output)
        )

        #expect(parsedInfo.records.isEmpty)
        #expect(parsedInfo.skippedRecordCount == 1)
    }

    @Test func resolvesRelativePathAndMountedImageVolumes() {
        let backingFileURL = URL(fileURLWithPath: "/Volumes/Host/Images/Test.dmg")
        let hostVolumeURL = URL(fileURLWithPath: "/Volumes/Host")
        let records = [
            DiskImageDependencyResolver.ImageRecord(
                rootBSDName: "disk20",
                deviceBSDNames: ["disk20", "disk20s1", "disk21", "disk21s1"],
                backingFileURL: backingFileURL,
                isWritable: false,
                isEncrypted: false,
                hasShadow: false
            )
        ]
        let mountedVolumes = [
            snapshot(id: "image-a", bsdName: "disk21s1", wholeDiskBSDName: "disk21", category: .diskImage),
            snapshot(id: "unrelated", bsdName: "disk30s1", wholeDiskBSDName: "disk30", category: .external)
        ]

        let resolution = DiskImageDependencyResolver.resolveAttachments(
            from: records,
            mountedVolumes: mountedVolumes
        ) { _ in hostVolumeURL }

        let attachment = resolution.attachments.first
        #expect(attachment?.relativeBackingPath == "Images/Test.dmg")
        #expect(attachment?.mountedVolumeIDs == ["image-a"])
        #expect(attachment?.supportsAutomaticRestore == true)
    }

    @Test func unresolvedBackingVolumeDoesNotDiscardOtherAttachments() {
        let resolvableFileURL = URL(fileURLWithPath: "/Volumes/Host/Resolvable.dmg")
        let unresolvedFileURL = URL(fileURLWithPath: "/Unavailable/Unresolved.dmg")
        let hostVolumeURL = URL(fileURLWithPath: "/Volumes/Host")
        let records = [
            imageRecord(rootBSDName: "disk20", backingFileURL: resolvableFileURL),
            imageRecord(rootBSDName: "disk21", backingFileURL: unresolvedFileURL)
        ]

        let resolution = DiskImageDependencyResolver.resolveAttachments(
            from: records,
            mountedVolumes: []
        ) { backingFileURL in
            backingFileURL == resolvableFileURL ? hostVolumeURL : nil
        }

        #expect(resolution.attachments.map(\.rootBSDName) == ["disk20", "disk21"])
        #expect(resolution.attachments.last?.backingVolumeURL == nil)
        #expect(resolution.attachments.last?.relativeBackingPath == nil)
        #expect(resolution.attachments.last?.supportsAutomaticRestore == false)
        #expect(resolution.unresolvedDeviceBSDNames == [["disk21"]])
    }

    private func makeInfoOutput(images: [[String: Any]]) throws -> Data {
        try PropertyListSerialization.data(
            fromPropertyList: ["images": images],
            format: .xml,
            options: 0
        )
    }

    private func imageDictionary(
        path: String,
        devices: [String],
        isWritable: Bool = false,
        isEncrypted: Bool = false
    ) -> [String: Any] {
        [
            "image-path": path,
            "writeable": isWritable,
            "image-encrypted": isEncrypted,
            "system-entities": devices.map { ["dev-entry": "/dev/\($0)"] }
        ]
    }

    private func imageRecord(
        rootBSDName: String,
        backingFileURL: URL
    ) -> DiskImageDependencyResolver.ImageRecord {
        .init(
            rootBSDName: rootBSDName,
            deviceBSDNames: [rootBSDName],
            backingFileURL: backingFileURL,
            isWritable: false,
            isEncrypted: false,
            hasShadow: false
        )
    }

    private func snapshot(
        id: String,
        bsdName: String,
        wholeDiskBSDName: String,
        category: Volume.Category
    ) -> DiskImageDependencyResolver.VolumeSnapshot {
        .init(
            id: id,
            bsdName: bsdName,
            wholeDiskBSDName: wholeDiskBSDName,
            category: category
        )
    }
}

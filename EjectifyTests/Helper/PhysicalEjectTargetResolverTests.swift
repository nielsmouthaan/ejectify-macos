//
//  PhysicalEjectTargetResolverTests.swift
//  EjectifyTests
//
//  Created by Codex on 14/08/2026.
//

import Foundation
import Testing

struct PhysicalEjectTargetResolverTests {

    @Test func followsAPFSPhysicalStoreToExternalWholeDisk() {
        let records = [
            "disk13s1": info(
                device: "disk13s1",
                parent: "disk13",
                physicalStores: ["disk12s2"]
            ),
            "disk12s2": info(device: "disk12s2", parent: "disk12"),
            "disk12": info(
                device: "disk12",
                whole: true,
                internalDisk: false,
                virtualOrPhysical: "Physical"
            )
        ]

        let resolution = resolve(records: records, requests: [
            .init(volumeID: "host", bsdName: "disk13s1")
        ])

        #expect(resolution.targetsByVolumeID == ["host": ["disk12"]])
        #expect(resolution.unresolvedVolumeIDs.isEmpty)
    }

    @Test func resolvesDirectPartitionToPhysicalWholeDisk() {
        let records = [
            "disk5s1": info(device: "disk5s1", parent: "disk5"),
            "disk5": info(
                device: "disk5",
                whole: true,
                internalDisk: false,
                virtualOrPhysical: "Physical"
            )
        ]

        let resolution = resolve(records: records, requests: [
            .init(volumeID: "host", bsdName: "disk5s1")
        ])

        #expect(resolution.targetsByVolumeID == ["host": ["disk5"]])
    }

    @Test func resolvesEveryPhysicalStoreForMultiStoreAPFSContainer() {
        let records = [
            "disk20s1": info(
                device: "disk20s1",
                physicalStores: ["disk6s2", "disk7s2"]
            ),
            "disk6s2": info(device: "disk6s2", parent: "disk6"),
            "disk7s2": info(device: "disk7s2", parent: "disk7"),
            "disk6": info(device: "disk6", whole: true, internalDisk: false, virtualOrPhysical: "Physical"),
            "disk7": info(device: "disk7", whole: true, internalDisk: false, virtualOrPhysical: "Physical")
        ]

        let resolution = resolve(records: records, requests: [
            .init(volumeID: "host", bsdName: "disk20s1")
        ])

        #expect(resolution.targetsByVolumeID == ["host": ["disk6", "disk7"]])
    }

    @Test func rejectsInternalWholeDisk() {
        let records = [
            "disk3s1": info(device: "disk3s1", parent: "disk3"),
            "disk3": info(
                device: "disk3",
                whole: true,
                internalDisk: true,
                virtualOrPhysical: "Physical"
            )
        ]

        let resolution = resolve(records: records, requests: [
            .init(volumeID: "host", bsdName: "disk3s1")
        ])

        #expect(resolution.targetsByVolumeID.isEmpty)
        #expect(resolution.unresolvedVolumeIDs == ["host"])
    }

    @Test func rejectsVirtualWholeDisk() {
        let records = [
            "disk13s1": info(device: "disk13s1", parent: "disk13"),
            "disk13": info(
                device: "disk13",
                whole: true,
                internalDisk: false,
                virtualOrPhysical: "Virtual"
            )
        ]

        let resolution = resolve(records: records, requests: [
            .init(volumeID: "host", bsdName: "disk13s1")
        ])

        #expect(resolution.targetsByVolumeID.isEmpty)
        #expect(resolution.unresolvedVolumeIDs == ["host"])
    }

    @Test func parsesStructuredDiskutilInfo() throws {
        let output = try plist([
            "DeviceIdentifier": "disk13s1",
            "ParentWholeDisk": "disk13",
            "APFSPhysicalStores": [
                ["APFSPhysicalStore": "disk12s2"]
            ],
            "WholeDisk": false,
            "Internal": false
        ])

        let record = try #require(
            PhysicalEjectTargetResolver.parseInfo(terminationStatus: 0, output: output)
        )

        #expect(record.deviceIdentifier == "disk13s1")
        #expect(record.physicalStoreBSDNames == ["disk12s2"])
        #expect(record.parentWholeDisk == "disk13")
    }

    @Test func rejectsFailedOrMalformedDiskutilInfo() throws {
        let validOutput = try plist(["DeviceIdentifier": "disk12"])

        #expect(PhysicalEjectTargetResolver.parseInfo(terminationStatus: 1, output: validOutput) == nil)
        #expect(
            PhysicalEjectTargetResolver.parseInfo(
                terminationStatus: 0,
                output: Data("invalid".utf8)
            ) == nil
        )
    }

    private func resolve(
        records: [String: PhysicalEjectTargetResolver.DiskInfo],
        requests: [PhysicalEjectTargetResolver.Request]
    ) -> PhysicalEjectTargetResolver.Resolution {
        PhysicalEjectTargetResolver.resolve(requests: requests) { records[$0] }
    }

    private func info(
        device: String,
        parent: String? = nil,
        physicalStores: [String] = [],
        whole: Bool = false,
        internalDisk: Bool = true,
        virtualOrPhysical: String? = nil
    ) -> PhysicalEjectTargetResolver.DiskInfo {
        .init(
            deviceIdentifier: device,
            parentWholeDisk: parent,
            physicalStoreBSDNames: physicalStores,
            isWholeDisk: whole,
            isInternal: internalDisk,
            virtualOrPhysical: virtualOrPhysical
        )
    }

    private func plist(_ dictionary: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(
            fromPropertyList: dictionary,
            format: .xml,
            options: 0
        )
    }
}

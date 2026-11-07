//
//  DiskArbitrationVolumeOperatorTests.swift
//  EjectifyTests
//
//  Created by Codex on 02/09/2026.
//

import Foundation
import IOKit
import Testing

struct DiskArbitrationVolumeOperatorTests {

    @Test func parentLookupDistinguishesAConfirmedRootFromAnInvalidEntry() throws {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        try #require(root != IO_OBJECT_NULL)
        defer { IOObjectRelease(root) }

        #expect(DiskArbitrationVolumeOperator.nearestParentMediaBSDName(of: root) == .endOfTree)
        #expect(DiskArbitrationVolumeOperator.nearestParentMediaBSDName(of: IO_OBJECT_NULL) == .failed)
    }

    @Test func regularDiskUnmountsMountedPartitionsBeforeEjectingTheWholeDisk() throws {
        let plan = try #require(DiskArbitrationVolumeOperator.ejectPlan(
            nodes: [
                node("disk6", whole: true),
                node("disk6s1", parent: "disk6"),
                node("disk6s2", parent: "disk6", mounted: true)
            ],
            targetBSDName: "disk6s2"
        ))

        #expect(plan.outerDiskBSDName == "disk6")
        #expect(plan.mountedVolumeBSDNames == ["disk6s2"])
    }

    @Test func APFSContainerResolvesToItsOuterPhysicalDisk() throws {
        let plan = try #require(DiskArbitrationVolumeOperator.ejectPlan(
            nodes: [
                node("disk6", whole: true),
                node("disk6s1", parent: "disk6"),
                node("disk6s2", parent: "disk6"),
                node("disk7", parent: "disk6s2", whole: true),
                node("disk7s1", parent: "disk7", mounted: true),
                node("disk7s2", parent: "disk7", mounted: true)
            ],
            targetBSDName: "disk7s1"
        ))

        #expect(plan.outerDiskBSDName == "disk6")
        #expect(plan.mountedVolumeBSDNames == ["disk7s1", "disk7s2"])
    }

    @Test func siblingContainersShareOnePhysicalEjectPlan() throws {
        let plan = try #require(DiskArbitrationVolumeOperator.ejectPlan(
            nodes: [
                node("disk6", whole: true),
                node("disk6s2", parent: "disk6"),
                node("disk6s3", parent: "disk6"),
                node("disk7", parent: "disk6s2", whole: true),
                node("disk7s1", parent: "disk7", mounted: true),
                node("disk8", parent: "disk6s3", whole: true),
                node("disk8s1", parent: "disk8", mounted: true)
            ],
            targetBSDName: "disk7s1"
        ))

        #expect(plan.outerDiskBSDName == "disk6")
        #expect(plan.mountedVolumeBSDNames == ["disk7s1", "disk8s1"])
    }

    @Test func incompleteTopologyIsRejectedBeforeDirectMutation() {
        let plan = DiskArbitrationVolumeOperator.ejectPlan(
            nodes: [
                node("disk7", parent: "disk6s2", whole: true),
                node("disk7s1", parent: "disk7", mounted: true)
            ],
            targetBSDName: "disk7s1"
        )

        #expect(plan == nil)
    }

    @Test(arguments: [false, true])
    func unresolvedOtherBranchIsRejectedBeforeDirectMutation(cyclic: Bool) {
        let plan = DiskArbitrationVolumeOperator.ejectPlan(
            nodes: [
                node("disk6", whole: true),
                node("disk6s1", parent: "disk6", mounted: true),
                node("disk7s1", parent: cyclic ? "disk7s1" : "disk7", mounted: true)
            ],
            targetBSDName: "disk6s1"
        )

        #expect(plan == nil)
    }

    @Test func completeUnrelatedDiskDoesNotJoinTheEjectPlan() throws {
        let plan = try #require(DiskArbitrationVolumeOperator.ejectPlan(
            nodes: [
                node("disk6", whole: true),
                node("disk6s1", parent: "disk6", mounted: true),
                node("disk7", whole: true),
                node("disk7s1", parent: "disk7", mounted: true)
            ],
            targetBSDName: "disk6s1"
        ))

        #expect(plan.mountedVolumeBSDNames == ["disk6s1"])
    }

    @Test func invalidMountStateTargetRemainsUnknown() {
        #expect(DiskArbitrationVolumeOperator.mountedState(identityUUID: nil, bsdName: "invalid") == nil)
    }

    @Test func unknownMountStateIsRejectedBeforeDirectMutation() {
        let plan = DiskArbitrationVolumeOperator.ejectPlan(
            nodes: [
                node("disk6", whole: true),
                node("disk6s2", parent: "disk6", mountStateKnown: false)
            ],
            targetBSDName: "disk6s2"
        )

        #expect(plan == nil)
    }

    @Test func duplicateMediaIdentityIsRejectedInsteadOfBuildingAnAmbiguousGraph() {
        let plan = DiskArbitrationVolumeOperator.ejectPlan(
            nodes: [
                node("disk6", whole: true),
                node("disk6", whole: true)
            ],
            targetBSDName: "disk6"
        )

        #expect(plan == nil)
    }

    @Test func unmountsRunTogetherAndAllFinishBeforeEjectionBegins() async {
        let plan = DiskArbitrationVolumeOperator.EjectPlan(
            outerDiskBSDName: "disk6",
            mountedVolumeBSDNames: ["disk7s1", "disk7s2"]
        )
        let probe = BlockingOperationProbe(blockedNames: ["unmount:disk7s1", "unmount:disk7s2"])
        let execution = Task.detached {
            DiskArbitrationVolumeOperator.executeEjectPlan(
                plan,
                unmount: { bsdName in
                    probe.perform("unmount:\(bsdName)")
                    return successfulResult()
                },
                eject: {
                    probe.perform("eject:disk6")
                    return successfulResult()
                }
            )
        }

        #expect(probe.waitForBlockedStarts(count: 2))
        #expect(probe.events.contains(where: { $0.hasPrefix("start:eject") }) == false)
        probe.releaseBlockedOperations(count: 2)
        let result = await execution.value

        #expect(result.success)
        let events = probe.events
        let lastUnmountEnd = events.lastIndex(where: { $0.hasPrefix("end:unmount") })
        let firstEjectStart = events.firstIndex(where: { $0.hasPrefix("start:eject") })
        #expect(lastUnmountEnd.map { end in firstEjectStart.map { end < $0 } ?? false } == true)
    }

    @Test func failedUnmountPreventsPhysicalEjectFromStarting() {
        let plan = DiskArbitrationVolumeOperator.EjectPlan(
            outerDiskBSDName: "disk6",
            mountedVolumeBSDNames: ["disk6s2"]
        )
        let probe = BlockingOperationProbe(blockedNames: [])

        let result = DiskArbitrationVolumeOperator.executeEjectPlan(
            plan,
            unmount: { _ in failedResult() },
            eject: {
                probe.perform("eject:disk6")
                return successfulResult()
            }
        )

        #expect(result.outcome == .failed)
        #expect(probe.events.isEmpty)
    }

    private func node(
        _ bsdName: String,
        parent: String? = nil,
        whole: Bool = false,
        mounted: Bool = false,
        mountStateKnown: Bool = true
    ) -> DiskArbitrationVolumeOperator.MediaNode {
        DiskArbitrationVolumeOperator.MediaNode(
            bsdName: bsdName,
            parentBSDName: parent,
            isWhole: whole,
            isMounted: mounted,
            isMountStateKnown: mountStateKnown
        )
    }

}

private final class BlockingOperationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let started = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    private let blockedNames: Set<String>
    private var eventsStorage: [String] = []

    init(blockedNames: Set<String>) {
        self.blockedNames = blockedNames
    }

    var events: [String] {
        lock.withLock { eventsStorage }
    }

    func perform(_ name: String) {
        lock.withLock { eventsStorage.append("start:\(name)") }
        if blockedNames.contains(name) {
            started.signal()
            _ = release.wait(timeout: .now() + 5)
        }
        lock.withLock { eventsStorage.append("end:\(name)") }
    }

    func waitForBlockedStarts(count: Int) -> Bool {
        (0..<count).allSatisfy { _ in started.wait(timeout: .now() + 5) == .success }
    }

    func releaseBlockedOperations(count: Int) {
        for _ in 0..<count {
            release.signal()
        }
    }
}

private func successfulResult() -> DiskArbitrationVolumeOperator.OperationResult {
    DiskArbitrationVolumeOperator.OperationResult(
        outcome: .succeeded,
        status: nil,
        durationMilliseconds: 0
    )
}

private func failedResult() -> DiskArbitrationVolumeOperator.OperationResult {
    DiskArbitrationVolumeOperator.OperationResult(
        outcome: .failed,
        status: nil,
        durationMilliseconds: 0
    )
}

//
//  VolumeOperationBatchSchedulerTests.swift
//  EjectifyTests
//
//  Created by Codex on 14/08/2026.
//

import Testing

@MainActor
struct VolumeOperationBatchSchedulerTests {

    @Test func imageDelaysOnlyItsHost() async {
        let harness = OperationHarness()
        let task = startBatch(
            targetIDs: ["image", "host", "unrelated"],
            prerequisitesByTarget: ["host": ["image"]],
            harness: harness
        )

        await Task.yield()
        #expect(Set(harness.startedTargetIDs) == ["image", "unrelated"])

        harness.complete("unrelated", success: true)
        harness.complete("image", success: true)
        #expect(harness.startedTargetIDs.last == "host")

        harness.complete("host", success: true)
        #expect(await task.value == .init(requestedCount: 3, succeededCount: 3))
    }

    @Test func hostWaitsForMultipleConcurrentImages() async {
        let harness = OperationHarness()
        let task = startBatch(
            targetIDs: ["image-a", "image-b", "host"],
            prerequisitesByTarget: ["host": ["image-a", "image-b"]],
            harness: harness
        )

        await Task.yield()
        #expect(Set(harness.startedTargetIDs) == ["image-a", "image-b"])

        harness.complete("image-a", success: true)
        #expect(harness.startedTargetIDs.contains("host") == false)

        harness.complete("image-b", success: true)
        #expect(harness.startedTargetIDs.contains("host"))

        harness.complete("host", success: true)
        #expect(await task.value.succeededCount == 3)
    }

    @Test func failedImageStillReleasesHost() async {
        let harness = OperationHarness()
        var releasedCounts: (succeeded: Int, total: Int)?
        let task = startBatch(
            targetIDs: ["image", "host"],
            prerequisitesByTarget: ["host": ["image"]],
            harness: harness,
            dependenciesDidResolve: { _, succeeded, total in
                releasedCounts = (succeeded, total)
            }
        )

        await Task.yield()
        harness.complete("image", success: false)

        #expect(harness.startedTargetIDs.contains("host"))
        #expect(releasedCounts?.succeeded == 0)
        #expect(releasedCounts?.total == 1)

        harness.complete("host", success: true)
        #expect(await task.value == .init(requestedCount: 2, succeededCount: 1))
    }

    @Test func nestedDependenciesRunInOrder() async {
        let harness = OperationHarness()
        let task = startBatch(
            targetIDs: ["inner", "outer", "physical"],
            prerequisitesByTarget: [
                "outer": ["inner"],
                "physical": ["outer"]
            ],
            harness: harness
        )

        await Task.yield()
        #expect(harness.startedTargetIDs == ["inner"])

        harness.complete("inner", success: true)
        #expect(harness.startedTargetIDs == ["inner", "outer"])

        harness.complete("outer", success: true)
        #expect(harness.startedTargetIDs == ["inner", "outer", "physical"])

        harness.complete("physical", success: true)
        #expect(await task.value.succeededCount == 3)
    }

    @Test func invalidGraphFallsBackToConcurrentOperations() async {
        let harness = OperationHarness()
        var usedFallback = false
        let task = startBatch(
            targetIDs: ["a", "b"],
            prerequisitesByTarget: ["a": ["b"], "b": ["a"]],
            harness: harness,
            invalidPlanFallback: {
                usedFallback = true
            }
        )

        await Task.yield()
        #expect(usedFallback)
        #expect(Set(harness.startedTargetIDs) == ["a", "b"])

        harness.complete("a", success: true)
        harness.complete("b", success: true)
        #expect(await task.value.succeededCount == 2)
    }

    @Test func emptyDependencyPlanStartsAllTargetsOnce() async {
        let harness = OperationHarness()
        let task = startBatch(
            targetIDs: ["a", "a", "b"],
            prerequisitesByTarget: [:],
            harness: harness
        )

        await Task.yield()
        #expect(harness.startedTargetIDs == ["a", "b"])

        harness.complete("a", success: true)
        harness.complete("b", success: true)
        #expect(await task.value == .init(requestedCount: 2, succeededCount: 2))
    }

    private func startBatch(
        targetIDs: [String],
        prerequisitesByTarget: [String: Set<String>],
        harness: OperationHarness,
        dependenciesDidResolve: @escaping @MainActor @Sendable (String, Int, Int) -> Void = { _, _, _ in },
        invalidPlanFallback: @escaping @MainActor @Sendable () -> Void = {}
    ) -> Task<VolumeOperationBatchScheduler.Result, Never> {
        Task { @MainActor in
            await VolumeOperationBatchScheduler.perform(
                targetIDs: targetIDs,
                prerequisitesByTarget: prerequisitesByTarget,
                operation: harness.start,
                dependenciesDidResolve: dependenciesDidResolve,
                invalidPlanFallback: invalidPlanFallback
            )
        }
    }

    @MainActor
    private final class OperationHarness {
        private(set) var startedTargetIDs: [String] = []
        private var completions: [String: @MainActor (Bool) -> Void] = [:]

        func start(
            targetID: String,
            completion: @escaping @MainActor (Bool) -> Void
        ) {
            startedTargetIDs.append(targetID)
            completions[targetID] = completion
        }

        func complete(_ targetID: String, success: Bool) {
            let completion = completions.removeValue(forKey: targetID)
            completion?(success)
        }
    }
}

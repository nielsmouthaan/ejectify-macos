//
//  VolumeOperationBatchScheduler.swift
//  Ejectify
//
//  Created by Codex on 14/08/2026.
//

import Foundation

/// Runs callback-based volume operations as soon as their selected prerequisites have completed.
@MainActor
enum VolumeOperationBatchScheduler {

    /// Summarizes the completed operations in one batch.
    struct Result: Equatable, Sendable {
        let requestedCount: Int
        let succeededCount: Int
    }

    /// Runs every target once, releasing dependent targets immediately after their prerequisites finish.
    static func perform(
        targetIDs: [String],
        prerequisitesByTarget: [String: Set<String>],
        operation: @escaping @MainActor (String, @escaping @MainActor (Bool) -> Void) -> Void,
        dependenciesDidResolve: @escaping @MainActor (String, Int, Int) -> Void = { _, _, _ in },
        invalidPlanFallback: @escaping @MainActor () -> Void = {}
    ) async -> Result {
        var seenTargetIDs: Set<String> = []
        let uniqueTargetIDs = targetIDs.filter { seenTargetIDs.insert($0).inserted }

        guard !uniqueTargetIDs.isEmpty else {
            return Result(requestedCount: 0, succeededCount: 0)
        }

        let dependencies: [String: Set<String>]
        if isValidPlan(targetIDs: uniqueTargetIDs, prerequisitesByTarget: prerequisitesByTarget) {
            dependencies = prerequisitesByTarget.filter { !$0.value.isEmpty }
        } else {
            dependencies = [:]
            invalidPlanFallback()
        }

        return await withCheckedContinuation { continuation in
            let targetIDSet = Set(uniqueTargetIDs)
            var startedTargetIDs: Set<String> = []
            var resultsByTargetID: [String: Bool] = [:]
            var dependentsByPrerequisite: [String: Set<String>] = [:]
            var remainingPrerequisitesByTarget = dependencies
            var didResume = false

            for (targetID, prerequisites) in dependencies {
                for prerequisite in prerequisites {
                    dependentsByPrerequisite[prerequisite, default: []].insert(targetID)
                }
            }

            @MainActor func completeIfNeeded() {
                guard !didResume, resultsByTargetID.count == uniqueTargetIDs.count else {
                    return
                }

                didResume = true
                continuation.resume(
                    returning: Result(
                        requestedCount: uniqueTargetIDs.count,
                        succeededCount: resultsByTargetID.values.count(where: { $0 })
                    )
                )
            }

            @MainActor func startTarget(_ targetID: String) {
                guard targetIDSet.contains(targetID), startedTargetIDs.insert(targetID).inserted else {
                    return
                }

                operation(targetID) { success in
                    guard resultsByTargetID[targetID] == nil else {
                        return
                    }

                    resultsByTargetID[targetID] = success

                    for dependentTargetID in dependentsByPrerequisite[targetID] ?? [] {
                        remainingPrerequisitesByTarget[dependentTargetID]?.remove(targetID)
                        guard remainingPrerequisitesByTarget[dependentTargetID]?.isEmpty == true else {
                            continue
                        }

                        let prerequisites = dependencies[dependentTargetID] ?? []
                        let succeededCount = prerequisites.count(where: { resultsByTargetID[$0] == true })
                        dependenciesDidResolve(dependentTargetID, succeededCount, prerequisites.count)
                        startTarget(dependentTargetID)
                    }

                    completeIfNeeded()
                }
            }

            for targetID in uniqueTargetIDs where dependencies[targetID]?.isEmpty != false {
                startTarget(targetID)
            }

            completeIfNeeded()
        }
    }

    /// Returns whether every dependency is internal to the batch and the graph is acyclic.
    static func isValidPlan(
        targetIDs: [String],
        prerequisitesByTarget: [String: Set<String>]
    ) -> Bool {
        let targetIDSet = Set(targetIDs)
        guard targetIDSet.count == targetIDs.count else {
            return false
        }

        for (targetID, prerequisites) in prerequisitesByTarget {
            guard targetIDSet.contains(targetID),
                  !prerequisites.contains(targetID),
                  prerequisites.isSubset(of: targetIDSet) else {
                return false
            }
        }

        var remainingPrerequisiteCount = Dictionary(
            uniqueKeysWithValues: targetIDs.map { ($0, prerequisitesByTarget[$0]?.count ?? 0) }
        )
        var dependentsByPrerequisite: [String: Set<String>] = [:]

        for (targetID, prerequisites) in prerequisitesByTarget {
            for prerequisite in prerequisites {
                dependentsByPrerequisite[prerequisite, default: []].insert(targetID)
            }
        }

        var readyTargetIDs = targetIDs.filter { remainingPrerequisiteCount[$0] == 0 }
        var processedCount = 0

        while let targetID = readyTargetIDs.popLast() {
            processedCount += 1
            for dependentTargetID in dependentsByPrerequisite[targetID] ?? [] {
                remainingPrerequisiteCount[dependentTargetID, default: 0] -= 1
                if remainingPrerequisiteCount[dependentTargetID] == 0 {
                    readyTargetIDs.append(dependentTargetID)
                }
            }
        }

        return processedCount == targetIDs.count
    }
}

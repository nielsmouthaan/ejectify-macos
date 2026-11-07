//
//  DiskArbitrationVolumeOperator.swift
//  Ejectify
//
//  Created by Niels Mouthaan on 25/02/2026.
//

import Foundation
@preconcurrency import DiskArbitration
import IOKit
import IOKit.storage

/// Performs low-latency mount, unmount, and topology-aware eject operations through Disk Arbitration.
enum DiskArbitrationVolumeOperator {

    /// Supported volume mutations.
    enum Operation: Equatable, Sendable {
        case mount
        case unmount(force: Bool)
        case eject(force: Bool)

        /// Stable operation name used in diagnostics.
        var operationName: String {
            switch self {
            case .mount:
                "mount"
            case .unmount:
                "unmount"
            case .eject:
                "eject"
            }
        }

        /// Whether this operation permits forced unmounting.
        var isForced: Bool {
            switch self {
            case .mount:
                false
            case .unmount(let force), .eject(let force):
                force
            }
        }
    }

    /// Semantic result of a volume mutation.
    enum Outcome: String, Equatable, Sendable {
        case succeeded
        case failed
        case timedOut
        case targetUnavailable
        case targetAmbiguous
        case invalidTarget
    }

    /// Structured result containing only privacy-safe operation metadata.
    struct OperationResult: Equatable, Sendable {
        let outcome: Outcome
        let status: DAReturn?
        let durationMilliseconds: Int

        /// Whether the requested semantic state was reached.
        var success: Bool {
            outcome == .succeeded
        }

        /// Whether the request exceeded its Disk Arbitration or process deadline.
        var timedOut: Bool {
            outcome == .timedOut
        }
    }

    /// One IOMedia object and the nearest IOMedia parent used to build an eject graph.
    struct MediaNode: Equatable, Sendable {
        let bsdName: String
        let parentBSDName: String?
        let isWhole: Bool
        let isMounted: Bool
        let isMountStateKnown: Bool

        init(
            bsdName: String,
            parentBSDName: String?,
            isWhole: Bool,
            isMounted: Bool,
            isMountStateKnown: Bool = true
        ) {
            self.bsdName = bsdName
            self.parentBSDName = parentBSDName
            self.isWhole = isWhole
            self.isMounted = isMounted
            self.isMountStateKnown = isMountStateKnown
        }
    }

    /// Direct Disk Arbitration work required to eject one complete physical device tree.
    struct EjectPlan: Equatable, Sendable {
        let outerDiskBSDName: String
        let mountedVolumeBSDNames: [String]
    }

    /// Distinguishes a discovered parent from a confirmed root or incomplete registry traversal.
    enum ParentMediaLookup: Equatable {
        case found(String)
        case endOfTree
        case failed
    }

    /// Holds callback completion state for one asynchronous Disk Arbitration request.
    private final class CallbackState: @unchecked Sendable {
        let semaphore = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var resultStorage: OperationResult?

        var result: OperationResult? {
            lock.withLock { resultStorage }
        }

        func complete(with result: OperationResult) {
            lock.withLock { resultStorage = result }
            semaphore.signal()
        }
    }

    /// Protects concurrent operation results from cross-queue mutation.
    private final class LockedResults: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String: OperationResult] = [:]

        var value: [String: OperationResult] {
            lock.withLock { storage }
        }

        func set(_ result: OperationResult, for bsdName: String) {
            lock.withLock { storage[bsdName] = result }
        }
    }

    /// Coalesces simultaneous eject requests for volumes that belong to the same physical device.
    private final class EjectCoordinator: @unchecked Sendable {

        /// Shared state for one in-flight eject workflow.
        private final class Entry {
            let group = DispatchGroup()
            var result: OperationResult?

            init() {
                group.enter()
            }
        }

        private let lock = NSLock()
        private var entries: [String: Entry] = [:]

        func perform(key: String, operation: () -> OperationResult) -> OperationResult {
            let entryAndOwnership = lock.withLock { () -> (Entry, Bool) in
                if let entry = entries[key] {
                    return (entry, false)
                }
                let entry = Entry()
                entries[key] = entry
                return (entry, true)
            }

            let entry = entryAndOwnership.0
            guard entryAndOwnership.1 else {
                entry.group.wait()
                return entry.result ?? Self.missingResult()
            }

            let result = operation()
            lock.withLock {
                entry.result = result
                entries.removeValue(forKey: key)
            }
            entry.group.leave()
            return result
        }

        private static func missingResult() -> OperationResult {
            OperationResult(
                outcome: .failed,
                status: nil,
                durationMilliseconds: 0
            )
        }
    }

    /// Callback signature shared by Disk Arbitration mutations.
    private typealias DiskOperationCallback = @convention(c) (DADisk, DADissenter?, UnsafeMutableRawPointer?) -> Void

    /// Completes a pending request with the Disk Arbitration dissenter status.
    private static let diskOperationCallback: DiskOperationCallback = { _, dissenter, context in
        guard let context else {
            return
        }
        let state = Unmanaged<CallbackState>.fromOpaque(context).takeRetainedValue()
        let status = dissenter.map(DADissenterGetStatus)
        state.complete(with: OperationResult(
            outcome: status == nil ? .succeeded : .failed,
            status: status,
            durationMilliseconds: 0
        ))
    }

    /// Shared callback queue used by the process-local Disk Arbitration session.
    private static let callbackQueue = DispatchQueue(
        label: "nl.nielsmouthaan.Ejectify.DiskArbitrationVolumeOperator.Callbacks",
        qos: .userInitiated
    )

    /// Concurrent workers used to submit independent requests without delaying later disks or volumes.
    private static let requestQueue = DispatchQueue(
        label: "nl.nielsmouthaan.Ejectify.DiskArbitrationVolumeOperator.Requests",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Shared Disk Arbitration session for one app or helper process.
    nonisolated(unsafe) private static let diskArbitrationSession = DiskutilOperator.DiskArbitrationSessionFactory.makeSession(dispatchQueue: callbackQueue)

    /// Coordinates duplicate eject requests within one app or helper process.
    private static let ejectCoordinator = EjectCoordinator()

    /// Deadline for unmount and eject callbacks.
    static let requestTimeout: TimeInterval = 15

    /// Executes one validated mount, unmount, or eject operation.
    static func perform(
        identityUUID: UUID?,
        bsdName: String,
        operation: Operation,
        timeout: TimeInterval = requestTimeout,
        completion: @escaping @Sendable (OperationResult) -> Void
    ) {
        let startedAt = ContinuousClock.now
        let resolution = DiskutilOperator.resolveTarget(identityUUID: identityUUID, bsdName: bsdName)
        guard case .resolved(let liveBSDName) = resolution else {
            completion(result(for: resolution, startedAt: startedAt))
            return
        }
        guard let session = diskArbitrationSession else {
            completion(result(outcome: .targetUnavailable, startedAt: startedAt))
            return
        }

        let result: OperationResult
        switch operation {
        case .mount:
            performMount(bsdName: liveBSDName, session: session) { result in
                completion(result.withDuration(elapsedMilliseconds(since: startedAt)))
            }
            return
        case .unmount(let force):
            result = performUnmount(bsdName: liveBSDName, force: force, session: session, timeout: timeout)
        case .eject(let force):
            result = performEject(bsdName: liveBSDName, force: force, session: session, timeout: timeout)
        }
        completion(result.withDuration(elapsedMilliseconds(since: startedAt)))
    }

    /// Builds deterministic Disk Arbitration work when the IOMedia tree proves a supported eject graph.
    static func ejectPlan(nodes: [MediaNode], targetBSDName: String) -> EjectPlan? {
        var nodesByName: [String: MediaNode] = [:]
        for node in nodes {
            guard nodesByName.updateValue(node, forKey: node.bsdName) == nil else {
                return nil
            }
        }
        guard nodesByName[targetBSDName] != nil,
              let targetChain = ancestorChain(from: targetBSDName, nodesByName: nodesByName) else {
            return nil
        }

        let wholeAncestors = targetChain.compactMap { name in
            nodesByName[name]?.isWhole == true ? name : nil
        }
        guard let outerDisk = wholeAncestors.last else {
            return nil
        }

        var relatedNodes: [MediaNode] = []
        for node in nodes {
            // An unresolved chain cannot prove that this medium is unrelated to the target disk.
            guard let chain = ancestorChain(from: node.bsdName, nodesByName: nodesByName) else {
                return nil
            }
            if chain.contains(outerDisk) {
                relatedNodes.append(node)
            }
        }
        guard relatedNodes.contains(where: { $0.bsdName == targetBSDName }) else {
            return nil
        }
        guard relatedNodes.allSatisfy(\.isMountStateKnown) else {
            return nil
        }

        let mountedVolumeBSDNames = relatedNodes.filter(\.isMounted).map(\.bsdName).sorted()
        return EjectPlan(
            outerDiskBSDName: outerDisk,
            mountedVolumeBSDNames: mountedVolumeBSDNames
        )
    }

    private final class MountReply: Sendable {
        let complete: @Sendable (OperationResult) -> Void

        init(_ complete: @escaping @Sendable (OperationResult) -> Void) {
            self.complete = complete
        }
    }

    /// Submits the mount without occupying a worker while Disk Arbitration processes it.
    private static func performMount(bsdName: String, session: DASession, completion: @escaping @Sendable (OperationResult) -> Void) {
        guard let disk = createDisk(session: session, bsdName: bsdName) else {
            completion(result(outcome: .targetUnavailable))
            return
        }
        if isMounted(disk) == true {
            completion(result(outcome: .succeeded))
            return
        }
        let context = Unmanaged.passRetained(MountReply(completion)).toOpaque()
        DADiskMount(disk, nil, DADiskMountOptions(kDADiskMountOptionDefault), { _, dissenter, context in
            guard let context else { return }
            let reply = Unmanaged<MountReply>.fromOpaque(context).takeRetainedValue()
            let status = dissenter.map(DADissenterGetStatus)
            reply.complete(OperationResult(outcome: status == nil ? .succeeded : .failed, status: status, durationMilliseconds: 0))
        }, context)
    }

    /// Unmounts one currently mounted volume.
    private static func performUnmount(bsdName: String, force: Bool, session: DASession, timeout: TimeInterval) -> OperationResult {
        guard let disk = createDisk(session: session, bsdName: bsdName) else {
            return result(outcome: .targetUnavailable)
        }
        if isMounted(disk) == false {
            return result(outcome: .succeeded)
        }
        let option = force ? kDADiskUnmountOptionForce : kDADiskUnmountOptionDefault
        let result = performRequest(timeout: timeout) { callback, context in
            DADiskUnmount(disk, DADiskUnmountOptions(option), callback, context)
        }
        if result.status == Int32(kDAReturnNotMounted) {
            return Self.result(outcome: .succeeded)
        }
        return result
    }

    /// Executes one coalesced, topology-aware eject workflow.
    private static func performEject(bsdName: String, force: Bool, session: DASession, timeout: TimeInterval) -> OperationResult {
        guard let nodes = liveMediaNodes(session: session),
              let plan = ejectPlan(nodes: nodes, targetBSDName: bsdName) else {
            return result(outcome: .failed, status: DAReturn(kDAReturnUnsupported))
        }
        return ejectCoordinator.perform(key: plan.outerDiskBSDName) {
            performDirectEject(plan: plan, force: force, session: session, timeout: timeout)
        }
    }

    /// Unmounts every mounted dependent concurrently, then ejects the physical disk once.
    private static func performDirectEject(plan: EjectPlan, force: Bool, session: DASession, timeout: TimeInterval) -> OperationResult {
        executeEjectPlan(
            plan,
            unmount: { bsdName in
                performUnmount(bsdName: bsdName, force: force, session: session, timeout: timeout)
            },
            eject: {
                guard let disk = createDisk(session: session, bsdName: plan.outerDiskBSDName) else {
                    return result(outcome: .targetUnavailable)
                }
                return performRequest(timeout: timeout) { callback, context in
                    DADiskEject(disk, DADiskEjectOptions(kDADiskEjectOptionDefault), callback, context)
                }
            }
        )
    }

    /// Executes independent unmounts together and waits for all of them before ejection.
    static func executeEjectPlan(
        _ plan: EjectPlan,
        unmount: @escaping @Sendable (String) -> OperationResult,
        eject: @escaping @Sendable () -> OperationResult
    ) -> OperationResult {
        let unmountResults = performConcurrently(plan.mountedVolumeBSDNames, operation: unmount)
        if let failure = firstFailure(in: unmountResults) {
            return failure
        }

        return eject()
    }

    /// Starts independent operations together and waits for all results.
    private static func performConcurrently(
        _ bsdNames: [String],
        operation: @escaping @Sendable (String) -> OperationResult
    ) -> [String: OperationResult] {
        guard bsdNames.isEmpty == false else {
            return [:]
        }
        let group = DispatchGroup()
        let results = LockedResults()

        for bsdName in bsdNames {
            group.enter()
            requestQueue.async {
                let result = operation(bsdName)
                results.set(result, for: bsdName)
                group.leave()
            }
        }
        group.wait()
        return results.value
    }

    /// Returns the first deterministic failure from a concurrent batch.
    private static func firstFailure(in results: [String: OperationResult]) -> OperationResult? {
        results.keys.sorted().compactMap { results[$0] }.first(where: { $0.success == false })
    }

    /// Starts one Disk Arbitration request and waits for its callback or timeout.
    private static func performRequest(
        timeout: TimeInterval,
        request: (DiskOperationCallback, UnsafeMutableRawPointer) -> Void
    ) -> OperationResult {
        let state = CallbackState()
        let context = Unmanaged.passRetained(state).toOpaque()
        request(diskOperationCallback, context)

        guard state.semaphore.wait(timeout: .now() + timeout) == .success else {
            return result(outcome: .timedOut)
        }
        return state.result ?? result(outcome: .failed)
    }

    /// Reads the live IOMedia tree and current Disk Arbitration mount state.
    private static func liveMediaNodes(session: DASession) -> [MediaNode]? {
        guard let matching = IOServiceMatching(kIOMediaClass) else {
            return nil
        }
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var nodes: [MediaNode] = []
        while true {
            let media = IOIteratorNext(iterator)
            guard media != IO_OBJECT_NULL else {
                guard IOIteratorIsValid(iterator) != 0 else {
                    return nil
                }
                break
            }
            defer { IOObjectRelease(media) }

            guard let bsdName = stringProperty(kIOBSDNameKey, from: media) else {
                continue
            }
            let disk = createDisk(session: session, bsdName: bsdName)
            let description = disk.flatMap { DADiskCopyDescription($0) as? [NSString: Any] }
            let parentBSDName: String?
            switch nearestParentMediaBSDName(of: media) {
            case .found(let name):
                parentBSDName = name
            case .endOfTree:
                parentBSDName = nil
            case .failed:
                return nil
            }

            nodes.append(MediaNode(
                bsdName: bsdName,
                parentBSDName: parentBSDName,
                isWhole: (description?[kDADiskDescriptionMediaWholeKey as NSString] as? Bool) ?? boolProperty(kIOMediaWholeKey, from: media),
                isMounted: description?[kDADiskDescriptionVolumePathKey as NSString] != nil,
                isMountStateKnown: description != nil
            ))
        }
        return nodes
    }

    /// Finds the nearest parent IOMedia, accepting only a valid exhausted iterator as the end of the tree.
    static func nearestParentMediaBSDName(of media: io_registry_entry_t) -> ParentMediaLookup {
        var cursor = media
        var ownsCursor = false
        defer {
            if ownsCursor {
                IOObjectRelease(cursor)
            }
        }

        while true {
            var iterator = io_iterator_t()
            guard IORegistryEntryGetParentIterator(cursor, kIOServicePlane, &iterator) == KERN_SUCCESS else {
                return .failed
            }
            defer { IOObjectRelease(iterator) }

            let parent = IOIteratorNext(iterator)
            guard parent != IO_OBJECT_NULL else {
                return IOIteratorIsValid(iterator) != 0 ? .endOfTree : .failed
            }
            if ownsCursor {
                IOObjectRelease(cursor)
            }
            cursor = parent
            ownsCursor = true

            guard IOIteratorIsValid(iterator) != 0 else {
                return .failed
            }
            if IOObjectConformsTo(cursor, kIOMediaClass) != 0 {
                guard let bsdName = stringProperty(kIOBSDNameKey, from: cursor) else {
                    return .failed
                }
                return .found(bsdName)
            }
        }
    }

    /// Reads a string I/O Registry property.
    private static func stringProperty(_ key: String, from service: io_registry_entry_t) -> String? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
    }

    /// Reads a Boolean I/O Registry property.
    private static func boolProperty(_ key: String, from service: io_registry_entry_t) -> Bool {
        (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool) ?? false
    }

    /// Returns the node and parent chain, rejecting missing parents and cycles.
    private static func ancestorChain(from bsdName: String, nodesByName: [String: MediaNode]) -> [String]? {
        var chain: [String] = []
        var visited: Set<String> = []
        var current: String? = bsdName

        while let name = current {
            guard visited.insert(name).inserted, let node = nodesByName[name] else {
                return nil
            }
            chain.append(name)
            current = node.parentBSDName
        }
        return chain
    }

    /// Creates a Disk Arbitration object for a validated BSD name.
    private static func createDisk(session: DASession, bsdName: String) -> DADisk? {
        bsdName.withCString { pointer in
            DADiskCreateFromBSDName(kCFAllocatorDefault, session, pointer)
        }
    }

    /// Revalidates the identity before checking whether a timed-out mount reached its target state.
    static func mountedState(identityUUID: UUID?, bsdName: String) -> Bool? {
        guard case .resolved(let name) = DiskutilOperator.resolveTarget(identityUUID: identityUUID, bsdName: bsdName),
              let session = diskArbitrationSession,
              let disk = createDisk(session: session, bsdName: name) else { return nil }
        return isMounted(disk)
    }

    /// Returns whether Disk Arbitration currently reports a mounted volume path.
    private static func isMounted(_ disk: DADisk) -> Bool? {
        guard let description = DADiskCopyDescription(disk) as? [NSString: Any] else {
            return nil
        }
        return description[kDADiskDescriptionVolumePathKey as NSString] != nil
    }

    /// Maps target resolution failures onto mutation outcomes.
    private static func result(for resolution: DiskutilOperator.TargetResolution, startedAt: ContinuousClock.Instant) -> OperationResult {
        let outcome: Outcome
        switch resolution {
        case .resolved:
            outcome = .succeeded
        case .unavailable:
            outcome = .targetUnavailable
        case .ambiguous:
            outcome = .targetAmbiguous
        case .invalid:
            outcome = .invalidTarget
        }
        return result(outcome: outcome, startedAt: startedAt)
    }

    /// Creates a direct Disk Arbitration result with optional elapsed time.
    private static func result(
        outcome: Outcome,
        status: DAReturn? = nil,
        startedAt: ContinuousClock.Instant? = nil
    ) -> OperationResult {
        OperationResult(
            outcome: outcome,
            status: status,
            durationMilliseconds: startedAt.map(elapsedMilliseconds) ?? 0
        )
    }

    /// Converts monotonic elapsed time to diagnostics-friendly milliseconds.
    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: .now)
        return Int(duration.components.seconds * 1_000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }
}

private extension DiskArbitrationVolumeOperator.OperationResult {

    /// Replaces the operation duration while preserving semantic result metadata.
    func withDuration(_ durationMilliseconds: Int) -> Self {
        Self(
            outcome: outcome,
            status: status,
            durationMilliseconds: durationMilliseconds
        )
    }
}

//
//  ActivityController.swift
//  Ejectify
//
//  Created by Niels Mouthaan on 24/11/2020.
//

import AppKit
@preconcurrency import DiskArbitration

/// Responds to sleep/lock/display events by unmounting or ejecting enabled volumes and remounting when applicable.
@MainActor
final class ActivityController {


    /// Volumes still pending wake-time reconciliation after an automatic unmount attempt.
    private var remountCandidates: [Volume] = []

    /// One detached image that should be attached again after its backing host becomes available.
    private struct DiskImageRestoreCandidate: Equatable, Sendable {
        let id: String
        let hostVolumeID: String
        let relativeBackingPath: String
        let isWritable: Bool
        let isEncrypted: Bool
        let mountedVolumeIDs: Set<String>
    }

    /// Disk image restore candidates kept only for the lifetime of this app process.
    private var diskImageRestoreCandidates: [String: DiskImageRestoreCandidate] = [:]

    /// Owns one automatic disk image restore task until that workflow has finished.
    private struct PendingDiskImageRestoreTask {
        let workflowID: UUID
        let task: Task<Void, Never>
    }

    /// Pending disk image restore tasks keyed by their original attachment BSD identifier.
    private var pendingDiskImageRestoreTasks: [String: PendingDiskImageRestoreTask] = [:]

    /// Readiness generation in which each image candidate most recently exhausted its restore work.
    private var diskImageRestoreAttemptGeneration: [String: Int] = [:]

    /// Increments whenever the machine becomes ready for a new automatic restoration pass.
    private var mountReadinessGeneration = 0

    /// Volume identifiers currently processing an unmount request.
    private var inFlightUnmounts: Set<String> = []

    /// Whole-disk BSD names currently processing an eject request.
    private var inFlightEjects: Set<String> = []

    /// Owns one automatic remount task until that exact workflow has finished.
    private struct PendingMountTask {
        let workflowID: UUID
        let task: Task<Void, Never>
    }

    /// Pending mount tasks keyed by volume identifier.
    private var pendingMountTasks: [String: PendingMountTask] = [:]

    /// Volume identifiers currently owned by an encrypted APFS unlock workflow.
    private var encryptedUnlocksInProgress: Set<String> = []

    /// Pending completion handlers for each in-flight unmount keyed by volume identifier.
    private var pendingUnmountCompletions: [String: [(Bool) -> Void]] = [:]

    /// Pending completion handlers for each in-flight eject keyed by whole-disk BSD name.
    private var pendingEjectCompletions: [String: [(Bool) -> Void]] = [:]

    /// Store used for encrypted APFS volume unlock passwords.
    private let encryptedVolumeCredentialStore = EncryptedVolumeCredentialStore.shared

    /// Probe used to confirm that an encrypted APFS volume is locked after a normal mount failure.
    private let encryptedVolumeLockStateProbe = APFSVolumeLockStateProbe.shared

    /// Unlocker used when an encrypted APFS volume remains locked after a normal mount failure.
    private let encryptedVolumeUnlocker = APFSEncryptedVolumeUnlocker.shared

    /// Prompt used to ask for encrypted volume passwords when needed.
    private let encryptedVolumePasswordPrompt = EncryptedVolumePasswordPrompt()

    /// Describes the final effect of encrypted APFS unlock handling on its remount candidate.
    private enum EncryptedVolumeUnlockOutcome {
        case succeeded
        case mountNormally
        case failed
        case deferred
    }

    /// Handles IOKit system sleep callbacks used to temporarily delay system sleep.
    private var systemSleepPowerObserver: SystemSleepPowerObserver?

    /// Pending system-sleep token currently held while disk-operation requests run.
    private var pendingSystemSleepToken: Int?

    /// Timeout task that enforces the maximum system sleep delay.
    private var pendingSystemSleepTimeoutTask: Task<Void, Never>?

    /// Disk-operation task started for the pending system sleep token.
    private var pendingSystemSleepDiskOperationTask: Task<Void, Never>?

    /// Tracks whether the machine is currently awake enough to permit remounting.
    private var systemAwake = true

    /// Tracks whether at least one display is awake and available.
    private var displayAwake = true

    /// Tracks whether the user session is active on the console.
    private var sessionActive = true

    /// Tracks whether the lock screen is currently active.
    private var screenLocked = false

    /// Tracks whether the screen saver is currently active.
    private var screensaverActive = false

    /// Returns whether the system is considered ready for one mount pass.
    private var isReadyToMount: Bool {
        systemAwake && displayAwake && sessionActive && !screenLocked && !screensaverActive
    }

    /// Maximum number of seconds sleep may be deferred while disk operations run.
    private static let maximumSystemSleepDelaySeconds = 10

    /// Hard cap for delaying system sleep while waiting for disk-operation completion.
    private static let maximumSystemSleepDelay: Duration = .seconds(maximumSystemSleepDelaySeconds)

    /// Distributed notification posted when the screen lock is engaged.
    private static let screenLockedNotificationName = Notification.Name("com.apple.screenIsLocked")

    /// Distributed notification posted when the screen lock is released.
    private static let screenUnlockedNotificationName = Notification.Name("com.apple.screenIsUnlocked")

    /// Distributed notification posted when the screen saver starts.
    private static let screensaverDidStartNotificationName = Notification.Name("com.apple.screensaver.didstart")

    /// Distributed notification posted when the screen saver stops.
    private static let screensaverDidStopNotificationName = Notification.Name("com.apple.screensaver.didstop")

    /// Initializes disk and power event observers.
    init() {
        startMonitoring()
    }

    /// Re-registers event observers to match the current `Preference.unmountWhen` setting.
    func startMonitoring() {
        // Clear existing observers to avoid duplicate callbacks after preference changes.
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default.removeObserver(self)
        stopSystemSleepPowerMonitoring(reason: "Monitoring reconfigured")
        registerUnmountTriggerObserver()
        registerMountReadinessObservers()
        registerRemountCandidateObservers()

        Log.powerEvents.log("Monitoring configured; trigger=\(Preference.unmountWhen.rawValue)")
    }

    /// Handles all currently enabled volumes using the configured automatic disk operation.
    @objc func unmountVolumes(notification: Notification) {
        Log.powerEvents.log("Disk operation trigger received; notification=\(notification.name.rawValue)")
        let mountedVolumes = Volume.mountedVolumes()
        let enabledVolumes = mountedVolumes.filter(\.enabled)

        guard !Preference.ejectInsteadOfUnmount else {
            clearRemountStateForEjectMode()
            Log.volumeOperations.log("Automatic eject batch started for \(enabledVolumes.count) enabled volume(s)")

            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }

                _ = await performDiskOperationBatch(
                    mountedVolumes: mountedVolumes,
                    volumes: enabledVolumes,
                    operationKind: .eject,
                    createImageRestoreCandidates: false
                )
            }
            return
        }

        mergeRemountCandidates(with: enabledVolumes, reason: "Unmount trigger received")

        Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            _ = await performDiskOperationBatch(
                mountedVolumes: mountedVolumes,
                volumes: enabledVolumes,
                operationKind: .unmount,
                createImageRestoreCandidates: true
            )
        }
    }

    /// Handles all currently enabled volumes using the configured user-initiated operation.
    func performManualVolumeOperation() {
        let mountedVolumes = Volume.mountedVolumes()
        let enabledVolumes = mountedVolumes.filter(\.enabled)

        guard !Preference.ejectInsteadOfUnmount else {
            clearRemountStateForEjectMode()
            Log.app.log("Manual eject-all triggered for \(enabledVolumes.count) enabled volume(s)")

            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }

                _ = await performDiskOperationBatch(
                    mountedVolumes: mountedVolumes,
                    volumes: enabledVolumes,
                    operationKind: .eject,
                    createImageRestoreCandidates: false
                )
            }
            return
        }

        Log.app.log("Manual unmount-all triggered: \(enabledVolumes.count) enabled volumes")
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            _ = await performDiskOperationBatch(
                mountedVolumes: mountedVolumes,
                volumes: enabledVolumes,
                operationKind: .unmount,
                createImageRestoreCandidates: false
            )
        }
    }

    /// Cancels pending mounts and clears remount candidates because ejected disks cannot be remounted automatically.
    func clearRemountStateForEjectMode() {
        let candidateCount = remountCandidates.count
        let imageCandidateCount = diskImageRestoreCandidates.count
        cancelAllPendingMountTasks(reason: "Eject mode enabled")
        cancelAllPendingDiskImageRestoreTasks(reason: "Eject mode enabled")
        remountCandidates.removeAll()
        diskImageRestoreCandidates.removeAll()
        diskImageRestoreAttemptGeneration.removeAll()

        guard candidateCount > 0 || imageCandidateCount > 0 else {
            return
        }

        Log.volumeOperations.log(
            "Remount candidates cleared because eject mode is enabled: volumeCount=\(candidateCount); imageCount=\(imageCandidateCount)"
        )
    }

    /// Registers only the selected unmount trigger while remounting remains readiness-based.
    private func registerUnmountTriggerObserver() {
        switch Preference.unmountWhen {
        case .systemStartsSleeping:
            if !startSystemSleepPowerMonitoring() {
                Log.powerEvents.warning("IOKit power monitoring unavailable; fallback=NSWorkspace.willSleepNotification")
                NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(unmountVolumes(notification:)), name: NSWorkspace.willSleepNotification, object: nil)
            }
        case .screensStartedSleeping:
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(unmountVolumes(notification:)), name: NSWorkspace.screensDidSleepNotification, object: nil)
        case .screenIsLocked:
            DistributedNotificationCenter.default.addObserver(self, selector: #selector(unmountVolumes(notification:)), name: Self.screenLockedNotificationName, object: nil)
        case .screensaverStarted:
            DistributedNotificationCenter.default.addObserver(self, selector: #selector(unmountVolumes(notification:)), name: Self.screensaverDidStartNotificationName, object: nil)
        }
    }

    /// Registers notifications that update the "ready-to-mount" state.
    private func registerMountReadinessObservers() {
        let workspaceReadinessNotifications: [Notification.Name] = [
            NSWorkspace.willSleepNotification,
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.sessionDidBecomeActiveNotification
        ]

        for name in workspaceReadinessNotifications {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(handleMountReadinessNotification(_:)), name: name, object: nil)
        }

        let distributedReadinessNotifications = [
            Self.screenLockedNotificationName,
            Self.screenUnlockedNotificationName,
            Self.screensaverDidStartNotificationName,
            Self.screensaverDidStopNotificationName
        ]
        for name in distributedReadinessNotifications {
            DistributedNotificationCenter.default.addObserver(self, selector: #selector(handleMountReadinessNotification(_:)), name: name, object: nil)
        }
    }

    /// Registers notifications that reconcile remount candidates when volumes reappear outside the app's own mount flow.
    private func registerRemountCandidateObservers() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleManagedVolumeDidMount(_:)),
            name: NSWorkspace.didMountNotification,
            object: nil
        )
    }

    /// Applies state updates and triggers one mount pass when readiness transitions to true.
    private func updateMountReadinessState(
        systemAwake: Bool? = nil,
        displayAwake: Bool? = nil,
        sessionActive: Bool? = nil,
        screenLocked: Bool? = nil,
        screensaverActive: Bool? = nil
    ) {
        let wasReadyToMount = isReadyToMount

        if let systemAwake {
            Log.powerEvents.info("System wake state changed; isAwake=\(systemAwake)")
            self.systemAwake = systemAwake
        }

        if let displayAwake {
            Log.powerEvents.info("Display wake state changed; isAwake=\(displayAwake)")
            self.displayAwake = displayAwake
        }

        if let sessionActive {
            Log.powerEvents.info("Session activity changed; isActive=\(sessionActive)")
            self.sessionActive = sessionActive
        }

        if let screenLocked {
            Log.powerEvents.info("Screen lock state changed; isLocked=\(screenLocked)")
            self.screenLocked = screenLocked
        }

        if let screensaverActive {
            Log.powerEvents.info("Screensaver state changed; isActive=\(screensaverActive)")
            self.screensaverActive = screensaverActive
        }

        let isNowReadyToMount = self.isReadyToMount

        guard wasReadyToMount != isNowReadyToMount else {
            return
        }

        if isNowReadyToMount {
            mountReadinessGeneration += 1
            Log.powerEvents.info("Mount readiness changed; isReady=true")
            triggerMountPass()
        } else {
            Log.powerEvents.info("Mount readiness changed; isReady=false")
            cancelAllPendingMountTasks(reason: "Mount readiness left ready state")
            cancelAllPendingDiskImageRestoreTasks(reason: "Mount readiness left ready state")
        }
    }

    /// Triggers one fire-and-forget mount pass for all remount candidates.
    private func triggerMountPass() {
        guard !Preference.ejectInsteadOfUnmount else {
            clearRemountStateForEjectMode()
            Log.volumeOperations.info("Mount pass skipped because eject mode is enabled")
            return
        }

        guard !self.remountCandidates.isEmpty || !self.diskImageRestoreCandidates.isEmpty else {
            Log.volumeOperations.info("Mount pass skipped: no remount candidates")
            return
        }

        Log.volumeOperations.log(
            "Mount pass triggered: volumeCount=\(self.remountCandidates.count); imageCount=\(self.diskImageRestoreCandidates.count)"
        )
        for volume in self.remountCandidates {
            scheduleMountTask(for: volume)
        }
        reconcileDiskImageRestoreCandidates()
    }

    /// Merges new automatic unmounts into the pending remount set while preserving older pending entries.
    private func mergeRemountCandidates(with volumes: [Volume], reason: String) {
        let existingCount = remountCandidates.count

        guard !volumes.isEmpty else {
            if existingCount > 0 {
                Log.volumeOperations.info("Preserving \(existingCount) pending remount candidate(s): \(reason)")
            }
            return
        }

        var mergedCandidates = remountCandidates
        var addedCount = 0
        var refreshedCount = 0

        for volume in volumes {
            if let index = mergedCandidates.firstIndex(where: { $0.id == volume.id }) {
                mergedCandidates[index] = volume
                refreshedCount += 1
            } else {
                mergedCandidates.append(volume)
                addedCount += 1
            }
        }

        remountCandidates = mergedCandidates

        if existingCount > 0 {
            Log.volumeOperations.info(
                "Merged remount candidates: preserved \(existingCount), refreshed \(refreshedCount), added \(addedCount), total \(self.remountCandidates.count): \(reason)"
            )
        }
    }

    /// Returns whether the pending remount set still includes a volume ID.
    private func hasRemountCandidate(withID volumeID: String) -> Bool {
        remountCandidates.contains { $0.id == volumeID }
    }

    /// Removes a volume from the pending remount set.
    private func removeRemountCandidate(withID volumeID: String) {
        remountCandidates.removeAll { $0.id == volumeID }
    }

    /// Applies the shared candidate-retention policy after an automatic remount workflow event.
    @discardableResult
    private func applyRemountCandidateDisposition(
        after event: VolumeOperationOutcomePolicy.AutomaticRemountCandidateEvent,
        volumeID: String
    ) -> VolumeOperationOutcomePolicy.AutomaticRemountCandidateDisposition {
        let disposition = VolumeOperationOutcomePolicy.automaticRemountCandidateDisposition(after: event)
        if disposition == .remove {
            removeRemountCandidate(withID: volumeID)
        }

        return disposition
    }

    /// Applies readiness-state updates from workspace and distributed notifications.
    @objc private func handleMountReadinessNotification(_ notification: Notification) {
        switch notification.name {
        case NSWorkspace.willSleepNotification:
            updateMountReadinessState(systemAwake: false)
        case NSWorkspace.didWakeNotification:
            updateMountReadinessState(systemAwake: true)
        case NSWorkspace.screensDidSleepNotification:
            updateMountReadinessState(displayAwake: false)
        case NSWorkspace.screensDidWakeNotification:
            updateMountReadinessState(displayAwake: true)
        case NSWorkspace.sessionDidResignActiveNotification:
            updateMountReadinessState(sessionActive: false)
        case NSWorkspace.sessionDidBecomeActiveNotification:
            updateMountReadinessState(sessionActive: true)
        case Self.screenLockedNotificationName:
            updateMountReadinessState(screenLocked: true)
        case Self.screenUnlockedNotificationName:
            updateMountReadinessState(screenLocked: false)
        case Self.screensaverDidStartNotificationName:
            updateMountReadinessState(screensaverActive: true)
        case Self.screensaverDidStopNotificationName:
            updateMountReadinessState(screensaverActive: false)
        default:
            return
        }
    }

    /// Clears any pending automatic remount state when macOS reports the volume has already mounted.
    @objc private func handleManagedVolumeDidMount(_ notification: Notification) {
        guard let volumeURL = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL,
              let volume = Volume.fromURL(url: volumeURL) else {
            return
        }

        if hasRemountCandidate(withID: volume.id) {
            cancelPendingMountTask(for: volume.id)
            removeRemountCandidate(withID: volume.id)
            Log.volumeOperations.info("Remount candidate cleared after external mount notification for \(volume.logLabel)")
        }

        if isReadyToMount {
            reconcileDiskImageRestoreCandidates()
        }
    }

    /// Cancels a pending mount task while retaining ownership until the task exits.
    private func cancelPendingMountTask(for volumeID: String) {
        pendingMountTasks[volumeID]?.task.cancel()
    }

    /// Cancels all currently pending mount or retry tasks while they finish cooperatively.
    private func cancelAllPendingMountTasks(reason: String) {
        guard !pendingMountTasks.isEmpty else {
            return
        }

        Log.volumeOperations.info("Cancelling \(self.pendingMountTasks.count) pending mount task(s): \(reason)")
        for pendingTask in pendingMountTasks.values {
            pendingTask.task.cancel()
        }
    }

    /// Returns whether the calling task still owns a current and usable remount workflow.
    private func canContinueMountWorkflow(for volumeID: String, workflowID: UUID) -> Bool {
        VolumeOperationOutcomePolicy.shouldContinueAutomaticRemountWorkflow(
            taskCancelled: Task.isCancelled,
            workflowIsCurrent: pendingMountTasks[volumeID]?.workflowID == workflowID,
            candidateExists: hasRemountCandidate(withID: volumeID),
            isReadyToMount: isReadyToMount,
            ejectModeEnabled: Preference.ejectInsteadOfUnmount
        )
    }

    /// Returns whether the supplied workflow still owns the volume, regardless of readiness or cancellation.
    private func isCurrentMountWorkflow(for volumeID: String, workflowID: UUID) -> Bool {
        pendingMountTasks[volumeID]?.workflowID == workflowID
    }

    /// Releases one workflow and restarts reconciliation if readiness recovered during cancellation.
    private func finishMountWorkflow(for volume: Volume, workflowID: UUID) {
        guard isCurrentMountWorkflow(for: volume.id, workflowID: workflowID) else {
            return
        }

        pendingMountTasks.removeValue(forKey: volume.id)

        guard VolumeOperationOutcomePolicy.shouldRescheduleAutomaticRemountWorkflow(
            candidateExists: hasRemountCandidate(withID: volume.id),
            isReadyToMount: isReadyToMount,
            ejectModeEnabled: Preference.ejectInsteadOfUnmount,
            unmountInProgress: inFlightUnmounts.contains(volume.id),
            encryptedUnlockInProgress: encryptedUnlocksInProgress.contains(volume.id)
        ) else {
            return
        }

        Log.volumeOperations.info("Rescheduling automatic remount after previous workflow finished for \(volume.logLabel)")
        scheduleMountTask(for: volume)
    }

    /// Schedules an immediate automatic remount sequence for a volume when one is not already pending.
    private func scheduleMountTask(for volume: Volume) {
        let volumeID = volume.id
        guard pendingMountTasks[volumeID] == nil,
              !encryptedUnlocksInProgress.contains(volumeID) else {
            return
        }

        Log.volumeOperations.log("Automatic remount sequence scheduled for \(volume.logLabel)")

        let workflowID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            defer {
                self.finishMountWorkflow(for: volume, workflowID: workflowID)
            }

            var attemptIndex = 0
            var hasWaitedForNativeUnlock = false

            while !Task.isCancelled {
                guard !Preference.ejectInsteadOfUnmount else {
                    self.clearRemountStateForEjectMode()
                    return
                }

                guard self.canContinueMountWorkflow(for: volumeID, workflowID: workflowID) else {
                    return
                }

                let attemptResult: VolumeOperationOutcomePolicy.AutomaticRemountAttemptResult

                if DiskArbitrationVolumeOperator.canResolveDisk(volumeUUID: volume.diskUUID, volumeName: volume.name, bsdName: volume.bsdName) {
                    let result: (success: Bool, message: String?, status: DAReturn?) = await withCheckedContinuation { continuation in
                        VolumeOperationRouter.shared.mount(volumeUUID: volume.diskUUID.map { $0 as NSUUID }, volumeName: volume.name, bsdName: volume.bsdName) { success, message, status in
                            continuation.resume(returning: (success, message, status))
                        }
                    }

                    guard self.canContinueMountWorkflow(for: volumeID, workflowID: workflowID) else {
                        return
                    }

                    if result.success {
                        attemptResult = .mountSucceeded
                    } else {
                        if let message = result.message, !message.isEmpty {
                            Log.volumeOperations.error("Mount failed for \(volume.logLabel): \(message)")
                        } else {
                            Log.volumeOperations.error("Mount failed for \(volume.logLabel)")
                        }

                        attemptResult = .mountFailed(status: result.status)
                    }
                } else {
                    let attemptNumber = attemptIndex + 1
                    Log.volumeOperations.warning("Disk unavailable during automatic remount attempt; attempt=\(attemptNumber); \(volume.logLabel)")
                    attemptResult = .diskUnavailable
                }

                if case .mountFailed = attemptResult,
                   VolumeOperationOutcomePolicy.shouldProbeEncryptedAPFSLockState(
                       isEncrypted: volume.isEncrypted,
                       isAPFS: volume.isAPFS,
                       ejectModeEnabled: Preference.ejectInsteadOfUnmount
                   ) {
                    let lockState = await self.encryptedVolumeLockStateProbe.lockState(
                        request: APFSVolumeLockStateProbe.Request(volume: volume)
                    )

                    guard self.canContinueMountWorkflow(for: volumeID, workflowID: workflowID) else {
                        return
                    }

                    var shouldUseEncryptedFallback = false

                    if VolumeOperationOutcomePolicy.shouldStartNativeUnlockGrace(
                        after: attemptResult,
                        isEncrypted: volume.isEncrypted,
                        isAPFS: volume.isAPFS,
                        ejectModeEnabled: Preference.ejectInsteadOfUnmount,
                        lockState: lockState,
                        hasAlreadyWaited: hasWaitedForNativeUnlock
                    ) {
                        hasWaitedForNativeUnlock = true
                        Log.volumeOperations.log("Native unlock grace started; delaySeconds=5; \(volume.logLabel)")

                        do {
                            try await Task.sleep(for: VolumeOperationOutcomePolicy.nativeUnlockGraceDelay)
                        } catch {
                            Log.volumeOperations.info("Native unlock grace cancelled; reason=task_cancelled; \(volume.logLabel)")
                            return
                        }

                        guard self.canContinueMountWorkflow(for: volumeID, workflowID: workflowID) else {
                            Log.volumeOperations.info("Native unlock grace cancelled; reason=task_cancelled; \(volume.logLabel)")
                            return
                        }

                        let postGraceState: VolumeOperationOutcomePolicy.NativeUnlockPostGraceState
                        if self.isVolumeMounted(withID: volumeID) {
                            postGraceState = .externallyMounted
                        } else if !DiskArbitrationVolumeOperator.canResolveDisk(
                            volumeUUID: volume.diskUUID,
                            volumeName: volume.name,
                            bsdName: volume.bsdName
                        ) {
                            postGraceState = .unavailable
                        } else {
                            let postGraceLockState = await self.encryptedVolumeLockStateProbe.lockState(
                                request: APFSVolumeLockStateProbe.Request(volume: volume)
                            )

                            guard self.canContinueMountWorkflow(for: volumeID, workflowID: workflowID) else {
                                Log.volumeOperations.info("Native unlock grace cancelled; reason=stale_remount_state; \(volume.logLabel)")
                                return
                            }

                            switch postGraceLockState {
                            case .unlocked:
                                postGraceState = .unlocked
                            case .locked:
                                postGraceState = .locked
                            case .unknown:
                                postGraceState = .unknown
                            }
                        }

                        let graceContinuation = VolumeOperationOutcomePolicy.nativeUnlockGraceContinuation(
                            candidateExists: self.hasRemountCandidate(withID: volumeID),
                            isReadyToMount: self.isReadyToMount,
                            ejectModeEnabled: Preference.ejectInsteadOfUnmount,
                            state: postGraceState
                        )

                        switch graceContinuation {
                        case .completeAfterExternalMount:
                            Log.volumeOperations.log("Native unlock grace completed; state=externally_mounted; \(volume.logLabel)")
                            self.applyRemountCandidateDisposition(after: .remountSucceeded, volumeID: volumeID)
                            return
                        case .attemptNormalMount:
                            Log.volumeOperations.log("Native unlock grace completed; state=unlocked; action=resume_normal_mount; \(volume.logLabel)")
                            continue
                        case .useEncryptedFallback:
                            Log.volumeOperations.warning("Native unlock grace expired; state=locked; \(volume.logLabel)")
                            shouldUseEncryptedFallback = true
                        case .resumeNormalRetryPolicy:
                            let stateDescription = postGraceState == .unavailable ? "unavailable" : "unknown"
                            Log.volumeOperations.warning("Native unlock grace expired; state=\(stateDescription); action=resume_normal_retry_policy; \(volume.logLabel)")
                        case .deferUntilLater:
                            Log.volumeOperations.info("Native unlock grace cancelled; reason=stale_remount_state; \(volume.logLabel)")
                            return
                        }
                    } else if lockState == .locked, hasWaitedForNativeUnlock {
                        shouldUseEncryptedFallback = true
                    }

                    if shouldUseEncryptedFallback {
                        switch VolumeOperationOutcomePolicy.encryptedAPFSFallbackDecision(
                            unlockVolumesWhenNeeded: Preference.unlockVolumesWhenNeeded
                        ) {
                        case .useFallback:
                            break
                        case .endRecovery:
                            Log.volumeOperations.log("Encrypted APFS fallback skipped; reason=preference_disabled; \(volume.logLabel)")
                            self.applyRemountCandidateDisposition(after: .terminalRemountFailure, volumeID: volumeID)
                            return
                        }

                        let unlockOutcome = await self.unlockEncryptedVolume(
                            for: volume,
                            workflowID: workflowID
                        )

                        guard self.canContinueMountWorkflow(for: volumeID, workflowID: workflowID) else {
                            Log.volumeOperations.info("Encrypted APFS unlock result ignored for stale remount workflow for \(volume.logLabel)")
                            return
                        }

                        switch unlockOutcome {
                        case .succeeded:
                            self.applyRemountCandidateDisposition(after: .remountSucceeded, volumeID: volumeID)
                            self.reconcileDiskImageRestoreCandidates()
                        case .mountNormally:
                            Log.volumeOperations.log("Normal mounting resumed after encrypted APFS state became unlocked; \(volume.logLabel)")
                            continue
                        case .failed:
                            self.applyRemountCandidateDisposition(after: .terminalRemountFailure, volumeID: volumeID)
                        case .deferred:
                            Log.volumeOperations.info("Encrypted APFS unlock deferred while preserving remount candidate for \(volume.logLabel)")
                        }
                        return
                    }
                }

                switch VolumeOperationOutcomePolicy.automaticRemountAttemptOutcome(for: attemptResult) {
                case .succeeded:
                    self.applyRemountCandidateDisposition(after: .remountSucceeded, volumeID: volumeID)
                    self.reconcileDiskImageRestoreCandidates()
                    return
                case .terminalFailure:
                    Log.volumeOperations.info("Automatic remount stopped due to non-retryable status for \(volume.logLabel)")
                    self.applyRemountCandidateDisposition(after: .terminalRemountFailure, volumeID: volumeID)
                    return
                case .retryableFailure:
                    guard let retryDelay = VolumeOperationOutcomePolicy.automaticRemountRetryDelay(afterFailedAttemptAt: attemptIndex) else {
                        Log.volumeOperations.warning("Automatic remount retry limit reached for \(volume.logLabel)")
                        self.applyRemountCandidateDisposition(after: .retryExhausted, volumeID: volumeID)
                        return
                    }

                    let retryNumber = attemptIndex + 1
                    attemptIndex += 1
                    Log.volumeOperations.info("Scheduling automatic remount retry \(retryNumber)/\(VolumeOperationOutcomePolicy.automaticRemountRetryDelays.count) for \(volume.logLabel)")

                    do {
                        try await Task.sleep(for: retryDelay)
                    } catch {
                        self.applyRemountCandidateDisposition(after: .retryCancelled, volumeID: volumeID)
                        Log.volumeOperations.info("Automatic remount retry cancelled; preserving candidate for \(volume.logLabel)")
                        return
                    }
                }
            }
        }

        pendingMountTasks[volumeID] = PendingMountTask(workflowID: workflowID, task: task)
    }

    /// Cancels all pending disk image attach tasks while retaining their restore candidates.
    private func cancelAllPendingDiskImageRestoreTasks(reason: String) {
        guard !pendingDiskImageRestoreTasks.isEmpty else {
            return
        }

        Log.volumeOperations.info(
            "Cancelling \(self.pendingDiskImageRestoreTasks.count) pending disk image restore task(s): \(reason)"
        )
        for pendingTask in pendingDiskImageRestoreTasks.values {
            pendingTask.task.cancel()
        }
    }

    /// Starts every image restore whose backing host is currently mounted and ready.
    private func reconcileDiskImageRestoreCandidates() {
        guard isReadyToMount,
              !Preference.ejectInsteadOfUnmount,
              !diskImageRestoreCandidates.isEmpty else {
            return
        }

        let mountedVolumes = Volume.mountedVolumes()
        let mountedVolumeByID = Dictionary(uniqueKeysWithValues: mountedVolumes.map { ($0.id, $0) })

        for candidate in diskImageRestoreCandidates.values {
            let hostVolume = mountedVolumeByID[candidate.hostVolumeID]
            guard VolumeOperationOutcomePolicy.shouldStartDiskImageRestore(
                taskPending: pendingDiskImageRestoreTasks[candidate.id] != nil,
                attemptedReadinessGeneration: diskImageRestoreAttemptGeneration[candidate.id],
                currentReadinessGeneration: mountReadinessGeneration,
                hostAvailable: hostVolume != nil,
                isReadyToMount: isReadyToMount,
                ejectModeEnabled: Preference.ejectInsteadOfUnmount
            ), let hostVolume else {
                continue
            }

            diskImageRestoreAttemptGeneration[candidate.id] = mountReadinessGeneration
            Log.volumeOperations.log(
                "Disk image restore candidate released; imageBSDName=\(candidate.id); hostBSDName=\(hostVolume.bsdName)"
            )
            scheduleDiskImageRestore(candidate: candidate, hostVolume: hostVolume)
        }
    }

    /// Returns whether one image restore workflow still owns valid work.
    private func canContinueDiskImageRestore(candidateID: String, workflowID: UUID) -> Bool {
        !Task.isCancelled
            && pendingDiskImageRestoreTasks[candidateID]?.workflowID == workflowID
            && diskImageRestoreCandidates[candidateID] != nil
            && isReadyToMount
            && !Preference.ejectInsteadOfUnmount
    }

    /// Schedules one disk image attach operation with bounded retries for noninteractive images.
    private func scheduleDiskImageRestore(
        candidate: DiskImageRestoreCandidate,
        hostVolume: Volume
    ) {
        guard pendingDiskImageRestoreTasks[candidate.id] == nil else {
            return
        }

        let workflowID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            defer {
                if self.pendingDiskImageRestoreTasks[candidate.id]?.workflowID == workflowID {
                    self.pendingDiskImageRestoreTasks.removeValue(forKey: candidate.id)
                }
            }

            var attemptIndex = 0
            while self.canContinueDiskImageRestore(candidateID: candidate.id, workflowID: workflowID) {
                let currentMountedVolumes = Volume.mountedVolumes()
                guard let currentHostVolume = currentMountedVolumes.first(where: {
                    $0.id == candidate.hostVolumeID
                }) else {
                    Log.volumeOperations.info(
                        "Disk image restore deferred because host is unavailable; imageBSDName=\(candidate.id); hostBSDName=\(hostVolume.bsdName)"
                    )
                    return
                }

                let backingFileURL = currentHostVolume.url.appendingPathComponent(
                    candidate.relativeBackingPath,
                    isDirectory: false
                )
                let result = await DiskImageOperator.attach(
                    backingFileURL: backingFileURL,
                    isWritable: candidate.isWritable
                )

                guard self.canContinueDiskImageRestore(
                    candidateID: candidate.id,
                    workflowID: workflowID
                ) else {
                    return
                }

                let mountedVolumesAfterAttach = Volume.mountedVolumes()
                let mountedVolumeIDs = Set(mountedVolumesAfterAttach.map(\.id))
                let mountedVolumesFromAttachedDevices = mountedVolumesAfterAttach.count { volume in
                    volume.category == .diskImage
                        && (result.deviceBSDNames.contains(volume.bsdName)
                            || result.deviceBSDNames.contains(volume.wholeDiskBSDName))
                }
                let restoredExpectedVolumes = VolumeOperationOutcomePolicy.didRestoreDiskImageVolumes(
                    attachSucceeded: result.success,
                    expectedVolumeIDs: candidate.mountedVolumeIDs,
                    mountedVolumeIDs: mountedVolumeIDs,
                    mountedVolumeCountFromAttachedDevices: mountedVolumesFromAttachedDevices
                )

                if restoredExpectedVolumes {
                    self.diskImageRestoreCandidates.removeValue(forKey: candidate.id)
                    self.diskImageRestoreAttemptGeneration.removeValue(forKey: candidate.id)
                    let attachedBSDNames = result.deviceBSDNames.sorted().joined(separator: ",")
                    Log.volumeOperations.log(
                        "Disk image restore finished; imageBSDName=\(candidate.id); attachedBSDNames=\(attachedBSDNames); restoredVolumeCount=\(candidate.mountedVolumeIDs.count)"
                    )
                    self.reconcileDiskImageRestoreCandidates()
                    return
                }

                if result.success {
                    Log.volumeOperations.error(
                        "Disk image attach completed without restoring every expected volume; imageBSDName=\(candidate.id); expectedVolumeCount=\(candidate.mountedVolumeIDs.count)"
                    )
                } else {
                    Log.volumeOperations.error(
                        "Disk image restore failed; imageBSDName=\(candidate.id); encrypted=\(candidate.isEncrypted)"
                    )
                }

                guard let retryDelay = VolumeOperationOutcomePolicy.diskImageRestoreRetryDelay(
                          isEncrypted: candidate.isEncrypted,
                          afterFailedAttemptAt: attemptIndex
                      ) else {
                    if candidate.isEncrypted {
                        Log.volumeOperations.info(
                            "Encrypted disk image restore deferred until a later readiness pass; imageBSDName=\(candidate.id)"
                        )
                    } else {
                        Log.volumeOperations.warning(
                            "Disk image restore retry limit reached; imageBSDName=\(candidate.id)"
                        )
                    }
                    return
                }

                let retryNumber = attemptIndex + 1
                attemptIndex += 1
                Log.volumeOperations.info(
                    "Scheduling disk image restore retry \(retryNumber)/\(VolumeOperationOutcomePolicy.automaticRemountRetryDelays.count); imageBSDName=\(candidate.id)"
                )

                do {
                    try await Task.sleep(for: retryDelay)
                } catch {
                    Log.volumeOperations.info(
                        "Disk image restore retry cancelled; imageBSDName=\(candidate.id)"
                    )
                    return
                }
            }
        }

        pendingDiskImageRestoreTasks[candidate.id] = PendingDiskImageRestoreTask(
            workflowID: workflowID,
            task: task
        )
    }

    /// Returns whether the current mounted-volume inventory includes a volume identifier.
    private func isVolumeMounted(withID volumeID: String) -> Bool {
        Volume.mountedVolumes().contains { $0.id == volumeID }
    }

    /// Attempts to unlock and mount an encrypted APFS volume using Keychain first, then a user prompt.
    private func unlockEncryptedVolume(
        for volume: Volume,
        workflowID: UUID
    ) async -> EncryptedVolumeUnlockOutcome {
        guard canContinueMountWorkflow(for: volume.id, workflowID: workflowID) else {
            return .deferred
        }

        guard encryptedUnlocksInProgress.insert(volume.id).inserted else {
            Log.volumeOperations.info("Duplicate encrypted APFS unlock suppressed for \(volume.logLabel)")
            return .deferred
        }

        defer {
            encryptedUnlocksInProgress.remove(volume.id)
        }

        do {
            if let savedPassword = try encryptedVolumeCredentialStore.password(for: volume.id) {
                Log.volumeOperations.log("Encrypted APFS fallback selected; source=saved_credential; \(volume.logLabel)")

                switch await encryptedUnlockContinuation(for: volume, workflowID: workflowID) {
                case .attemptUnlock:
                    break
                case .attemptNormalMount:
                    return .mountNormally
                case .deferUntilLater:
                    return .deferred
                }

                let result = await encryptedVolumeUnlocker.unlock(
                    request: APFSEncryptedVolumeUnlocker.UnlockRequest(volume: volume),
                    password: savedPassword
                )

                guard isCurrentMountWorkflow(for: volume.id, workflowID: workflowID) else {
                    return .deferred
                }

                switch result {
                case .success:
                    return .succeeded
                case .invalidPassword:
                    guard canContinueMountWorkflow(for: volume.id, workflowID: workflowID) else {
                        return .deferred
                    }
                    Log.volumeOperations.warning("Saved encrypted APFS password was rejected for \(volume.logLabel)")
                    deleteEncryptedVolumePassword(for: volume)
                    return await promptForEncryptedVolumePassword(for: volume, workflowID: workflowID)
                case .failed(let message):
                    guard canContinueMountWorkflow(for: volume.id, workflowID: workflowID) else {
                        return .deferred
                    }
                    showEncryptedVolumeUnlockFailure(for: volume, details: message)
                    return .failed
                }
            }
        } catch {
            guard canContinueMountWorkflow(for: volume.id, workflowID: workflowID) else {
                return .deferred
            }
            Log.volumeOperations.error(error, message: "Encrypted APFS password could not be read from Keychain for \(volume.logLabel)")
            return await promptForEncryptedVolumePassword(for: volume, workflowID: workflowID)
        }

        return await promptForEncryptedVolumePassword(for: volume, workflowID: workflowID)
    }

    /// Prompts for an encrypted APFS password until unlock succeeds or the user ends the recovery cycle.
    private func promptForEncryptedVolumePassword(
        for volume: Volume,
        workflowID: UUID
    ) async -> EncryptedVolumeUnlockOutcome {
        Log.volumeOperations.log("Encrypted APFS fallback selected; source=prompt; \(volume.logLabel)")
        while !Preference.ejectInsteadOfUnmount {
            guard canContinueMountWorkflow(for: volume.id, workflowID: workflowID) else {
                return .deferred
            }

            Log.volumeOperations.log("Encrypted APFS password prompt presented for \(volume.logLabel)")
            let outcome = encryptedVolumePasswordPrompt.requestPassword(for: volume)

            guard canContinueMountWorkflow(for: volume.id, workflowID: workflowID) else {
                Log.volumeOperations.info("Stale encrypted APFS password prompt response ignored for \(volume.logLabel)")
                return .deferred
            }

            switch outcome {
            case .notNow:
                Log.volumeOperations.info("Encrypted APFS password prompt action selected; action=not_now; \(volume.logLabel)")
                return .failed
            case .unlock(let response):
                Log.volumeOperations.info("Encrypted APFS password prompt action selected; action=unlock; saveRequested=\(response.shouldSaveInKeychain); \(volume.logLabel)")

                switch await encryptedUnlockContinuation(for: volume, workflowID: workflowID) {
                case .attemptUnlock:
                    break
                case .attemptNormalMount:
                    Log.volumeOperations.info("Stale encrypted APFS prompt skipped because normal mounting can resume for \(volume.logLabel)")
                    return .mountNormally
                case .deferUntilLater:
                    Log.volumeOperations.info("Stale encrypted APFS prompt response ignored for \(volume.logLabel)")
                    return .deferred
                }

                let result = await encryptedVolumeUnlocker.unlock(
                    request: APFSEncryptedVolumeUnlocker.UnlockRequest(volume: volume),
                    password: response.password
                )

                guard isCurrentMountWorkflow(for: volume.id, workflowID: workflowID) else {
                    return .deferred
                }

                switch result {
                case .success:
                    updateEncryptedVolumePassword(
                        response.password,
                        shouldSave: response.shouldSaveInKeychain,
                        volume: volume
                    )
                    return .succeeded
                case .invalidPassword:
                    guard canContinueMountWorkflow(for: volume.id, workflowID: workflowID) else {
                        return .deferred
                    }
                    Log.volumeOperations.warning("Entered encrypted APFS password was rejected for \(volume.logLabel)")
                case .failed(let message):
                    guard canContinueMountWorkflow(for: volume.id, workflowID: workflowID) else {
                        return .deferred
                    }
                    showEncryptedVolumeUnlockFailure(for: volume, details: message)
                    return .failed
                }
            }
        }

        return .deferred
    }

    /// Revalidates the candidate and live lock state before invoking encrypted APFS unlock handling.
    private func encryptedUnlockContinuation(
        for volume: Volume,
        workflowID: UUID
    ) async -> VolumeOperationOutcomePolicy.EncryptedAPFSUnlockContinuation {
        guard canContinueMountWorkflow(for: volume.id, workflowID: workflowID) else {
            return .deferUntilLater
        }

        let lockState = await encryptedVolumeLockStateProbe.lockState(
            request: APFSVolumeLockStateProbe.Request(volume: volume)
        )

        guard canContinueMountWorkflow(for: volume.id, workflowID: workflowID) else {
            return .deferUntilLater
        }

        return VolumeOperationOutcomePolicy.encryptedAPFSUnlockContinuation(
            candidateExists: hasRemountCandidate(withID: volume.id),
            isReadyToMount: isReadyToMount,
            ejectModeEnabled: Preference.ejectInsteadOfUnmount,
            lockState: lockState
        )
    }

    /// Saves or removes an encrypted volume password after a successful unlock.
    private func updateEncryptedVolumePassword(_ password: String, shouldSave: Bool, volume: Volume) {
        guard shouldSave else {
            deleteEncryptedVolumePassword(for: volume)
            return
        }

        do {
            try encryptedVolumeCredentialStore.savePassword(password, for: volume.id)
            Log.volumeOperations.log("Encrypted APFS password saved in Keychain for \(volume.logLabel)")
        } catch {
            Log.volumeOperations.error(error, message: "Encrypted APFS password could not be saved in Keychain for \(volume.logLabel)")
            showEncryptedVolumeKeychainSaveFailure(for: volume)
        }
    }

    /// Deletes an encrypted volume password while preserving failure diagnostics.
    private func deleteEncryptedVolumePassword(for volume: Volume) {
        do {
            try encryptedVolumeCredentialStore.deletePassword(for: volume.id)
        } catch {
            Log.volumeOperations.error(error, message: "Encrypted APFS password could not be deleted from Keychain for \(volume.logLabel)")
        }
    }

    /// Presents a terminal encrypted APFS unlock failure without persisting command output to diagnostics.
    private func showEncryptedVolumeUnlockFailure(for volume: Volume, details: String?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Could not unlock volume")
        let baseMessage = String(localized: "Could not unlock \"\(volume.name)\".")
        alert.informativeText = details.map { "\(baseMessage)\n\n\($0)" } ?? baseMessage
        alert.runModal()
    }

    /// Presents a warning when an unlocked volume password could not be saved.
    private func showEncryptedVolumeKeychainSaveFailure(for volume: Volume) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Could not save password")
        alert.informativeText = String(
            localized: "Ejectify unlocked \"\(volume.name)\", but could not save its password in Keychain."
        )
        alert.runModal()
    }

    /// Starts IOKit power monitoring used to delay sleep while handling volumes.
    @discardableResult
    private func startSystemSleepPowerMonitoring() -> Bool {
        if systemSleepPowerObserver == nil {
            systemSleepPowerObserver = SystemSleepPowerObserver { [weak self] token in
                self?.beginSystemSleepDelay(token: token)
            }
        }
        return systemSleepPowerObserver?.start() ?? false
    }

    /// Stops IOKit power monitoring and releases any pending system-sleep delay immediately.
    private func stopSystemSleepPowerMonitoring(reason: String) {
        allowPendingSystemSleepIfNeeded(reason: reason)
        cancelPendingSystemSleepTasks()
        systemSleepPowerObserver?.stop()
        systemSleepPowerObserver = nil
    }

    /// Delays system sleep while handling volumes and automatically releases sleep after success or timeout.
    private func beginSystemSleepDelay(token: Int) {
        if let pendingToken = pendingSystemSleepToken {
            if pendingToken == token {
                Log.powerEvents.info("Duplicate system sleep token received; token=\(token)")
                return
            }

            Log.powerEvents.warning("Overlapping system sleep token ignored; token=\(token); pendingToken=\(pendingToken)")
            systemSleepPowerObserver?.allowPowerChange(for: token)
            return
        }

        pendingSystemSleepToken = token
        updateMountReadinessState(systemAwake: false)
        Log.powerEvents.log("System sleep delayed for disk operations; maximumDelaySeconds=\(Self.maximumSystemSleepDelaySeconds)")

        pendingSystemSleepTimeoutTask?.cancel()
        pendingSystemSleepTimeoutTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            do {
                try await Task.sleep(for: Self.maximumSystemSleepDelay)
            } catch {
                return
            }
            guard pendingSystemSleepToken == token else {
                return
            }
            Log.powerEvents.warning("System sleep delay reached cap; maximumDelaySeconds=\(Self.maximumSystemSleepDelaySeconds)")
            allowSystemSleepIfNeeded(for: token, reason: "\(Self.maximumSystemSleepDelaySeconds)-second timeout reached")
        }

        pendingSystemSleepDiskOperationTask?.cancel()
        pendingSystemSleepDiskOperationTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            let batchResult = await handleEnabledVolumesAndWait()
            guard pendingSystemSleepToken == token else {
                Log.powerEvents.info("Stale system sleep disk operation completion ignored; token=\(token)")
                return
            }
            Log.powerEvents.log("System sleep disk operation batch finished; succeededCount=\(batchResult.succeededCount); requestedCount=\(batchResult.requestedCount)")
            allowSystemSleepIfNeeded(for: token, reason: "disk operation batch completed")
        }
    }

    /// Allows system sleep for the pending token exactly once.
    private func allowPendingSystemSleepIfNeeded(reason: String) {
        guard let token = pendingSystemSleepToken else {
            return
        }
        allowSystemSleepIfNeeded(for: token, reason: reason)
    }

    /// Allows system sleep for a specific token when it still matches the pending request.
    private func allowSystemSleepIfNeeded(for token: Int, reason: String) {
        guard pendingSystemSleepToken == token else {
            return
        }
        pendingSystemSleepToken = nil
        cancelPendingSystemSleepTasks()
        Log.powerEvents.log("System sleep release requested; token=\(token); reason=\(reason)")
        systemSleepPowerObserver?.allowPowerChange(for: token)
    }

    /// Cancels and clears pending timeout and disk-operation tasks for an active system-sleep delay.
    private func cancelPendingSystemSleepTasks() {
        pendingSystemSleepTimeoutTask?.cancel()
        pendingSystemSleepTimeoutTask = nil
        pendingSystemSleepDiskOperationTask?.cancel()
        pendingSystemSleepDiskOperationTask = nil
    }

    /// Represents the completion summary for one disk-operation batch.
    private struct DiskOperationBatchResult {

        /// Number of disk operations included in the batch request.
        let requestedCount: Int

        /// Number of disk operations that reported success.
        let succeededCount: Int
    }

    /// Handles all enabled volumes using the configured operation and waits for every callback.
    private func handleEnabledVolumesAndWait() async -> DiskOperationBatchResult {
        let mountedVolumes = Volume.mountedVolumes()
        let enabledVolumes = mountedVolumes.filter { $0.enabled }

        guard !Preference.ejectInsteadOfUnmount else {
            clearRemountStateForEjectMode()
            Log.volumeOperations.log("System sleep eject batch started for \(enabledVolumes.count) enabled volume(s)")

            return await performDiskOperationBatch(
                mountedVolumes: mountedVolumes,
                volumes: enabledVolumes,
                operationKind: .eject,
                createImageRestoreCandidates: false
            )
        }

        mergeRemountCandidates(with: enabledVolumes, reason: "Starting new system sleep unmount batch")

        return await performDiskOperationBatch(
            mountedVolumes: mountedVolumes,
            volumes: enabledVolumes,
            operationKind: .unmount,
            createImageRestoreCandidates: true
        )
    }

    /// Performs selected disk operations as soon as their enabled image prerequisites complete.
    private func performDiskOperationBatch(
        mountedVolumes: [Volume],
        volumes: [Volume],
        operationKind: DiskImageOperationDependencyPlanner.Operation,
        createImageRestoreCandidates: Bool
    ) async -> DiskOperationBatchResult {
        guard !volumes.isEmpty else {
            return DiskOperationBatchResult(requestedCount: 0, succeededCount: 0)
        }

        let physicalRequests = operationKind == .eject
            ? volumes.filter { $0.category != .diskImage }.map {
                PhysicalEjectTargetResolver.Request(volumeID: $0.id, bsdName: $0.bsdName)
            }
            : []

        async let physicalResolutionTask = PhysicalEjectTargetResolver.resolve(requests: physicalRequests)

        let attachments: [DiskImageDependencyResolver.Attachment]
        if mountedVolumes.contains(where: { $0.category == .diskImage }) {
            let mountedVolumeSnapshots = mountedVolumes.map(
                DiskImageDependencyResolver.VolumeSnapshot.init
            )
            switch await DiskImageDependencyResolver.resolve(
                mountedVolumes: mountedVolumeSnapshots
            ) {
            case .success(let resolvedAttachments):
                attachments = resolvedAttachments
            case .failure:
                attachments = []
                Log.volumeOperations.warning(
                    "Disk image attachment discovery failed; operation=\(operationKind.rawValue); fallback=safe_resolved_operations"
                )
            }
        } else {
            attachments = []
        }

        let physicalResolution = await physicalResolutionTask
        let volumeByID = Dictionary(uniqueKeysWithValues: mountedVolumes.map { ($0.id, $0) })
        let attachmentByRootBSDName = Dictionary(
            uniqueKeysWithValues: attachments.map { ($0.rootBSDName, $0) }
        )

        for (volumeID, targets) in physicalResolution.targetsByVolumeID {
            guard let volume = volumeByID[volumeID] else {
                continue
            }
            for target in targets.sorted() {
                Log.volumeOperations.log(
                    "Physical eject target resolved; sourceBSDName=\(volume.bsdName); wholeDiskBSDName=\(target)"
                )
            }
        }

        for volumeID in physicalResolution.unresolvedVolumeIDs {
            guard let volume = volumeByID[volumeID] else {
                continue
            }
            Log.volumeOperations.warning(
                "Physical eject target could not be resolved; sourceBSDName=\(volume.bsdName); operation=eject"
            )
        }

        if createImageRestoreCandidates {
            let selectedVolumeIDs = Set(volumes.map(\.id))
            for attachment in attachments where !attachment.supportsAutomaticRestore {
                guard attachment.mountedVolumeIDs.contains(where: selectedVolumeIDs.contains),
                      let backingVolumeURL = attachment.backingVolumeURL,
                      let hostVolume = mountedVolumes.first(where: {
                          $0.url.standardizedFileURL == backingVolumeURL.standardizedFileURL
                      }), selectedVolumeIDs.contains(hostVolume.id) else {
                    continue
                }
                Log.volumeOperations.warning(
                    "Disk image automatic detach skipped because restoration is not reproducible; imageBSDName=\(attachment.rootBSDName); hostBSDName=\(hostVolume.bsdName); fallback=volume_unmount"
                )
            }
        }

        let plan = DiskImageOperationDependencyPlanner.makePlan(
            mountedVolumes: mountedVolumes,
            targetVolumes: volumes,
            attachments: attachments,
            physicalEjectTargetsByVolumeID: physicalResolution.targetsByVolumeID,
            operation: operationKind,
            requiresAutomaticRestore: createImageRestoreCandidates
        )

        for dependency in plan.dependencies {
            Log.volumeOperations.log(
                "Volume operation dependency selected; operation=\(operationKind.rawValue); prerequisiteBSDName=\(dependency.prerequisiteBSDName); hostBSDName=\(dependency.hostBSDName)"
            )
        }

        for uncheckedImage in plan.uncheckedImages {
            Log.volumeOperations.warning(
                "Enabled host contains a mounted disk image that is not enabled; operation=\(operationKind.rawValue); imageBSDName=\(uncheckedImage.imageBSDName); hostBSDName=\(uncheckedImage.hostBSDName); proceedingWithoutDependency=true"
            )
        }

        let targetByID = Dictionary(uniqueKeysWithValues: plan.targets.map { ($0.id, $0) })
        let targetIDs = plan.targets.map(\.id)

        let result = await VolumeOperationBatchScheduler.perform(
            targetIDs: targetIDs,
            prerequisitesByTarget: plan.prerequisitesByTarget,
            operation: { targetID, completion in
                guard let target = targetByID[targetID] else {
                    Log.volumeOperations.fault(
                        "Disk operation target missing from batch; operation=\(operationKind.rawValue)"
                    )
                    completion(false)
                    return
                }

                switch target {
                case .unmount(let volumeID, _):
                    guard let volume = volumeByID[volumeID] else {
                        Log.volumeOperations.fault(
                            "Unmount target volume missing from batch; operation=\(operationKind.rawValue)"
                        )
                        completion(false)
                        return
                    }
                    self.requestUnmount(for: volume, completion: completion)
                case .detach(let rootBSDName):
                    guard let attachment = attachmentByRootBSDName[rootBSDName] else {
                        Log.volumeOperations.fault(
                            "Disk image attachment missing from batch; imageBSDName=\(rootBSDName)"
                        )
                        completion(false)
                        return
                    }
                    self.requestDetach(
                        attachment: attachment,
                        mountedVolumes: mountedVolumes,
                        createRestoreCandidate: createImageRestoreCandidates,
                        completion: completion
                    )
                case .eject(let wholeDiskBSDName):
                    self.requestPhysicalEject(
                        wholeDiskBSDName: wholeDiskBSDName,
                        completion: completion
                    )
                case .unavailable(_, let bsdName):
                    Log.volumeOperations.error(
                        "Selected disk operation target unavailable; operation=\(operationKind.rawValue); bsdName=\(bsdName)"
                    )
                    completion(false)
                }
            },
            dependenciesDidResolve: { targetID, succeededCount, prerequisiteCount in
                let targetBSDName = targetByID[targetID]?.logBSDName ?? "unknown"
                Log.volumeOperations.log(
                    "Volume operation host released; operation=\(operationKind.rawValue); hostBSDName=\(targetBSDName); succeededPrerequisiteCount=\(succeededCount); prerequisiteCount=\(prerequisiteCount)"
                )
            },
            invalidPlanFallback: {
                Log.volumeOperations.warning("Disk image dependency graph invalid; operation=\(operationKind.rawValue); fallback=concurrent")
            }
        )

        return DiskOperationBatchResult(
            requestedCount: result.requestedCount,
            succeededCount: result.succeededCount
        )
    }

    /// Enqueues a routed eject request for one resolved physical whole disk.
    private func requestPhysicalEject(
        wholeDiskBSDName: String,
        completion: @escaping (Bool) -> Void
    ) {
        pendingEjectCompletions[wholeDiskBSDName, default: []].append(completion)

        guard inFlightEjects.insert(wholeDiskBSDName).inserted else {
            Log.volumeOperations.info("Eject request joined existing in-flight operation: wholeDiskBSDName=\(wholeDiskBSDName)")
            return
        }

        Log.volumeOperations.log("Physical eject request scheduled: wholeDiskBSDName=\(wholeDiskBSDName)")
        VolumeOperationRouter.shared.eject(
            volumeUUID: nil,
            volumeName: "",
            bsdName: wholeDiskBSDName,
            forceUnmount: Preference.forceUnmount
        ) { [weak self] success, _, _ in
            Task { @MainActor [weak self] in
                guard let self else {
                    completion(success)
                    return
                }

                self.inFlightEjects.remove(wholeDiskBSDName)
                let completions = self.pendingEjectCompletions.removeValue(forKey: wholeDiskBSDName) ?? []
                completions.forEach { $0(success) }
            }
        }
    }

    /// Detaches one image attachment and records an automatic restore candidate after success.
    private func requestDetach(
        attachment: DiskImageDependencyResolver.Attachment,
        mountedVolumes: [Volume],
        createRestoreCandidate: Bool,
        completion: @escaping (Bool) -> Void
    ) {
        let force = Preference.forceUnmount
        Log.volumeOperations.log(
            "Disk image detach scheduled; imageBSDName=\(attachment.rootBSDName); force=\(force)"
        )

        Task { @MainActor [weak self] in
            let result = await DiskImageOperator.detach(
                rootBSDName: attachment.rootBSDName,
                force: force
            )

            guard let self else {
                completion(result.success)
                return
            }

            if result.success {
                Log.volumeOperations.log(
                    "Disk image detach finished; imageBSDName=\(attachment.rootBSDName)"
                )

                if createRestoreCandidate,
                   let backingVolumeURL = attachment.backingVolumeURL,
                   let relativeBackingPath = attachment.relativeBackingPath,
                   let hostVolume = mountedVolumes.first(where: {
                       $0.url.standardizedFileURL == backingVolumeURL.standardizedFileURL
                   }) {
                    let candidate = DiskImageRestoreCandidate(
                        id: attachment.rootBSDName,
                        hostVolumeID: hostVolume.id,
                        relativeBackingPath: relativeBackingPath,
                        isWritable: attachment.isWritable,
                        isEncrypted: attachment.isEncrypted,
                        mountedVolumeIDs: attachment.mountedVolumeIDs
                    )
                    self.diskImageRestoreCandidates[candidate.id] = candidate
                    self.diskImageRestoreAttemptGeneration.removeValue(forKey: candidate.id)

                    for volumeID in attachment.mountedVolumeIDs {
                        self.cancelPendingMountTask(for: volumeID)
                        self.removeRemountCandidate(withID: volumeID)
                    }

                    Log.volumeOperations.log(
                        "Disk image restore candidate added; imageBSDName=\(attachment.rootBSDName); hostBSDName=\(hostVolume.bsdName); mountedVolumeCount=\(attachment.mountedVolumeIDs.count)"
                    )
                }
            } else {
                Log.volumeOperations.error(
                    "Disk image detach failed; imageBSDName=\(attachment.rootBSDName); force=\(force)"
                )
            }

            completion(result.success)
        }
    }

    /// Enqueues a routed unmount request for one volume and tracks in-flight state.
    private func requestUnmount(for volume: Volume, completion: @escaping (Bool) -> Void) {
        let volumeID = volume.id
        cancelPendingMountTask(for: volumeID)
        pendingUnmountCompletions[volumeID, default: []].append(completion)

        guard !inFlightUnmounts.contains(volumeID) else {
            Log.volumeOperations.info("Unmount request joined existing in-flight operation: \(volume.logLabel)")
            return
        }

        inFlightUnmounts.insert(volumeID)
        Log.volumeOperations.log("Unmount request scheduled for \(volume.logLabel)")
        VolumeOperationRouter.shared.unmount(volumeUUID: volume.diskUUID.map { $0 as NSUUID }, volumeName: volume.name, bsdName: volume.bsdName, force: Preference.forceUnmount) { [weak self] success, _, status in
            Task { @MainActor [weak self] in
                guard let self else {
                    completion(success)
                    return
                }

                self.inFlightUnmounts.remove(volumeID)
                self.applyRemountCandidateDisposition(
                    after: .unmountCompleted(success: success, status: status),
                    volumeID: volumeID
                )
                if !success {
                    let statusDescription = status?.statusDescription ?? "none"
                    Log.volumeOperations.info("Automatic unmount failed; preserving candidate for wake reconciliation; status=\(statusDescription); \(volume.logLabel)")
                }
                let completions = self.pendingUnmountCompletions.removeValue(forKey: volumeID) ?? []
                completions.forEach { $0(success) }
            }
        }
    }

}

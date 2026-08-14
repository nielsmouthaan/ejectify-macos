//
//  VolumeOperationOutcomePolicyTests.swift
//  EjectifyTests
//
//  Created by Codex on 28/07/2026.
//

import Foundation
@preconcurrency import DiskArbitration
import Testing

struct VolumeOperationOutcomePolicyTests {

    struct UnmountCompletion: Sendable {
        let success: Bool
        let status: DAReturn?
    }

    @Test func failedHelperResultWithoutStatusNormalizesToNil() {
        let status = VolumeOperationOutcomePolicy.normalizedHelperStatus(
            success: false,
            rawStatus: Int32(kDAReturnSuccess)
        )

        #expect(status == nil)
    }

    @Test func failedHelperResultPreservesDiskArbitrationStatus() {
        let status = VolumeOperationOutcomePolicy.normalizedHelperStatus(
            success: false,
            rawStatus: Int32(kDAReturnBusy)
        )

        #expect(status == Int32(kDAReturnBusy))
    }

    @Test func successfulHelperResultHasNoFailureStatus() {
        let status = VolumeOperationOutcomePolicy.normalizedHelperStatus(
            success: true,
            rawStatus: Int32(kDAReturnBusy)
        )

        #expect(status == nil)
    }

    @Test func notPrivilegedHelperResultRetriesLocallyForEveryDiskOperation() {
        let operations: [DiskArbitrationVolumeOperator.Operation] = [
            .mount,
            .unmount(force: false),
            .unmount(force: true),
            .eject(forceUnmount: false),
            .eject(forceUnmount: true)
        ]

        for operation in operations {
            let shouldRetry = VolumeOperationOutcomePolicy.shouldRetryHelperOperationLocally(
                operation: operation,
                success: false,
                status: Int32(kDAReturnNotPrivileged)
            )

            #expect(shouldRetry)
        }
    }

    @Test func successfulHelperResultDoesNotRetryLocally() {
        let shouldRetry = VolumeOperationOutcomePolicy.shouldRetryHelperOperationLocally(
            operation: .mount,
            success: true,
            status: Int32(kDAReturnNotPrivileged)
        )

        #expect(shouldRetry == false)
    }

    @Test(arguments: [
        nil,
        Int32(kDAReturnBusy),
        Int32(kDAReturnNotPermitted),
        Int32(kDAReturnNotFound),
        Int32(kDAReturnUnsupported)
    ] as [DAReturn?])
    func otherHelperFailuresDoNotRetryLocally(_ status: DAReturn?) {
        let shouldRetry = VolumeOperationOutcomePolicy.shouldRetryHelperOperationLocally(
            operation: .mount,
            success: false,
            status: status
        )

        #expect(shouldRetry == false)
    }

    @Test(arguments: [
        UnmountCompletion(success: true, status: nil),
        UnmountCompletion(success: false, status: nil),
        UnmountCompletion(success: false, status: Int32(kDAReturnBusy)),
        UnmountCompletion(success: false, status: 49_168),
        UnmountCompletion(success: false, status: Int32(kDAReturnNotPermitted)),
        UnmountCompletion(success: false, status: Int32(kDAReturnUnsupported))
    ])
    func automaticUnmountCompletionAlwaysPreservesRemountCandidate(_ completion: UnmountCompletion) {
        let disposition = VolumeOperationOutcomePolicy.automaticRemountCandidateDisposition(
            after: .unmountCompleted(success: completion.success, status: completion.status)
        )

        #expect(disposition == .preserve)
    }

    @Test func encodedUnixBusyStatusHasRecognizableDescription() {
        #expect(DAReturn(49_168).statusDescription == "EBUSY (Resource busy)")
    }

    @Test func retryCancellationPreservesRemountCandidate() {
        let disposition = VolumeOperationOutcomePolicy.automaticRemountCandidateDisposition(
            after: .retryCancelled
        )

        #expect(disposition == .preserve)
    }

    @Test func completedAndTerminalRemountEventsRemoveCandidate() {
        let events: [VolumeOperationOutcomePolicy.AutomaticRemountCandidateEvent] = [
            .ejectModeEnabled,
            .remountSucceeded,
            .terminalRemountFailure,
            .retryExhausted
        ]

        for event in events {
            let disposition = VolumeOperationOutcomePolicy.automaticRemountCandidateDisposition(after: event)
            #expect(disposition == .remove)
        }
    }

    @Test func unavailableDiskIsRetryable() {
        let outcome = VolumeOperationOutcomePolicy.automaticRemountAttemptOutcome(
            for: .diskUnavailable
        )

        #expect(outcome == .retryableFailure)
    }

    @Test func diskThatBecomesAvailableCanCompleteRemount() {
        let unavailableOutcome = VolumeOperationOutcomePolicy.automaticRemountAttemptOutcome(
            for: .diskUnavailable
        )
        let mountedOutcome = VolumeOperationOutcomePolicy.automaticRemountAttemptOutcome(
            for: .mountSucceeded
        )

        #expect(unavailableOutcome == .retryableFailure)
        #expect(mountedOutcome == .succeeded)
    }

    @Test func helperBackedMountTimeoutIsRetryable() {
        let outcome = VolumeOperationOutcomePolicy.automaticRemountAttemptOutcome(
            for: .mountFailed(status: nil)
        )

        #expect(outcome == .retryableFailure)
    }

    @Test func retryableMountStatusIsRetryable() {
        let outcome = VolumeOperationOutcomePolicy.automaticRemountAttemptOutcome(
            for: .mountFailed(status: Int32(kDAReturnBusy))
        )

        #expect(outcome == .retryableFailure)
    }

    @Test func missingDiskMountStatusIsRetryable() {
        let outcome = VolumeOperationOutcomePolicy.automaticRemountAttemptOutcome(
            for: .mountFailed(status: Int32(kDAReturnNotFound))
        )

        #expect(outcome == .retryableFailure)
    }

    @Test func nonRetryableMountStatusIsTerminal() {
        let outcome = VolumeOperationOutcomePolicy.automaticRemountAttemptOutcome(
            for: .mountFailed(status: Int32(kDAReturnUnsupported))
        )

        #expect(outcome == .terminalFailure)
    }

    @Test func successfulMountCompletesRemount() {
        let outcome = VolumeOperationOutcomePolicy.automaticRemountAttemptOutcome(
            for: .mountSucceeded
        )

        #expect(outcome == .succeeded)
    }

    @Test func busyUnmountRemainsPendingUntilWakeReconciliationSucceeds() {
        let unmountDisposition = VolumeOperationOutcomePolicy.automaticRemountCandidateDisposition(
            after: .unmountCompleted(success: false, status: 49_168)
        )
        let wakeOutcome = VolumeOperationOutcomePolicy.automaticRemountAttemptOutcome(
            for: .mountSucceeded
        )
        let reconciledDisposition = VolumeOperationOutcomePolicy.automaticRemountCandidateDisposition(
            after: .remountSucceeded
        )

        #expect(unmountDisposition == .preserve)
        #expect(wakeOutcome == .succeeded)
        #expect(reconciledDisposition == .remove)
    }

    @Test func retryScheduleUsesExistingDelaysBeforeExhaustion() {
        let delays = (0...3).map {
            VolumeOperationOutcomePolicy.automaticRemountRetryDelay(afterFailedAttemptAt: $0)
        }

        #expect(delays == [.seconds(3), .seconds(10), .seconds(30), nil])
    }

    @Test func encryptedAPFSMountFailureRequestsLockStateProbeInUnmountMode() {
        let shouldProbe = VolumeOperationOutcomePolicy.shouldProbeEncryptedAPFSLockState(
            isEncrypted: true,
            isAPFS: true,
            ejectModeEnabled: false
        )

        #expect(shouldProbe)
    }

    @Test func nativeUnlockGraceUsesFixedFiveSecondDelay() {
        #expect(VolumeOperationOutcomePolicy.nativeUnlockGraceDelay == .seconds(5))
    }

    @Test func currentReadyRemountWorkflowCanContinueAfterSuspension() {
        let shouldContinue = VolumeOperationOutcomePolicy.shouldContinueAutomaticRemountWorkflow(
            taskCancelled: false,
            workflowIsCurrent: true,
            candidateExists: true,
            isReadyToMount: true,
            ejectModeEnabled: false
        )

        #expect(shouldContinue)
    }

    @Test(arguments: [
        (taskCancelled: true, workflowIsCurrent: true, candidateExists: true, isReadyToMount: true, ejectModeEnabled: false),
        (taskCancelled: false, workflowIsCurrent: false, candidateExists: true, isReadyToMount: true, ejectModeEnabled: false),
        (taskCancelled: false, workflowIsCurrent: true, candidateExists: false, isReadyToMount: true, ejectModeEnabled: false),
        (taskCancelled: false, workflowIsCurrent: true, candidateExists: true, isReadyToMount: false, ejectModeEnabled: false),
        (taskCancelled: false, workflowIsCurrent: true, candidateExists: true, isReadyToMount: true, ejectModeEnabled: true)
    ])
    func cancelledOrStaleRemountWorkflowStopsAfterSuspension(
        fixture: (
            taskCancelled: Bool,
            workflowIsCurrent: Bool,
            candidateExists: Bool,
            isReadyToMount: Bool,
            ejectModeEnabled: Bool
        )
    ) {
        let shouldContinue = VolumeOperationOutcomePolicy.shouldContinueAutomaticRemountWorkflow(
            taskCancelled: fixture.taskCancelled,
            workflowIsCurrent: fixture.workflowIsCurrent,
            candidateExists: fixture.candidateExists,
            isReadyToMount: fixture.isReadyToMount,
            ejectModeEnabled: fixture.ejectModeEnabled
        )

        #expect(shouldContinue == false)
    }

    @Test func preservedCandidateReschedulesAfterCancelledWorkflowFinishes() {
        let shouldReschedule = VolumeOperationOutcomePolicy.shouldRescheduleAutomaticRemountWorkflow(
            candidateExists: true,
            isReadyToMount: true,
            ejectModeEnabled: false,
            unmountInProgress: false,
            encryptedUnlockInProgress: false
        )

        #expect(shouldReschedule)
    }

    @Test(arguments: [
        (candidateExists: false, isReadyToMount: true, ejectModeEnabled: false, unmountInProgress: false, encryptedUnlockInProgress: false),
        (candidateExists: true, isReadyToMount: false, ejectModeEnabled: false, unmountInProgress: false, encryptedUnlockInProgress: false),
        (candidateExists: true, isReadyToMount: true, ejectModeEnabled: true, unmountInProgress: false, encryptedUnlockInProgress: false),
        (candidateExists: true, isReadyToMount: true, ejectModeEnabled: false, unmountInProgress: true, encryptedUnlockInProgress: false),
        (candidateExists: true, isReadyToMount: true, ejectModeEnabled: false, unmountInProgress: false, encryptedUnlockInProgress: true)
    ])
    func remountWorkflowDoesNotRescheduleWhileBlocked(
        fixture: (
            candidateExists: Bool,
            isReadyToMount: Bool,
            ejectModeEnabled: Bool,
            unmountInProgress: Bool,
            encryptedUnlockInProgress: Bool
        )
    ) {
        let shouldReschedule = VolumeOperationOutcomePolicy.shouldRescheduleAutomaticRemountWorkflow(
            candidateExists: fixture.candidateExists,
            isReadyToMount: fixture.isReadyToMount,
            ejectModeEnabled: fixture.ejectModeEnabled,
            unmountInProgress: fixture.unmountInProgress,
            encryptedUnlockInProgress: fixture.encryptedUnlockInProgress
        )

        #expect(shouldReschedule == false)
    }

    @Test func confirmedLockedEncryptedAPFSMountFailureStartsNativeUnlockGrace() {
        let shouldStart = VolumeOperationOutcomePolicy.shouldStartNativeUnlockGrace(
            after: .mountFailed(status: Int32(kDAReturnNotPermitted)),
            isEncrypted: true,
            isAPFS: true,
            ejectModeEnabled: false,
            lockState: .locked,
            hasAlreadyWaited: false
        )

        #expect(shouldStart)
    }

    @Test func nativeUnlockGraceRunsOnlyOncePerRemountSequence() {
        let shouldStart = VolumeOperationOutcomePolicy.shouldStartNativeUnlockGrace(
            after: .mountFailed(status: nil),
            isEncrypted: true,
            isAPFS: true,
            ejectModeEnabled: false,
            lockState: .locked,
            hasAlreadyWaited: true
        )

        #expect(shouldStart == false)
    }

    @Test(arguments: [
        VolumeOperationOutcomePolicy.AutomaticRemountAttemptResult.mountSucceeded,
        VolumeOperationOutcomePolicy.AutomaticRemountAttemptResult.diskUnavailable
    ])
    func nativeUnlockGraceRequiresFailedNormalMount(
        result: VolumeOperationOutcomePolicy.AutomaticRemountAttemptResult
    ) {
        let shouldStart = VolumeOperationOutcomePolicy.shouldStartNativeUnlockGrace(
            after: result,
            isEncrypted: true,
            isAPFS: true,
            ejectModeEnabled: false,
            lockState: .locked,
            hasAlreadyWaited: false
        )

        #expect(shouldStart == false)
    }

    @Test(arguments: [
        APFSVolumeLockStateProbe.LockState.unlocked,
        APFSVolumeLockStateProbe.LockState.unknown
    ])
    func nativeUnlockGraceRequiresConfirmedLockedState(
        lockState: APFSVolumeLockStateProbe.LockState
    ) {
        let shouldStart = VolumeOperationOutcomePolicy.shouldStartNativeUnlockGrace(
            after: .mountFailed(status: nil),
            isEncrypted: true,
            isAPFS: true,
            ejectModeEnabled: false,
            lockState: lockState,
            hasAlreadyWaited: false
        )

        #expect(shouldStart == false)
    }

    @Test(arguments: [
        (isEncrypted: false, isAPFS: true, ejectModeEnabled: false),
        (isEncrypted: true, isAPFS: false, ejectModeEnabled: false),
        (isEncrypted: true, isAPFS: true, ejectModeEnabled: true)
    ])
    func mountFailureDoesNotProbeOutsideEncryptedAPFSUnmountMode(
        fixture: (isEncrypted: Bool, isAPFS: Bool, ejectModeEnabled: Bool)
    ) {
        let shouldProbe = VolumeOperationOutcomePolicy.shouldProbeEncryptedAPFSLockState(
            isEncrypted: fixture.isEncrypted,
            isAPFS: fixture.isAPFS,
            ejectModeEnabled: fixture.ejectModeEnabled
        )

        #expect(shouldProbe == false)
    }

    @Test(arguments: [
        (candidateExists: false, isReadyToMount: true, ejectModeEnabled: false),
        (candidateExists: true, isReadyToMount: false, ejectModeEnabled: false),
        (candidateExists: true, isReadyToMount: true, ejectModeEnabled: true)
    ])
    func staleEncryptedAPFSUnlockIsDeferred(
        fixture: (candidateExists: Bool, isReadyToMount: Bool, ejectModeEnabled: Bool)
    ) {
        let continuation = VolumeOperationOutcomePolicy.encryptedAPFSUnlockContinuation(
            candidateExists: fixture.candidateExists,
            isReadyToMount: fixture.isReadyToMount,
            ejectModeEnabled: fixture.ejectModeEnabled,
            lockState: .locked
        )

        #expect(continuation == .deferUntilLater)
    }

    @Test func alreadyUnlockedEncryptedAPFSVolumeRequestsNormalMount() {
        let continuation = VolumeOperationOutcomePolicy.encryptedAPFSUnlockContinuation(
            candidateExists: true,
            isReadyToMount: true,
            ejectModeEnabled: false,
            lockState: .unlocked
        )

        #expect(continuation == .attemptNormalMount)
    }

    @Test(arguments: [
        APFSVolumeLockStateProbe.LockState.locked,
        APFSVolumeLockStateProbe.LockState.unknown
    ])
    func currentEncryptedAPFSVolumeAttemptsUnlock(
        lockState: APFSVolumeLockStateProbe.LockState
    ) {
        let continuation = VolumeOperationOutcomePolicy.encryptedAPFSUnlockContinuation(
            candidateExists: true,
            isReadyToMount: true,
            ejectModeEnabled: false,
            lockState: lockState
        )

        #expect(continuation == .attemptUnlock)
    }

    @Test(arguments: [
        (state: VolumeOperationOutcomePolicy.NativeUnlockPostGraceState.externallyMounted, expected: VolumeOperationOutcomePolicy.NativeUnlockGraceContinuation.completeAfterExternalMount),
        (state: VolumeOperationOutcomePolicy.NativeUnlockPostGraceState.unlocked, expected: VolumeOperationOutcomePolicy.NativeUnlockGraceContinuation.attemptNormalMount),
        (state: VolumeOperationOutcomePolicy.NativeUnlockPostGraceState.locked, expected: VolumeOperationOutcomePolicy.NativeUnlockGraceContinuation.useEncryptedFallback),
        (state: VolumeOperationOutcomePolicy.NativeUnlockPostGraceState.unknown, expected: VolumeOperationOutcomePolicy.NativeUnlockGraceContinuation.resumeNormalRetryPolicy),
        (state: VolumeOperationOutcomePolicy.NativeUnlockPostGraceState.unavailable, expected: VolumeOperationOutcomePolicy.NativeUnlockGraceContinuation.resumeNormalRetryPolicy)
    ])
    func postGraceStateSelectsExpectedContinuation(
        fixture: (
            state: VolumeOperationOutcomePolicy.NativeUnlockPostGraceState,
            expected: VolumeOperationOutcomePolicy.NativeUnlockGraceContinuation
        )
    ) {
        let continuation = VolumeOperationOutcomePolicy.nativeUnlockGraceContinuation(
            candidateExists: true,
            isReadyToMount: true,
            ejectModeEnabled: false,
            state: fixture.state
        )

        #expect(continuation == fixture.expected)
    }

    @Test(arguments: [
        (candidateExists: false, isReadyToMount: true, ejectModeEnabled: false),
        (candidateExists: true, isReadyToMount: false, ejectModeEnabled: false),
        (candidateExists: true, isReadyToMount: true, ejectModeEnabled: true)
    ])
    func stalePostGraceStateDefersFallback(
        fixture: (candidateExists: Bool, isReadyToMount: Bool, ejectModeEnabled: Bool)
    ) {
        let continuation = VolumeOperationOutcomePolicy.nativeUnlockGraceContinuation(
            candidateExists: fixture.candidateExists,
            isReadyToMount: fixture.isReadyToMount,
            ejectModeEnabled: fixture.ejectModeEnabled,
            state: .locked
        )

        #expect(continuation == .deferUntilLater)
    }

    @Test(arguments: [
        (isEnabled: true, expected: VolumeOperationOutcomePolicy.EncryptedAPFSFallbackDecision.useFallback),
        (isEnabled: false, expected: VolumeOperationOutcomePolicy.EncryptedAPFSFallbackDecision.endRecovery)
    ])
    func encryptedFallbackPreferenceSelectsExpectedDecision(
        fixture: (
            isEnabled: Bool,
            expected: VolumeOperationOutcomePolicy.EncryptedAPFSFallbackDecision
        )
    ) {
        let decision = VolumeOperationOutcomePolicy.encryptedAPFSFallbackDecision(
            unlockVolumesWhenNeeded: fixture.isEnabled
        )

        #expect(decision == fixture.expected)
    }

    @Test func availableImageRestoreStartsOncePerReadinessGeneration() {
        let shouldStart = VolumeOperationOutcomePolicy.shouldStartDiskImageRestore(
            taskPending: false,
            attemptedReadinessGeneration: 2,
            currentReadinessGeneration: 3,
            hostAvailable: true,
            isReadyToMount: true,
            ejectModeEnabled: false
        )

        #expect(shouldStart)
    }

    @Test(arguments: [
        (taskPending: true, attemptedGeneration: Optional(2), currentGeneration: 3, hostAvailable: true, ready: true, eject: false),
        (taskPending: false, attemptedGeneration: Optional(3), currentGeneration: 3, hostAvailable: true, ready: true, eject: false),
        (taskPending: false, attemptedGeneration: Optional(2), currentGeneration: 3, hostAvailable: false, ready: true, eject: false),
        (taskPending: false, attemptedGeneration: Optional(2), currentGeneration: 3, hostAvailable: true, ready: false, eject: false),
        (taskPending: false, attemptedGeneration: Optional(2), currentGeneration: 3, hostAvailable: true, ready: true, eject: true)
    ])
    func unavailableOrAlreadyAttemptedImageRestoreDoesNotStart(
        fixture: (
            taskPending: Bool,
            attemptedGeneration: Int?,
            currentGeneration: Int,
            hostAvailable: Bool,
            ready: Bool,
            eject: Bool
        )
    ) {
        let shouldStart = VolumeOperationOutcomePolicy.shouldStartDiskImageRestore(
            taskPending: fixture.taskPending,
            attemptedReadinessGeneration: fixture.attemptedGeneration,
            currentReadinessGeneration: fixture.currentGeneration,
            hostAvailable: fixture.hostAvailable,
            isReadyToMount: fixture.ready,
            ejectModeEnabled: fixture.eject
        )

        #expect(shouldStart == false)
    }

    @Test func encryptedImageFailureDoesNotRetryWithinReadinessPass() {
        let retryDelay = VolumeOperationOutcomePolicy.diskImageRestoreRetryDelay(
            isEncrypted: true,
            afterFailedAttemptAt: 0
        )

        #expect(retryDelay == nil)
    }

    @Test func unencryptedImageFailureUsesExistingRemountRetryDelay() {
        let retryDelay = VolumeOperationOutcomePolicy.diskImageRestoreRetryDelay(
            isEncrypted: false,
            afterFailedAttemptAt: 0
        )

        #expect(retryDelay == VolumeOperationOutcomePolicy.automaticRemountRetryDelays.first)
    }

    @Test func imageRestoreAcceptsStableVolumeIdentities() {
        let restored = VolumeOperationOutcomePolicy.didRestoreDiskImageVolumes(
            attachSucceeded: true,
            expectedVolumeIDs: ["first", "second"],
            mountedVolumeIDs: ["first", "second", "unrelated"],
            mountedVolumeCountFromAttachedDevices: 0
        )

        #expect(restored)
    }

    @Test func imageRestoreFallsBackToNewAttachmentDeviceMembership() {
        let restored = VolumeOperationOutcomePolicy.didRestoreDiskImageVolumes(
            attachSucceeded: true,
            expectedVolumeIDs: ["old-fallback-id"],
            mountedVolumeIDs: ["new-fallback-id"],
            mountedVolumeCountFromAttachedDevices: 1
        )

        #expect(restored)
    }

    @Test func failedAttachNeverCountsAsRestored() {
        let restored = VolumeOperationOutcomePolicy.didRestoreDiskImageVolumes(
            attachSucceeded: false,
            expectedVolumeIDs: ["image"],
            mountedVolumeIDs: ["image"],
            mountedVolumeCountFromAttachedDevices: 1
        )

        #expect(restored == false)
    }
}

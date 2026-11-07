# Ejectify End-to-End Storage Test Plan

## Objective

Validate the notarized build against the failures observed in the previous run, then cover the complete local and privileged-helper mount, unmount, remount, and eject behavior without treating non-force operation or screen-based triggers as inherently unreliable.

## Test devices

- `disk8`: may be inspected and used without formatting.
- `disk9`: may be formatted after its identity and contents are revalidated immediately before the destructive step.
- `disk6`: may be formatted after its identity and contents are revalidated immediately before the destructive step.
- Disposable local disk images may be created for additional APFS and multi-volume coverage.

BSD names can change after reconnecting or ejecting. Every phase must rediscover each device and confirm its whole-disk identity, transport, size, partitions, and mount state. Never infer identity from a previously observed BSD name.

## Operator protocol

Codex performs all read-only setup, logging, state inspection, test orchestration, and result analysis autonomously. Before a step requires the tester to install or replace the app, approve the privileged helper, lock or unlock the screen, start or wake from system sleep, reconnect hardware, or authorize formatting, Codex must stop and provide:

1. The exact action to perform.
2. The expected visible result.
3. What not to disconnect or change.
4. A request for explicit approval before the step begins.

Formatting is performed only after a separate destructive-action approval that identifies the resolved whole disk, model, transport, size, and resulting partition layout.

## Evidence collected for every case

- App version, build number, code-signing identity, notarization assessment, and helper capability version.
- Settings under test: trigger, eject mode, force mode, enabled volumes, and execution location.
- Disk Arbitration state immediately before the trigger and after the operation.
- Operation dispatch time, completion time, result, `DAReturn` status, and system power-event milestones.
- Mount state after wake or unlock.
- Presence or absence of a macOS “Disk Not Ejected Properly” notification.

## Phase 0: Install and establish the baseline

1. Verify the DMG signature, stapled notarization ticket, and Gatekeeper assessment.
2. Record the connected-device inventory and select safe roles for `disk8`, `disk9`, and `disk6`.
3. Ask the tester to quit the currently running Ejectify version and approve replacement with the notarized build.
4. Launch the notarized build and verify its version, build number, helper status, and current preferences.
5. Disable “Force Mute Notifications” so notification behavior remains observable.

## Phase 1: Previously failing non-force automatic unmount

Run these cases before broader regression coverage.

### 1A. Local execution, Screen Is Locked, Force Unmount off

1. Use one formatted test volume with no intentional open files.
2. Disable “Use Elevated Permissions”.
3. Disable “Eject Instead of Unmount” and “Force Unmount”.
4. Select “Unmount When” > “Screen Is Locked”.
5. Ask the tester to lock the screen, wait for the agreed interval, then unlock it.
6. Verify the volume unmounted without `kDAReturnNotPermitted`, produced no improper-ejection notification, and remounted after unlock.

### 1B. Privileged helper, Screen Is Locked, Force Unmount off

Repeat 1A with “Use Elevated Permissions” enabled. Confirm capability version 5 or later and verify the operation is logged by the helper, not the local mutation path.

### 1C. Local execution, Display Turned Off, Force Unmount off

Repeat the unmount and remount assertions using the “Display Turned Off” trigger. This distinguishes lock timing from display-sleep timing.

### Phase 1 acceptance

- No `kDAReturnNotPermitted` result in any case.
- The unmount request begins promptly after the configured notification.
- The selected volume is unmounted before the tester resumes the session.
- The volume remounts only after readiness returns.
- A failed request, if encountered, remains a remount candidate and is investigated before continuing.

## Phase 2: Previously failing helper eject during system sleep

### 2A. Privileged helper, System Starts Sleeping, Force Unmount off

1. Enable “Use Elevated Permissions” and “Eject Instead of Unmount”.
2. Disable “Force Unmount”.
3. Select “Eject When” > “System Starts Sleeping”.
4. Enable exactly one test volume on the target device.
5. Ask the tester to invoke system sleep and later wake the Mac without disconnecting the device.
6. Verify every mounted descendant was unmounted, the outer whole disk received one Disk Arbitration eject, the sleep token was released after completion, and no improper-ejection notification appeared.
7. Verify the ejected device does not remount automatically after wake.

### 2B. Privileged helper, System Starts Sleeping, Force Unmount on

Repeat 2A with “Force Unmount” enabled. Force is expected to change only the dependent unmount option, not operation routing or timing.

### 2C. Local execution comparison

Repeat 2A with “Use Elevated Permissions” disabled to distinguish helper-specific behavior from system-sleep timing.

### Phase 2 acceptance

- The sleep callback starts the batch before the power token is released.
- The operation finishes within the ten-second sleep-delay cap.
- Eject uses Disk Arbitration throughout, with no diskutil eject process.
- One selected APFS volume resolves to the outer whole disk and ejects the complete observed device tree.
- Duplicate selected volumes on one disk coalesce into one outer-disk eject.

## Phase 3: Topology and concurrency

### 3A. Multiple mounted volumes on one whole disk

Create or select a test disk with at least two mounted volumes. Enable one volume, request eject, and verify all mounted descendants unmount concurrently before one outer-disk eject. Repeat with both volumes enabled to verify request coalescing.

### 3B. APFS synthesized and physical topology

Use an APFS test device or disposable APFS disk image. Verify that selecting an APFS volume resolves through the synthesized container to the outer whole disk. Confirm one outer-disk eject removes both synthesized and outer devices.

### 3C. Independent disks

Use two safe test disks simultaneously. Verify their unmount requests overlap and one disk does not wait for the other. For eject mode, verify each outer disk has an independent workflow.

### 3D. Unformatted or non-mountable media

Inspect `disk8` without formatting. Verify Ejectify does not invent a mounted volume or target an unrelated partition. If it has a mountable existing volume, include it only after confirming its identity and contents.

### 3E. Incomplete topology

Run the planner regression tests for missing and cyclic parent chains, including a valid selected target with an unresolved separate branch. Verify no eject plan is produced. A complete unrelated disk must remain excluded from an otherwise valid plan.

## Phase 4: Remount-candidate retention after an initial failure

1. Use a formatted test volume and create a controlled busy-volume condition.
2. Use unmount mode with Force Unmount off and trigger an automatic unmount.
3. Confirm the initial unmount fails and the volume remains a remount candidate.
4. Release the controlled busy condition and unmount the volume outside Ejectify before readiness returns.
5. Restore readiness and verify Ejectify attempts to remount the retained candidate.
6. Confirm the candidate is removed after a successful mount or an observed external mount.

This deliberately preserves the existing behavior: a failed automatic unmount remains eligible for later remount because it can still unmount after the request or outside Ejectify.

### 4A. Mount timeout reconciliation

1. Exercise a mount exceeding the 60-second deadline in both local and helper modes.
2. Confirm the mount-state query uses the same active execution location; helper mode requires capability version 5 or later. An older installed helper must be refreshed before this endpoint is used.
3. Verify a mounted result clears the remount candidate, an unmounted result continues recovery, and unknown state preserves the candidate.
4. If the helper connection fails during the query, verify the query returns unknown without a local retry; only subsequent requests may use the explicitly switched local mode.
5. Cancel the remount workflow or make the Mac unready while the query is pending. Confirm its reply does not resume stale recovery.
6. Confirm unlock failures retain the generic “Could not unlock volume” alert, without timeout-specific explanatory text. Ordinary mount failures remain in Diagnostics without a new alert.

## Phase 5: General regression matrix

Run manual and automatic operations for both execution locations:

| Operation | Local | Helper | Force off | Force on | Expected result |
| --- | --- | --- | --- | --- | --- |
| Manual unmount | Yes | Yes | Yes | Yes | Selected mounted volume unmounts |
| Automatic unmount and remount | Yes | Yes | Yes | Yes | Volume unmounts on trigger and remounts on readiness |
| Manual eject | Yes | Yes | Yes | Yes | Observed device tree ejects and does not auto-remount |
| Automatic sleep eject | Yes | Yes | Yes | Yes | Eject completes before sleep release or reports the exact failure |
| Encrypted APFS recovery | Yes | Yes | Not applicable | Not applicable | Lock inspection and password-based unlock continue through diskutil |

## Cleanup

1. Restore the tester's original Ejectify preferences.
2. Stop all controlled busy-volume processes.
3. Detach disposable disk images.
4. Remount or reconnect test devices as requested by the tester.
5. Save the final diagnostics report and summarize each case as passed, failed, blocked, or not run.

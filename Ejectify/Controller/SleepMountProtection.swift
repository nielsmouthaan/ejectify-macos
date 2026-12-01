import Foundation
@preconcurrency import DiskArbitration

/// Refuses matching Disk Arbitration mount requests between successful sleep unmounts and wake readiness.
final class SleepMountProtection {

    private static let callbackQueue = DispatchQueue(label: "nl.nielsmouthaan.Ejectify.SleepMountApproval")

    private let session: DASession?

    /// Each UUID doubles as a unique, stable registration context for unregistering the callback.
    private var registrations: [UUID: CFUUID] = [:]

    init() {
        session = DiskArbitrationVolumeOperator.DiskArbitrationSessionFactory.makeSession(dispatchQueue: Self.callbackQueue)
        if session == nil {
            Log.volumeOperations.warning("Sleep mount protection unavailable: Disk Arbitration session creation failed")
        }
    }

    /// Matches the same UUID description key used at discovery, even if the device's BSD name changes.
    func protect(uuid: UUID, descriptionKey: CFString) {
        guard let session, registrations[uuid] == nil else { return }
        guard let context = CFUUIDCreateFromString(nil, uuid.uuidString as CFString) else { return }
        let match = [descriptionKey: context] as CFDictionary
        registrations[uuid] = context
        DARegisterDiskMountApprovalCallback(session, match, Self.refuseMount, Unmanaged.passUnretained(context).toOpaque())
        Log.volumeOperations.info("Registered sleep mount protection; volume_uuid=\(uuid.uuidString)")
    }

    func contains(_ uuid: UUID) -> Bool {
        registrations[uuid] != nil
    }

    /// Disk Arbitration already matched the volume UUID before invoking this callback on its dedicated queue.
    private static let refuseMount: DADiskMountApprovalCallback = { disk, _ in
        let bsdName = DADiskGetBSDName(disk).map { String(cString: $0) } ?? "unknown"
        Log.volumeOperations.log("Refused mount before wake readiness; bsd_name=\(bsdName)")
        return Unmanaged.passRetained(DADissenterCreate(nil, DAReturn(kDAReturnNotPermitted), nil))
    }

    deinit {
        guard let session else { return }
        for context in registrations.values {
            DAUnregisterCallback(session, unsafeBitCast(Self.refuseMount, to: UnsafeMutableRawPointer.self), Unmanaged.passUnretained(context).toOpaque())
        }
        DASessionSetDispatchQueue(session, nil)
    }
}

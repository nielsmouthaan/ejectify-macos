//
//  DiskImageOperator.swift
//  Ejectify
//
//  Created by Codex on 14/08/2026.
//

import Foundation

/// Detaches and attaches file-backed disk images using structured `hdiutil` operations.
enum DiskImageOperator {

    /// Captures process status and structured standard output without retaining standard error.
    struct ProcessResult: Equatable, Sendable {
        let terminationStatus: Int32
        let standardOutput: Data
    }

    /// Result of a disk image detach or attach request.
    struct OperationResult: Equatable, Sendable {
        let success: Bool
        let deviceBSDNames: Set<String>
    }

    /// Injectable asynchronous process runner used by unit tests.
    typealias ProcessRunner = @Sendable ([String]) async -> ProcessResult

    /// Detaches one complete image attachment, optionally ignoring open files.
    static func detach(
        rootBSDName: String,
        force: Bool,
        processRunner: ProcessRunner = runHdiutil
    ) async -> OperationResult {
        var arguments = ["detach", "/dev/\(rootBSDName)"]
        if force {
            arguments.append("-force")
        }

        let result = await processRunner(arguments)
        return OperationResult(
            success: result.terminationStatus == 0,
            deviceBSDNames: []
        )
    }

    /// Reattaches a backing file while preserving its original writable mode.
    static func attach(
        backingFileURL: URL,
        isWritable: Bool,
        processRunner: ProcessRunner = runHdiutil
    ) async -> OperationResult {
        let arguments = [
            "attach",
            "-plist",
            "-noautoopen",
            isWritable ? "-readwrite" : "-readonly",
            backingFileURL.path
        ]
        let result = await processRunner(arguments)

        guard result.terminationStatus == 0,
              let deviceBSDNames = parseAttachOutput(result.standardOutput) else {
            return OperationResult(success: false, deviceBSDNames: [])
        }

        return OperationResult(success: true, deviceBSDNames: deviceBSDNames)
    }

    /// Parses the device identifiers returned by `hdiutil attach -plist`.
    static func parseAttachOutput(_ output: Data) -> Set<String>? {
        guard let propertyList = try? PropertyListSerialization.propertyList(from: output, format: nil),
              let root = propertyList as? [String: Any],
              let systemEntities = root["system-entities"] as? [[String: Any]] else {
            return nil
        }

        let deviceBSDNames = Set(systemEntities.compactMap { entity -> String? in
            guard let deviceEntry = entity["dev-entry"] as? String else {
                return nil
            }
            let bsdName = URL(fileURLWithPath: deviceEntry).lastPathComponent
            return bsdName.isEmpty ? nil : bsdName
        })

        return deviceBSDNames.isEmpty ? nil : deviceBSDNames
    }

    /// Runs `hdiutil` off the caller's actor because `Process.waitUntilExit` blocks its thread.
    private static func runHdiutil(arguments: [String]) async -> ProcessResult {
        await Task.detached(priority: .userInitiated) {
            let process = Process()
            let outputPipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments
            process.standardOutput = outputPipe
            process.standardError = FileHandle.nullDevice

            do {
                try process.run()
            } catch {
                return ProcessResult(terminationStatus: 1, standardOutput: Data())
            }

            let output = outputPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return ProcessResult(
                terminationStatus: process.terminationStatus,
                standardOutput: output
            )
        }.value
    }
}

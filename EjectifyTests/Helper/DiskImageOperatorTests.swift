//
//  DiskImageOperatorTests.swift
//  EjectifyTests
//
//  Created by Codex on 14/08/2026.
//

import Foundation
import Testing

struct DiskImageOperatorTests {

    @Test func normalDetachUsesAttachmentRootWithoutForce() async {
        let recorder = ProcessRecorder(result: .init(terminationStatus: 0, standardOutput: Data()))

        let result = await DiskImageOperator.detach(
            rootBSDName: "disk14",
            force: false,
            processRunner: { arguments in
                await recorder.run(arguments: arguments)
            }
        )

        let arguments = await recorder.arguments
        #expect(result.success)
        #expect(arguments == ["detach", "/dev/disk14"])
    }

    @Test func forcedDetachAddsForceArgument() async {
        let recorder = ProcessRecorder(result: .init(terminationStatus: 0, standardOutput: Data()))

        let result = await DiskImageOperator.detach(
            rootBSDName: "disk14",
            force: true,
            processRunner: { arguments in
                await recorder.run(arguments: arguments)
            }
        )

        let arguments = await recorder.arguments
        #expect(result.success)
        #expect(arguments == ["detach", "/dev/disk14", "-force"])
    }

    @Test func attachPreservesReadOnlyModeAndParsesDevices() async throws {
        let output = try attachOutput(devices: ["disk18", "disk18s1", "disk19", "disk19s1"])
        let recorder = ProcessRecorder(result: .init(terminationStatus: 0, standardOutput: output))
        let backingFileURL = URL(fileURLWithPath: "/Volumes/Host/Test.dmg")

        let result = await DiskImageOperator.attach(
            backingFileURL: backingFileURL,
            isWritable: false,
            processRunner: { arguments in
                await recorder.run(arguments: arguments)
            }
        )

        let arguments = await recorder.arguments
        #expect(result.success)
        #expect(result.deviceBSDNames == ["disk18", "disk18s1", "disk19", "disk19s1"])
        #expect(arguments == [
            "attach",
            "-plist",
            "-noautoopen",
            "-readonly",
            backingFileURL.path
        ])
    }

    @Test func attachPreservesWritableMode() async throws {
        let output = try attachOutput(devices: ["disk18", "disk18s1"])
        let recorder = ProcessRecorder(result: .init(terminationStatus: 0, standardOutput: output))

        _ = await DiskImageOperator.attach(
            backingFileURL: URL(fileURLWithPath: "/Volumes/Host/Test.dmg"),
            isWritable: true,
            processRunner: { arguments in
                await recorder.run(arguments: arguments)
            }
        )

        let arguments = await recorder.arguments
        #expect(arguments.contains("-readwrite"))
    }

    @Test func failedOrMalformedAttachReturnsFailure() async {
        let failedRecorder = ProcessRecorder(
            result: .init(terminationStatus: 1, standardOutput: Data())
        )
        let malformedRecorder = ProcessRecorder(
            result: .init(terminationStatus: 0, standardOutput: Data("invalid".utf8))
        )
        let backingFileURL = URL(fileURLWithPath: "/Volumes/Host/Test.dmg")

        let failedResult = await DiskImageOperator.attach(
            backingFileURL: backingFileURL,
            isWritable: false,
            processRunner: { arguments in
                await failedRecorder.run(arguments: arguments)
            }
        )
        let malformedResult = await DiskImageOperator.attach(
            backingFileURL: backingFileURL,
            isWritable: false,
            processRunner: { arguments in
                await malformedRecorder.run(arguments: arguments)
            }
        )

        #expect(failedResult.success == false)
        #expect(malformedResult.success == false)
    }

    private func attachOutput(devices: [String]) throws -> Data {
        try PropertyListSerialization.data(
            fromPropertyList: [
                "system-entities": devices.map { ["dev-entry": "/dev/\($0)"] }
            ],
            format: .xml,
            options: 0
        )
    }

    private actor ProcessRecorder {
        private(set) var arguments: [String] = []
        let result: DiskImageOperator.ProcessResult

        init(result: DiskImageOperator.ProcessResult) {
            self.result = result
        }

        func run(arguments: [String]) -> DiskImageOperator.ProcessResult {
            self.arguments = arguments
            return result
        }
    }
}

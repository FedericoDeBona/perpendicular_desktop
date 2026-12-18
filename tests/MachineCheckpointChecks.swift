import Foundation

@main struct MachineCheckpointChecks {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        func file(_ path: String) -> URL { root.appendingPathComponent(path) }
        for path in ["SavedState", "Native3D", "QEMU/bin"] {
            try fm.createDirectory(at: file(path), withIntermediateDirectories: true)
        }
        for path in ["machine.json", "Native3D/runtime.json", "SavedState/windows.state", "disk", "vars", "code", "tpm"] {
            try Data(path.utf8).write(to: file(path))
        }
        let checkpoint = MachineCheckpoint(directory: root, runtime: file("QEMU/bin"), machineID: "test",
            controlSocket: "", disk: file("disk").path, variables: file("vars").path,
            firmware: file("code").path, tpmState: file("tpm").path)
        try checkpoint.seal()
        let metadata = file("SavedState/state.json")
        var state = try JSONSerialization.jsonObject(with: Data(contentsOf: metadata)) as! [String: Any]
        let original = state["files"] as! [String: [String: Any]]
        func write(_ files: [String: [String: Any]]) throws {
            state["files"] = files
            try JSONSerialization.data(withJSONObject: state).write(to: metadata, options: .atomic)
        }
        func expectRejection() {
            do { _ = try checkpoint.verifyResume(); preconditionFailure("Accepted mismatched checkpoint") }
            catch {}
        }

        // Simulate APFS remounting with another device number.
        let remounted = original.mapValues { stamp in
            var copy = stamp
            precondition(copy["volumeUUID"] != nil)
            copy["device"] = (stamp["device"] as! Int) + 1
            return copy
        }
        var wrongVolume = original
        wrongVolume[file("disk").path]?["volumeUUID"] = UUID().uuidString
        try write(wrongVolume)
        expectRejection()
        try write(original.mapValues { $0.filter { $0.key != "volumeUUID" } })
        _ = try checkpoint.verifyResume()
        try write(remounted.mapValues { $0.filter { $0.key != "volumeUUID" } })
        expectRejection() // Legacy metadata created during this boot.

        try write(remounted)
        let backup = try checkpoint.verifyResume()!
        try Data("changed".utf8).write(to: file("tpm"))
        let restored = try checkpoint.restoreAfterFailedLoad(backup)
        let bytes = try Data(contentsOf: file("tpm"))
        precondition(restored && bytes == Data("tpm".utf8))
        try Data("changed".utf8).write(to: file("disk"))
        expectRejection()
    }
}

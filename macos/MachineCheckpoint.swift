import CryptoKit
import Darwin
import Foundation

struct MachineCheckpoint: Sendable {
    let directory: URL
    let runtime: URL
    let machineID: String
    let controlSocket: String
    let disk: String
    let variables: String
    let firmware: String
    let tpmState: String?

    private struct FileIdentity: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ file: URL) throws {
            var value = stat()
            guard fstatat(AT_FDCWD, file.path, &value, 0) == 0,
                  (value.st_mode & S_IFMT) == S_IFREG else {
                throw MachineCheckpoint.failure(L("Impossibile verificare un file della sessione Windows."))
            }
            device = value.st_dev
            inode = value.st_ino
            size = value.st_size
            modifiedSeconds = value.st_mtimespec.tv_sec
            modifiedNanoseconds = value.st_mtimespec.tv_nsec
            changedSeconds = value.st_ctimespec.tv_sec
            changedNanoseconds = value.st_ctimespec.tv_nsec
        }
    }

    private struct Identity: Codable, Equatable {
        let machineID: String
        let configuration: Data
        let runtime: String
        let graphicsManifest: Data
        let files: [String: FileIdentity]
    }

    private var root: URL { directory.appendingPathComponent("SavedState", isDirectory: true) }
    private var image: URL { root.appendingPathComponent("windows.state") }
    private var metadata: URL { root.appendingPathComponent("state.json") }

    var exists: Bool { FileManager.default.fileExists(atPath: root.path) }

    private func identity() throws -> Identity {
        let resources = runtime.deletingLastPathComponent().deletingLastPathComponent()
        let manifest = resources.appendingPathComponent("Native3D/runtime.json")
        let configuration = directory.appendingPathComponent("machine.json")
        func digest(_ url: URL) throws -> Data {
            Data(SHA256.hash(data: try Data(contentsOf: url)))
        }

        var files = [disk, variables, firmware, image.path]
        if let tpmState {
            files.append(tpmState)
        } else {
            let tpm = directory.appendingPathComponent("Windows/tpm", isDirectory: true)
            for entry in try FileManager.default.contentsOfDirectory(at: tpm, includingPropertiesForKeys: [.isRegularFileKey]) {
                if try entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    files.append(entry.path)
                }
            }
        }
        var stamps: [String: FileIdentity] = [:]
        for path in files {
            stamps[path] = try FileIdentity(URL(fileURLWithPath: path))
        }
        return try Identity(machineID: machineID, configuration: digest(configuration),
                            runtime: runtime.standardizedFileURL.path, graphicsManifest: digest(manifest), files: stamps)
    }

    func verifyResume() throws {
        guard let data = try? Data(contentsOf: metadata), data.count < 64 * 1024,
              let saved = try? JSONDecoder().decode(Identity.self, from: data),
              saved == (try? identity()) else {
            throw Self.failure(L("La sessione Windows salvata non corrisponde al disco, alla configurazione o al runtime attuale."))
        }
    }

    private func command(_ name: String, pid: Int32, arguments: [String: Any] = [:]) throws -> [String: Any] {
        try MachineControl.execute(socket: controlSocket, operation: name, arguments: arguments,
                                   expectedUUID: machineID, expectedPID: pid)
    }

    private func waitForMigration(pid: Int32) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(180))
        while ContinuousClock.now < deadline {
            // While the renderer is serializing, QMP can be temporarily
            // unavailable. Retry the observation without restarting migration.
            if let result = try? command("query-migrate", pid: pid) {
                switch result["status"] as? String {
                case "completed": return
                case "failed", "cancelled":
                    throw Self.failure(result["error-desc"] as? String ?? L("Il runtime ha interrotto il salvataggio o la ripresa."))
                default: break
                }
            } else if kill(pid, 0) != 0, errno == ESRCH {
                throw Self.failure(L("Windows si è fermato durante il salvataggio o la ripresa."))
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw Self.failure(L("È scaduto il tempo di attesa per lo stato Windows."))
    }

    func save(pid: Int32) async throws {
        let current = try command("query-status", pid: pid)
        guard current["running"] as? Bool == true, !exists else {
            throw Self.failure(L("Windows deve essere in esecuzione e senza una sessione salvata in sospeso."))
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])

        var stopped = false
        var quitting = false
        do {
            _ = try command("migrate-set-parameters", pid: pid, arguments: [
                "mode": "cpr-reboot", "max-bandwidth": 1_073_741_824,
            ])
            let migration = try command("query-migrate", pid: pid)
            if let blockers = migration["blocked-reasons"] as? [String], !blockers.isEmpty {
                throw Self.failure(blockers.joined(separator: "\n"))
            }
            stopped = true
            _ = try command("stop", pid: pid)
            _ = try command("migrate", pid: pid, arguments: ["uri": "file:" + image.path])
            try await waitForMigration(pid: pid)
            try synchronize(image)
            guard try command("query-status", pid: pid)["status"] as? String == "postmigrate" else {
                throw Self.failure(L("Il runtime non ha confermato il salvataggio della sessione."))
            }
            quitting = true
            _ = try? command("quit", pid: pid)
            let deadline = ContinuousClock.now.advanced(by: .seconds(12))
            while kill(pid, 0) == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            guard kill(pid, 0) == -1, errno == ESRCH else {
                throw Self.failure(L("Il processo Windows non ha completato la chiusura."))
            }
        } catch {
            if !stopped {
                try? FileManager.default.removeItem(at: root)
            } else if (!quitting || kill(pid, 0) == 0), await recoverSource(pid: pid) {
                try? FileManager.default.removeItem(at: root)
            }
            throw error
        }
    }

    func seal() throws {
        let saved = try JSONEncoder().encode(identity())
        try saved.write(to: metadata, options: .atomic)
        try synchronize(metadata)
        try synchronize(root)
        try synchronize(directory)
    }

    private func recoverSource(pid: Int32) async -> Bool {
        do {
            _ = try? command("migrate_cancel", pid: pid)
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while ContinuousClock.now < deadline {
                let migration = try command("query-migrate", pid: pid)["status"] as? String
                if [nil, "none", "failed", "cancelled", "completed"].contains(migration) {
                    if try command("query-status", pid: pid)["running"] as? Bool != true {
                        _ = try command("cont", pid: pid)
                    }
                    return try command("query-status", pid: pid)["running"] as? Bool == true
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {}
        return false
    }

    func resume(pid: Int32) async throws {
        do {
            _ = try command("migrate-set-parameters", pid: pid, arguments: ["mode": "cpr-reboot"])
            _ = try command("migrate-incoming", pid: pid, arguments: ["uri": "file:" + image.path])
            try await waitForMigration(pid: pid)
            guard try command("query-status", pid: pid)["running"] as? Bool == false else {
                throw Self.failure(L("Il runtime ha ripreso Windows prima della conferma del ripristino."))
            }
        } catch {
            if (try? command("query-status", pid: pid)["running"] as? Bool) == false {
                _ = try? command("quit", pid: pid)
            }
            throw error
        }
        // Retire the only resumable image before Windows can write to its disk.
        let retired = directory.appendingPathComponent("RestoredState-" + UUID().uuidString)
        try FileManager.default.moveItem(at: root, to: retired)
        try synchronize(directory)
        _ = try command("cont", pid: pid)
        guard try command("query-status", pid: pid)["running"] as? Bool == true else {
            throw Self.failure(L("Il runtime non ha confermato la ripresa di Windows."))
        }
        try? FileManager.default.removeItem(at: retired)
    }

    private func synchronize(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Self.failure(L("Impossibile aprire lo stato Windows salvato.")) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw Self.failure(L("Impossibile sincronizzare lo stato Windows salvato.")) }
    }

    private static func failure(_ text: String) -> NSError {
        NSError(domain: "MachineCheckpoint", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }
}

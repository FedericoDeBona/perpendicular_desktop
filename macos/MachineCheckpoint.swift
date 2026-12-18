import CryptoKit
import Darwin
import Foundation
import OSLog

struct MachineCheckpoint: Sendable {
    let directory: URL
    let runtime: URL
    let machineID: String
    let controlSocket: String
    let disk: String
    let variables: String
    let firmware: String
    let tpmState: String?

    fileprivate struct FileIdentity: Codable, Equatable {
        var device: Int32
        var volumeUUID: UUID?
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
            volumeUUID = try file.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString.flatMap(UUID.init(uuidString:))
            inode = value.st_ino
            size = value.st_size
            modifiedSeconds = value.st_mtimespec.tv_sec
            modifiedNanoseconds = value.st_mtimespec.tv_nsec
            changedSeconds = value.st_ctimespec.tv_sec
            changedNanoseconds = value.st_ctimespec.tv_nsec
        }
    }

    fileprivate struct Identity: Codable, Equatable {
        let machineID: String
        let configuration: Data
        let runtime: String
        let graphicsManifest: Data
        var files: [String: FileIdentity]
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

    // swtpm writes to its backing file even if incoming migration fails before
    // Windows executes. Keep the verified bytes only for this launch attempt.
    struct ResumeBackup: Sendable {
        fileprivate let metadata: Data
        fileprivate let verified: Identity
        fileprivate let tpm: Data
    }

    // st_dev is assigned at mount time. Pre-0.2.117 checkpoints have no
    // volume UUIDs. Only allow a uniform renumbering across boots for those
    // sessions, with all files still together on the metadata volume.
    private func legacyRemount(_ saved: Identity, _ current: Identity) -> Bool {
        guard let stamp = try? FileIdentity(metadata), stamp.volumeUUID != nil,
              saved.files.values.allSatisfy({ $0.volumeUUID == nil }),
              Set(saved.files.values.map(\.device)).count == 1,
              current.files.values.allSatisfy({ $0.device == stamp.device && $0.volumeUUID == stamp.volumeUUID })
        else { return false }
        var boot = timeval()
        var size = MemoryLayout.size(ofValue: boot)
        return sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 && stamp.changedSeconds < boot.tv_sec
    }

    private func matches(_ saved: Identity, _ current: Identity) -> Bool {
        var expected = saved
        let legacy = legacyRemount(saved, current)
        for (path, var stamp) in saved.files {
            guard let actual = current.files[path] else { return false }
            if let uuid = stamp.volumeUUID {
                guard uuid == actual.volumeUUID else { return false }
            } else {
                guard stamp.device == actual.device || legacy else { return false }
                stamp.volumeUUID = actual.volumeUUID
            }
            stamp.device = actual.device
            expected.files[path] = stamp
        }
        return expected == current
    }

    func verifyResume() throws -> ResumeBackup? {
        guard let data = try? Data(contentsOf: metadata), data.count < 64 * 1024,
              let saved = try? JSONDecoder().decode(Identity.self, from: data),
              let current = try? identity(), matches(saved, current) else {
            throw Self.failure(L("La sessione Windows salvata non corrisponde al disco, alla configurazione o al runtime attuale."))
        }
        guard let path = tpmState else { return nil }
        let file = URL(fileURLWithPath: path)
        guard file.resolvingSymlinksInPath().path == path,
              let stamp = current.files[path], stamp.size > 0, stamp.size <= 16 << 20 else { return nil }
        let bytes = try Data(contentsOf: file)
        guard try FileIdentity(file) == stamp else { throw Self.failure(L("Invalid imported Windows TPM state.")) }
        return ResumeBackup(metadata: data, verified: current, tpm: bytes)
    }

    // Called only after both owned processes exit, with SavedState still in
    // place. resume() retires that directory before it ever sends cont.
    func restoreAfterFailedLoad(_ backup: ResumeBackup) throws -> Bool {
        guard let path = tpmState, try Data(contentsOf: metadata) == backup.metadata else { return false }
        let saved = backup.verified
        let current = try identity()
        let file = URL(fileURLWithPath: path)
        guard file.resolvingSymlinksInPath().path == path,
              let old = saved.files[path], let now = current.files[path],
              now.device == old.device, now.volumeUUID == old.volumeUUID, now.inode == old.inode,
              saved.machineID == current.machineID, saved.configuration == current.configuration,
              saved.runtime == current.runtime, saved.graphicsManifest == current.graphicsManifest,
              saved.files.filter({ $0.key != path }) == current.files.filter({ $0.key != path })
        else { return false }
        if old != now {
            let temporary = root.appendingPathComponent("tpm-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try backup.tpm.write(to: temporary, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            try synchronize(temporary)
            guard try identity() == current, rename(temporary.path, path) == 0 else { return false }
            try synchronize(file.deletingLastPathComponent())
            var files = saved.files
            files[path] = try FileIdentity(file)
            let restored = Identity(machineID: saved.machineID, configuration: saved.configuration,
                                    runtime: saved.runtime, graphicsManifest: saved.graphicsManifest, files: files)
            try JSONEncoder().encode(restored).write(to: metadata, options: .atomic)
            try synchronize(metadata)
            try synchronize(root)
        }
        _ = try verifyResume()
        Self.log.notice("Recovered sealed session after failed incoming migration")
        return true
    }

    private func command(_ name: String, pid: Int32, arguments: [String: Any] = [:]) throws -> [String: Any] {
        try MachineControl.execute(socket: controlSocket, operation: name, arguments: arguments,
                                   expectedUUID: machineID, expectedPID: pid)
    }

    private static let log = Logger(subsystem: "com.perpendicular.restart", category: "Checkpoint")
    private struct MigrationFailure: LocalizedError {
        let errorDescription: String?
    }

    private func waitForMigration(pid: Int32) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(180))
        while ContinuousClock.now < deadline {
            // While the renderer is serializing, QMP can be temporarily
            // unavailable. Retry the observation without restarting migration.
            if let result = try? command("query-migrate", pid: pid) {
                switch result["status"] as? String {
                case "completed": return
                case "failed":
                    throw MigrationFailure(errorDescription: result["error-desc"] as? String ?? L("Il runtime ha interrotto il salvataggio o la ripresa."))
                case "cancelled":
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

    func save(pid: Int32, prepareRetry: @Sendable () async -> Bool) async throws {
        do {
            try await saveOnce(pid: pid)
        } catch is GraphicsBusy {
            // saveOnce rechecks peer PID, UUID, running state and free space.
            let released = await prepareRetry()
            Self.log.notice("Retrying checkpoint for pid \(pid), hidden Start released: \(released)")
            try await Task.sleep(for: .milliseconds(750))
            try await saveOnce(pid: pid)
        }
    }

    private struct GraphicsBusy: LocalizedError {
        var errorDescription: String? {
            L("La grafica 3D non ha completato la pausa. Windows è ancora in esecuzione. Attendi che le app 3D siano inattive e riprova.")
        }
    }

    // QMP reports only the failed device field. Inspect just this migration's
    // stderr on the same open file, never a previous session or rotated log.
    private func graphicsFailure(_ log: FileHandle?) -> Error? {
        guard let data = try? log?.read(upToCount: 1024 * 1024), data.count < 1024 * 1024 else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard text.contains("Save of field virtio-gpu/neptune/neptune failed"),
              !text.contains("could not leave checkpoint"),
              !text.contains("No space left on device") else { return nil }
        if text.contains("Neptune checkpoint could not park context ") { return GraphicsBusy() }
        if text.contains("Neptune checkpoint refused for context ") {
            return Self.failure(L("Una risorsa grafica 3D non può essere salvata. Windows è ancora in esecuzione. Salva il lavoro nelle app che usano il 3D e chiudile prima di riprovare."))
        }
        return nil
    }

    private func checkSpace(pid: Int32) throws {
        // Use the current guest allocation, including hotplugged RAM. Allow
        // 1 GiB of Neptune blobs, 512 MiB of graphs and 512 MiB for overhead.
        let memory = try command("query-memory-size-summary", pid: pid)
        guard let base = memory["base-memory"] as? Int64,
              let free = try directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        else { throw Self.failure(L("Impossibile verificare lo spazio libero sul Mac.")) }
        let required = base + (memory["plugged-memory"] as? Int64 ?? 0) + (2 << 30)
        guard free >= required else {
            let size = ByteCountFormatter.string(fromByteCount: required, countStyle: .file)
            throw Self.failure(L("Spazio insufficiente sul Mac. Per salvare la sessione servono circa %@ liberi. Windows è ancora in esecuzione.", size))
        }
    }

    private func saveOnce(pid: Int32) async throws {
        let current = try command("query-status", pid: pid)
        guard current["running"] as? Bool == true, !exists else {
            throw Self.failure(L("Windows deve essere in esecuzione e senza una sessione salvata in sospeso."))
        }
        try checkSpace(pid: pid)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])

        var stopped = false
        var quitting = false
        var log: FileHandle?
        defer { try? log?.close() }
        do {
            _ = try command("migrate-set-parameters", pid: pid, arguments: [
                "mode": "cpr-reboot", "max-bandwidth": 4_294_967_296,
            ])
            let migration = try command("query-migrate", pid: pid)
            if let blockers = migration["blocked-reasons"] as? [String], !blockers.isEmpty {
                throw Self.failure(blockers.joined(separator: "\n"))
            }
            stopped = true
            _ = try command("stop", pid: pid)
            if let file = try? FileHandle(forReadingFrom: directory.appendingPathComponent("qemu.log")),
               (try? file.seekToEnd()) != nil { log = file }
            Self.log.notice("Starting checkpoint, pid \(pid)")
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
            Self.log.error("Checkpoint failed, pid \(pid): \(error.localizedDescription, privacy: .private)")
            if !stopped {
                try? FileManager.default.removeItem(at: root)
            } else if (!quitting || kill(pid, 0) == 0), await recoverSource(pid: pid) {
                try FileManager.default.removeItem(at: root)
                if error is MigrationFailure, let reason = graphicsFailure(log) { throw reason }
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
        Self.log.notice("Checkpoint sealed")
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

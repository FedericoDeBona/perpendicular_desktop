import Foundation
import Darwin
import AppKit

enum MachineRuntimeState:Equatable,Sendable {
    case stopped,running(Int32),unreachable(Int32?)
    var pid:Int32? {
        switch self {case .stopped:return nil;case .running(let pid):return pid;case .unreachable(let pid):return pid}
    }
}

struct MachineConfiguration: Codable {
    let id: String
    let name: String
    let cpus: Int
    let memoryMiB: Int
    let disk: String
    let firmware: String
    let variables: String
    let mac: String
    let guestPort: UInt16
    let token: String
    let graphics:String?
    let recoveryDisplay:Bool?
    let keyboardLayout:String?
    let tpmStateFile:String?
    let dynamicMemory:DynamicMemoryConfiguration?
    let sharedDownloads:SharedDownloadsConfiguration?
    let sharedFolders:SharedFoldersConfiguration?
    var folderExports:[SharedFolderExport] {
        if let sharedFolders {return sharedFolders.folders}
        return sharedDownloads.map{[SharedFolderExport(kind:.downloads,hostPath:$0.hostPath)]} ?? []
    }
    /// Experimental protected layout: one accelerated desktop plus one DOD
    /// adapter per Mac display. Enabled only after installing the signed pair.
    // Legacy key used to preserve the installed primary GPU identity.
    let mixedDisplays:Bool?
    var settings:MachineSettings {
        var result=MachineSettings(cpus:cpus,initialMemoryMiB:memoryMiB,automaticMemory:dynamicMemory != nil,
              maximumMemoryMiB:memoryMiB+(dynamicMemory?.hotplugMiB ?? 0),
              backgroundMemoryMiB:dynamicMemory?.backgroundMiB ?? min(memoryMiB,1536),
              reserveMemoryMiB:dynamicMemory?.reserveMiB ?? 512)
        result.sharedFolderSelection=Dictionary(uniqueKeysWithValues:SharedFolderKind.allCases.map{kind in
            (kind.rawValue,folderExports.contains{$0.kind == kind})
        })
        return result
    }
}

@MainActor
final class VirtualMachineController {
    let directory: URL
    let runtime: URL
    let configuration: MachineConfiguration
    private var machine: Process?
    private var tpm: Process?
    var onDesktopSize:((DesktopViewport)->Void)?
    var desktopClipboardBridge:GuestBridge?
    var beforeDesktop:(()async throws->Void)?
    var desktopState:[String:Any] {desktop?.state ?? ["visible":false]}
    func acceptDesktopCursor(_ header:[String:Any]){desktop?.acceptCursor(header)}
    func desktopCursorConnectionChanged(){desktop?.cursorConnectionChanged()}
    func probeDesktopCursor(background:UInt32,reply:@escaping ([String:Any])->Void){
        guard let desktop else{reply(["ok":false,"error":"The Windows desktop is closed."]);return}
        desktop.probeCursorFrames(background:background,reply:reply)
    }
    weak var desktopHost:NSWindow?
    private var desktop:DesktopWindow?
    private var displayControl:DesktopConnection?
    private var displayRequest:UUID?
    private(set) var desktopResolutionPending=false
    private(set) var desktopBootMode:NSSize?
    let controlSocket: String
    let supportsCheckpoint:Bool
    var checkpoint:MachineCheckpoint {
        MachineCheckpoint(directory:directory,runtime:runtime,machineID:configuration.id,
                          controlSocket:controlSocket,disk:configuration.disk,variables:configuration.variables,
                          firmware:configuration.firmware,tpmState:configuration.tpmStateFile)
    }

    init(directory: URL, runtime: URL) throws {
        self.directory = directory
        self.runtime = runtime
        configuration = try JSONDecoder().decode(MachineConfiguration.self,
            from: Data(contentsOf: directory.appendingPathComponent("machine.json")))
        try configuration.dynamicMemory?.validate(baseMiB:configuration.memoryMiB)
        if configuration.sharedFolders != nil {try configuration.sharedFolders?.validate()}
        else {try configuration.sharedDownloads?.validate()}
        guard configuration.graphics == nil || ["standard","virtio2D","native3D"].contains(configuration.graphics!) else{
            throw CocoaError(.coderReadCorrupt,userInfo:[NSLocalizedDescriptionKey:L("Unknown Windows graphics configuration.")])
        }
        if let layout=configuration.keyboardLayout {
            guard !layout.isEmpty,layout.utf8.count<=32,layout.utf8.allSatisfy({(97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95}),
                  FileManager.default.fileExists(atPath:runtime.deletingLastPathComponent().appendingPathComponent("share/qemu/keymaps/\(layout)").path) else {
                throw CocoaError(.coderReadCorrupt,userInfo:[NSLocalizedDescriptionKey:L("Unsupported Windows console keyboard layout.")])
            }
        }
        if let file=configuration.tpmStateFile {
            let state=URL(fileURLWithPath:file).standardizedFileURL
            let allowed=directory.appendingPathComponent("Windows/tpm").standardizedFileURL.path+"/"
            guard state.path.hasPrefix(allowed),FileManager.default.fileExists(atPath:state.path),
                  !file.contains(",") else {
                throw CocoaError(.coderReadCorrupt,userInfo:[NSLocalizedDescriptionKey:L("Invalid imported Windows TPM state.")])
            }
        }
        controlSocket = "/tmp/perpendicular-\(getuid())-\(configuration.id.prefix(8)).sock"
        let resources=runtime.deletingLastPathComponent().deletingLastPathComponent()
        supportsCheckpoint=configuration.graphics == "native3D" && configuration.recoveryDisplay != true &&
            NativeGraphics.advertisesCheckpoint(root:resources.appendingPathComponent("Native3D"))
    }

    var isRunning: Bool {
        if machine?.isRunning == true { return true }
        return (try? MachineControl.execute(socket:controlSocket,operation:"query-uuid")["UUID"] as? String) == configuration.id
    }
    /// QMP runs away from AppKit. A live recorded process with an unavailable
    /// control channel is unknown, never permission to start a second VM.
    func observedState() async -> MachineRuntimeState {
        let directory=directory,id=configuration.id,socket=controlSocket
        return await Task.detached {
            let pidFile=directory.appendingPathComponent("qemu-system-aarch64.pid")
            let saved=(try? String(contentsOf:pidFile,encoding:.utf8)).flatMap{Int32($0.trimmingCharacters(in:.whitespacesAndNewlines))}
            let live=saved.flatMap{pid -> Int32? in
                guard pid>1 else{return nil}
                return kill(pid,0)==0 || errno != ESRCH ? pid:nil
            }
            do {
                let reply=try MachineControl.execute(socket:socket,operation:"query-uuid",expectedPID:live)
                guard (reply["UUID"] as? String)?.lowercased()==id.lowercased(),let live else{return .unreachable(live)}
                return .running(live)
            }catch {return live.map{.unreachable($0)} ?? .stopped}
        }.value
    }
    func forceStop(expectedPID:Int32) async throws {
        let socket=controlSocket,id=configuration.id
        // Authenticate both this VM and this process generation on the same
        // connection that receives quit. Never kill a PID from a stale file.
        try await Task.detached {
            _=try MachineControl.execute(socket:socket,operation:"quit",expectedUUID:id,expectedPID:expectedPID)
        }.value
    }
    var nativeGraphicsEnabled:Bool {configuration.graphics == "native3D" && configuration.recoveryDisplay != true}
    func applyingPendingSettings()async throws->VirtualMachineController {
        guard await observedState() == .stopped else{return self}
        guard !checkpoint.exists else{return self}
        guard let settings=try MachineSettingsStore.pending(in:directory,machineID:configuration.id) else{return self}
        let file=directory.appendingPathComponent("machine.json")
        let bytes=try MachineSettingsStore.merged(settings,with:Data(contentsOf:file),machineID:configuration.id)
        // Preserve disk, firmware, TPM, token and unknown fields. Validate the
        // complete result before writing, and never edit live QEMU arguments.
        let next=try JSONDecoder().decode(MachineConfiguration.self,from:bytes)
        try next.dynamicMemory?.validate(baseMiB:next.memoryMiB)
        for folder in next.folderExports {try folder.validate(createIfMissing:true)}
        try bytes.write(to:file,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
        let controller=try VirtualMachineController(directory:directory,runtime:runtime)
        try MachineSettingsStore.clear(in:directory)
        return controller
    }

    func withRecoveryDisplay(_ enabled:Bool)throws->VirtualMachineController {
        try withDisplay(graphics:nil,recovery:enabled)
    }
    func withDisplay(graphics:String?,recovery:Bool)throws->VirtualMachineController {
        guard !checkpoint.exists else {throw MachineSettings.failure(L("Riprendi la sessione salvata prima di cambiare il display."))}
        guard !isRunning else {throw CocoaError(.executableRuntimeMismatch,userInfo:[NSLocalizedDescriptionKey:L("Windows must finish shutting down before its display can change.")])}
        let file=directory.appendingPathComponent("machine.json")
        guard var value=try JSONSerialization.jsonObject(with:Data(contentsOf:file)) as? [String:Any],value["id"] as? String == configuration.id else {
            throw CocoaError(.coderReadCorrupt)
        }
        if let graphics {
            guard ["standard","native3D"].contains(graphics) else{throw CocoaError(.coderReadCorrupt)}
            value["graphics"]=graphics
        }
        value["recoveryDisplay"]=recovery
        try JSONSerialization.data(withJSONObject:value,options:[.prettyPrinted,.sortedKeys]).write(to:file,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
        return try VirtualMachineController(directory:directory,runtime:runtime)
    }

    func shutdown(expectedPID:Int32?=nil) async throws {
        let state=await observedState()
        if state == .stopped{return}
        guard let pid=state.pid,expectedPID == nil || expectedPID == pid else{throw CocoaError(.executableRuntimeMismatch)}
        let socket=controlSocket,id=configuration.id
        try await Task.detached {
            _=try MachineControl.execute(socket:socket,operation:"system_powerdown",expectedUUID:id,expectedPID:pid)
        }.value
    }

    func saveSession(expectedPID pid:Int32, prepareRetry:@escaping @Sendable () async -> Bool) async throws {
        guard supportsCheckpoint,await observedState() == .running(pid) else {
            throw MachineSettings.failure(L("Il runtime Windows in esecuzione non supporta il salvataggio della sessione."))
        }
        let resources=runtime.deletingLastPathComponent().deletingLastPathComponent()
        let expected=resources.appendingPathComponent("Native3D/bin/qemu-system-aarch64")
        let capacity=4*Int(MAXPATHLEN)
        var executable=[UInt8](repeating:0,count:capacity)
        let length=proc_pidpath(pid,&executable,UInt32(capacity))
        guard length>0,
              URL(fileURLWithPath:String(decoding:executable.prefix{$0 != 0},as:UTF8.self)).resolvingSymlinksInPath() == expected.resolvingSymlinksInPath() else {
            throw MachineSettings.failure(L("Riavvia Windows con il runtime che supporta il salvataggio della sessione."))
        }
        let checkpoint=checkpoint
        try await Task.detached {try await checkpoint.save(pid:pid,prepareRetry:prepareRetry)}.value
        if let companion=tpm,companion.isRunning {
            companion.terminate()
            let deadline=ContinuousClock.now.advanced(by:.seconds(5))
            while companion.isRunning,ContinuousClock.now<deadline {
                try await Task.sleep(for:.milliseconds(50))
            }
            guard !companion.isRunning else {
                throw MachineSettings.failure(L("Il TPM della VM sta ancora terminando."))
            }
        }
        let tpmSocket="/tmp/perpendicular-tpm-\(getuid())-\(configuration.id.prefix(8)).sock"
        try await stopPreviousTPM(socket:tpmSocket,vm:directory.appendingPathComponent("Windows"))
        try await Task.detached {try checkpoint.seal()}.value
    }

    func showDesktop() async throws {
        try await start()
        try await beforeDesktop?()
        guard desktopLaunch() != nil else {
            throw MachineSettings.failure(L("The Windows desktop is unavailable."))
        }
        try prepareDesktopWindow()
        desktop?.configureClipboard(desktopClipboardBridge)
        desktop?.show()
    }
    private func prepareDesktopWindow() throws {
        guard desktop == nil else{return}
        guard let desktopHost else {throw CocoaError(.executableRuntimeMismatch)}
        desktop=try DesktopWindow(window:desktopHost,launch:{[weak self] in self?.desktopLaunch()},
            frameKey:"DesktopModeFrame.\(configuration.id)",
            resized:{[weak self] viewport in self?.onDesktopSize?(viewport)})
    }
    func requestDesktopResolution(_ size:NSSize,reconnectDelay:TimeInterval=0.25){
        guard let launch=desktopLaunch() else{return}
        displayControl?.stop()
        let request=UUID();displayRequest=request;desktopResolutionPending=true
        desktop?.beginResolutionChange(size)
        // This publishes the custom mode to virtio-gpu. The guest's driver
        // helper applies it; RFB's framebuffer acknowledgement is not proof
        // of the Windows mode, which ApplicationModel reads back separately.
        let client=DesktopConnection(path:launch.socket,receive:{_,_,_ in},layout:{_ in},failed:{[weak self] _ in
            guard let self,self.displayRequest == request else{return};self.desktopResolutionPending=false
        })
        displayControl=client;client.requestPixels(false)
        client.setScreens([DesktopScreen(id:0,x:0,y:0,width:Int(size.width),height:Int(size.height))],reconnectMonitor:nativeGraphicsEnabled,reconnectDelay:reconnectDelay,submitted:{[weak self] in
            guard let self,self.displayRequest == request else{return};self.desktopResolutionPending=false
        });client.start()
    }
    func finishDesktopResolution(){displayRequest=nil;desktopResolutionPending=false;displayControl?.stop();displayControl=nil;desktop?.finishResolutionChange()}
    func closeDesktop(){finishDesktopResolution();desktop?.detach();desktop=nil}
    func refreshDesktopTitle(){desktop?.refreshTitle()}
    var usesSMBFolders:Bool {desktopLaunch()?.fileSharing == "smb"}
    private func desktopLaunch()->DesktopLaunch?{
        guard let bytes=try? Data(contentsOf:directory.appendingPathComponent("desktop-launch.json")),bytes.count<8192,
              let launch=try? JSONDecoder().decode(DesktopLaunch.self,from:bytes),launch.machineID == configuration.id,
              let text=try? String(contentsOf:directory.appendingPathComponent("qemu-system-aarch64.pid"),encoding:.utf8),
              Int32(text) == launch.pid,kill(launch.pid,0) == 0 else{return nil}
        return launch
    }

    func start() async throws {
        try await start(retryLoad: true)
    }

    private func start(retryLoad: Bool) async throws {
        switch await observedState() {
        case .running:return
        case .unreachable:throw CocoaError(.executableRuntimeMismatch,userInfo:[NSLocalizedDescriptionKey:L("Lo stato della VM non è verificabile. Non avvio una seconda istanza.")])
        case .stopped:break
        }
        closeDesktop()
        desktopBootMode=nil
        let vm = directory.appendingPathComponent("Windows")
        guard configuration.graphics != "virtio2D" || configuration.recoveryDisplay == true else {
            throw CocoaError(.executableRuntimeMismatch,userInfo:[NSLocalizedDescriptionKey:L("The reference 2D experiment is not an available display backend. Choose Standard or Recovery Display.")])
        }
        let resources=runtime.deletingLastPathComponent().deletingLastPathComponent()
        let native=nativeGraphicsEnabled ? try NativeGraphics(root:resources.appendingPathComponent("Native3D")):nil
        let saved=checkpoint
        let resuming=saved.exists
        let resumeBackup: MachineCheckpoint.ResumeBackup?
        if resuming {
            guard native?.supportsCheckpoint == true else {
                throw MachineSettings.failure(L("La sessione Windows salvata richiede il runtime con cui è stata creata."))
            }
            resumeBackup = try saved.verifyResume()
        } else {
            guard retryLoad else { throw MachineSettings.failure(L("Invalid imported Windows TPM state.")) }
            resumeBackup = nil
        }
        let primary=HostDisplay.primary
        if let native,configuration.dynamicMemory != nil,!native.supportsDynamicMemory {
            throw CocoaError(.executableRuntimeMismatch,userInfo:[NSLocalizedDescriptionKey:L("This graphics runtime has not been qualified for dynamic RAM. Use the qualified Windows IoT memory runtime.")])
        }
        let session=UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased()
        let displayDirectory=URL(fileURLWithPath:"/tmp/perpendicular-display-\(getuid())-\(session.prefix(8))")
        try FileManager.default.createDirectory(at:displayDirectory,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let desktopSocket=displayDirectory.appendingPathComponent("desktop.sock").path
        let tpmSocket = "/tmp/perpendicular-tpm-\(getuid())-\(configuration.id.prefix(8)).sock"
        try await stopPreviousTPM(socket:tpmSocket,vm:vm)
        try? FileManager.default.removeItem(atPath: controlSocket)
        try? FileManager.default.removeItem(atPath: tpmSocket)
        let tpmState=configuration.tpmStateFile.map{"backend-uri=file://\($0),lock"} ?? "dir=\(vm.path)/tpm"
        tpm = try launch("swtpm", ["socket", "--tpm2", "--tpmstate", tpmState,
            "--ctrl", "type=unixio,path=\(tpmSocket)", "--flags", "not-need-init"], log: "tpm.log")
        // The TPM creates its socket before the VM can attach to it.
        let deadline = Date().addingTimeInterval(10)
        while tpm?.isRunning == true, !FileManager.default.fileExists(atPath: tpmSocket), Date() < deadline {
            try await Task.sleep(for:.milliseconds(20))
        }
        guard FileManager.default.fileExists(atPath: tpmSocket) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: L("The virtual TPM did not start.")])
        }
        func block(_ object: [String: Any]) -> String {
            String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
        }
        let c = configuration
        // The default 512 GiB PCI window can exceed the HVF guest PA range.
        // A 1 GiB aligned window fits this single GPU's 512 MiB BAR and keeps
        // PCI enumeration available alongside the bounded hotplug region.
        let pciWindow=native != nil ? ",highmem-mmio-size=1G":""
        let sharing=try await SambaServer.ensure(directory:directory,exports:c.folderExports,runtime:runtime)
        var arguments = [
            "-name", "Perpendicular Windows", "-uuid", c.id,
            "-L",runtime.deletingLastPathComponent().appendingPathComponent("share/qemu").path,
            "-k",c.keyboardLayout ?? "en-us",
            "-machine", "virt,gic-version=3,highmem=on,pflash0=code,pflash1=vars\(pciWindow)",
            "-accel", native == nil ? "hvf":"hvf,ipa-granule-size=4096", "-cpu", "host", "-smp", String(c.cpus), "-m", String(c.memoryMiB),
            "-nodefaults", "-vga", "none",
            "-device", "qemu-xhci,id=xhci", "-device", "usb-kbd,bus=xhci.0",
            "-device", "usb-tablet,bus=xhci.0", "-device", "virtio-rng-pci",
            "-netdev", "user,id=net,guestfwd=tcp:10.0.2.4:445-cmd:/usr/bin/nc 127.0.0.1 \(sharing.port)", "-device", "virtio-net-pci,netdev=net,romfile=,mac=\(c.mac)",
            "-blockdev", block(["driver":"file","node-name":"code-file","filename":c.firmware,"read-only":true]),
            "-blockdev", block(["driver":"raw","node-name":"code","file":"code-file","read-only":true]),
            "-blockdev", block(["driver":"file","node-name":"vars-file","filename":c.variables]),
            "-blockdev", block(["driver":"raw","node-name":"vars","file":"vars-file"]),
            "-blockdev", block(["driver":"file","node-name":"disk-file","filename":c.disk]),
            "-blockdev", block(["driver":"qcow2","node-name":"disk","file":"disk-file"]),
            "-device", "nvme,drive=disk,serial=perpendicular,bootindex=1",
            "-drive", "if=none,id=bootstrap,media=cdrom,readonly=on",
            "-device", "usb-bot,id=usbcd,bus=xhci.0", "-device", "scsi-cd,drive=bootstrap,bus=usbcd.0",
            "-chardev", "socket,id=tpmchar,path=\(tpmSocket)", "-tpmdev", "emulator,id=tpm,chardev=tpmchar",
            "-device", native == nil && c.dynamicMemory == nil ? "tpm-tis-device,tpmdev=tpm,ppi=off":"tpm-tis-device,tpmdev=tpm",
            "-display", nativeGraphicsEnabled ? "egl-headless,gl=es":"none", "-vnc", "unix:\(desktopSocket)",
            "-qmp", "unix:\(controlSocket),server=on,wait=off",
            "-monitor", "none", "-serial", "file:\(directory.path)/serial.log", "-rtc", "base=localtime"
        ]
        if nativeGraphicsEnabled {
            let bootDisplay=primary.map {NSSize(width:$0.frame.width*$0.scale,height:$0.frame.height*$0.scale)}
                ?? NSSize(width:1280,height:800)
            let scale=min(1,4096/bootDisplay.width,4096/bootDisplay.height,sqrt(8_388_608/(bootDisplay.width*bootDisplay.height)))
            let fallback=NSSize(width:max(640,(bootDisplay.width*scale).rounded()),height:max(480,(bootDisplay.height*scale).rounded()))
            // Prepare the actual desktop window before launching QEMU so
            // Windows sees its raster when it initializes the virtual monitor.
            try? prepareDesktopWindow()
            desktopBootMode=desktop?.viewport?.mode
            let initialDisplay=desktopBootMode ?? fallback
            let venus=native?.supportsVenus == true ? ",venus=on":""
            arguments += ["-device","virtio-ramfb-gl,id=display0,addr=0x8,disable-legacy=on,neptune=on\(venus),blob=on,hostmem=512M,max_outputs=1,xres=\(Int(initialDisplay.width)),yres=\(Int(initialDisplay.height))"]
        }else{arguments += ["-device","ramfb"]}
        if let memory=c.dynamicMemory {
            let index=arguments.firstIndex(of:"-m")!+1
            arguments[index]="\(c.memoryMiB)M,slots=2,maxmem=\(c.memoryMiB+memory.hotplugMiB)M"
            arguments += ["-device","virtio-balloon-pci,id=balloon0,deflate-on-oom=on",
                "-object","memory-backend-ram,id=vmemram,size=\(memory.hotplugMiB)M",
                "-device","virtio-mem-pci,id=vmem0,memdev=vmemram,requested-size=0,block-size=2M,dynamic-memslots=off"]
        }
        if native?.supportsCheckpoint == true {
            arguments += ["-global","nvme.x-perp-checkpoint=on"]
        }
        if resuming {arguments += ["-incoming","defer","-S"]}
        var launchEnvironment=native?.environment(directory:displayDirectory,session:session,primary:primary)
        // Keep the PCI identity Windows already uses for its 3D driver.
        // The VM attaches a single display device in either legacy configuration.
        if native != nil {launchEnvironment?["PERP_VIRTIO_MIXED_DISPLAYS"]=configuration.mixedDisplays == true ? "1":"0"}
        // The qualified runtime gates its small PCI window on both flags,
        // including with fixed RAM. Memory devices still follow dynamicMemory.
        if c.dynamicMemory != nil || native != nil {
            launchEnvironment=(launchEnvironment ?? [:]).merging(["PERP_HVF_BALLOON_RECLAIM":"1","PERP_HVF_VIRTIO_MEM":"1"]){_,new in new}
        }
        machine = try launch("qemu-system-aarch64",arguments,log:"qemu.log",executable:native?.executable,
            environment:launchEnvironment)
        let endpoint=nativeGraphicsEnabled ? NativeDisplayEndpoint(socketPath:displayDirectory.appendingPathComponent("native-display.sock").path,
            serverPID:machine!.processIdentifier,expectedUID:getuid(),sessionHi:UInt64(session.prefix(16),radix:16)!,sessionLo:UInt64(session.suffix(16),radix:16)!,epoch:1):nil
        let state=DesktopLaunch(machineID:c.id,pid:machine!.processIdentifier,socket:desktopSocket,native:endpoint,
            fileSharing:"smb")
        let launchFile=directory.appendingPathComponent("desktop-launch.json")
        try JSONEncoder().encode(state).write(to:launchFile,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:launchFile.path)
        let companion=tpm
        machine?.terminationHandler={_ in
            if companion?.isRunning==true{companion?.terminate()}
        }
        let readyDeadline=Date().addingTimeInterval(4)
        while Date()<readyDeadline {
            if machine?.isRunning != true {
                if tpm?.isRunning==true{tpm?.terminate()}
                throw CocoaError(.executableRuntimeMismatch,userInfo:[NSLocalizedDescriptionKey:L("Windows could not start. See qemu.log in the machine folder.")])
            }
            if FileManager.default.fileExists(atPath:controlSocket),case .running(let pid)=await observedState() {
                if resuming {
                    do {
                        try await Task.detached {try await saved.resume(pid:pid)}.value
                    } catch {
                        guard let resumeBackup, saved.exists, let process=machine,
                              process.processIdentifier == pid, let companion else { throw error }
                        let deadline=ContinuousClock.now.advanced(by:.seconds(5))
                        while (process.isRunning || companion.isRunning), ContinuousClock.now < deadline {
                            try await Task.sleep(for:.milliseconds(50))
                        }
                        guard !process.isRunning, !companion.isRunning,
                              machine === process, tpm === companion,
                              await observedState() == .stopped, saved.exists,
                              try saved.restoreAfterFailedLoad(resumeBackup), retryLoad else { throw error }
                        try await start(retryLoad: false)
                    }
                }
                return
            }
            try await Task.sleep(for:.milliseconds(30))
        }
        // A live VM can take longer on its first launch. The guest connection
        // and desktop retry report readiness; do not label a slow boot failed.
        guard machine?.isRunning == true else {
            throw CocoaError(.executableNotLoadable,userInfo:[NSLocalizedDescriptionKey:L("Windows stopped while starting.")])
        }
        if resuming {
            throw MachineSettings.failure(L("Il runtime non ha aperto il canale di ripresa di Windows."))
        }
    }

    private func stopPreviousTPM(socket:String,vm:URL) async throws {
        guard let text=try? String(contentsOf:directory.appendingPathComponent("swtpm.pid"),encoding:.utf8),let pid=Int32(text),kill(pid,0) == 0 else{return}
        let inspect=Process();inspect.executableURL=URL(fileURLWithPath:"/bin/ps");inspect.arguments=["-p",String(pid),"-o","command="]
        let pipe=Pipe();inspect.standardOutput=pipe;try inspect.run()
        let command=String(data:pipe.fileHandleForReading.readDataToEndOfFile(),encoding:.utf8) ?? "";inspect.waitUntilExit()
        guard command.contains(socket),command.contains(vm.path+"/tpm") else{throw CocoaError(.executableRuntimeMismatch,userInfo:[NSLocalizedDescriptionKey:L("The saved TPM process does not belong to this machine.")])}
        kill(pid,SIGTERM)
        let deadline=Date().addingTimeInterval(3)
        while kill(pid,0) == 0,Date()<deadline {try await Task.sleep(for:.milliseconds(30))}
        guard kill(pid,0) != 0 else{throw CocoaError(.executableRuntimeMismatch,userInfo:[NSLocalizedDescriptionKey:L("The virtual TPM is still stopping.")])}
    }
    private func launch(_ name: String, _ arguments: [String], log: String,executable:URL?=nil,environment:[String:String]?=nil) throws -> Process {
        let process = Process()
        process.executableURL=executable ?? runtime.appendingPathComponent(name)
        if let environment {
            var inherited=ProcessInfo.processInfo.environment
            for name in ["PERP_PRIMARY_MONITOR_WIDTH_MM","PERP_PRIMARY_MONITOR_HEIGHT_MM","PERP_PRIMARY_MONITOR_ID","PERP_WGC_EXPORT_SOCKET"] {
                inherited.removeValue(forKey:name)
            }
            process.environment=inherited.merging(environment){_,new in new}
        }
        process.arguments = arguments
        let logURL = directory.appendingPathComponent(log)
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions:0o600])
        }
        let output = try FileHandle(forWritingTo: logURL)
        try output.seekToEnd()
        process.standardOutput = output; process.standardError = output
        try process.run()
        try Data(String(process.processIdentifier).utf8).write(to: directory.appendingPathComponent(name + ".pid"), options: .atomic)
        return process
    }
}

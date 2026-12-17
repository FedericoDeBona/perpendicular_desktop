import AppKit
import SwiftUI

enum VMMemoryOverview:Equatable {
    case off,waiting,unavailable
    case fixed(assignedMiB:UInt64)
    case dynamic(assignedMiB:UInt64,reusableMiB:UInt64,discardedMiB:UInt64)
}

@MainActor
final class ApplicationModel:NSObject,NSApplicationDelegate,NSMenuItemValidation,ObservableObject {
    @Published private(set) var interfaceLanguage=InterfaceLanguage.selected
    @Published private(set) var launcherAppearance=LauncherAppearance(rawValue:UserDefaults.standard.string(forKey:"LauncherAppearance") ?? "system") ?? .system
    @Published private(set) var status=L("In attesa di Windows…")
    @Published private(set) var displayStatus=L("In attesa dello schermo Windows…")
    @Published private(set) var connected=false
    @Published private(set) var machineState:MachineRuntimeState = .unreachable(nil)
    @Published private(set) var machineOperation:MachineOperation?
    @Published private(set) var launcherNotice:String?
    @Published private(set) var vmSettings:MachineSettings?
    @Published private(set) var currentVMSettings:MachineSettings?
    @Published private(set) var settingsPending=false
    @Published private(set) var settingsNotice:String?
    @Published private(set) var settingsFailed=false
    @Published private(set) var vmMemoryOverview:VMMemoryOverview = .unavailable
    @Published private(set) var folderIntegrationStatus=L("Le cartelle saranno preparate quando Windows sarà collegato.")
    @Published private(set) var folderIntegrationBusy=false
    @Published private(set) var folderIntegrationFailed=false
    @Published private var restarting=false

    private var machineStateTask:Task<Void,Never>?
    private var machineStateRevision=UUID()
    private var quitSheet:QuitSheet?
    private var statusItem:NSStatusItem?
    private var window:NSWindow!
    private var standby:NSHostingView<Launcher>!
    private var settingsButton:NSButton?
    private let settingsPopover=NSPopover()
    private var localizedMenuItems:[(NSMenuItem,String)]=[]
    private var localizedMenus:[(NSMenu,String)]=[]
    private var titlebarButtons:[(NSButton,String)]=[]
    private var machine:VirtualMachineController!
    private var bridge:GuestBridge!
    private var memoryController:RuntimeMemoryController?
    private var cpuController:RuntimeCPUController?
    let network=NetworkSettings()
    private let folderIntegration=SharedFolderIntegration()
    private var localControl:MacLocalControl?
    private var guestCapabilities:[String:Bool]=[:]
    private var displayEpoch:String?
    private var displayConfigurable=false
    private var displayReadTask:Task<Void,Never>?
    private var launcherDisplays:[[String:Any]]=[]
    private struct DesktopDisplayTarget:Equatable {
        let size:NSSize
        let dpi:Int?
    }
    private var desktopViewport:DesktopViewport?
    private var desktopConfirmed=NSSize.zero
    private var desktopConfirmedDPI:Int?
    private var desktopResizeTask:Task<Void,Never>?
    private var desktopReadRequest:UUID?
    private var desktopReadAgain=false
    private var desktopResizeRequest:UUID?
    private var desktopResizeChangedAt:TimeInterval=0
    private var desktopResizeReport:[String:Any]=[:]
    private var desktopFailedTarget:DesktopDisplayTarget?
    private var awaitingInitialGuest=false
    private var guestContactEstablished=false
    private var readyToQuit=false

    func applicationDidFinishLaunching(_ notification:Notification){
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:960,height:640),
            styleMask:[.titled,.closable,.resizable,.miniaturizable],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.contentMinSize=NSSize(width:520,height:380)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.acceptsMouseMovedEvents=true
        self.window=window
        addTitlebarControls(to:window)
        standby=NSHostingView(rootView:Launcher(model:self))
        standby.sizingOptions=[]
        showStandby()
        window.center()
        do{
            let directory:URL
            if let path=ProcessInfo.processInfo.environment["PERPENDICULAR_MACHINE_DIRECTORY"] ?? Bundle.main.object(forInfoDictionaryKey:"PerpendicularMachineDirectory") as? String {
                guard path.hasPrefix("/") else{throw CocoaError(.fileReadInvalidFileName)}
                directory=URL(fileURLWithPath:path,isDirectory:true)
            }else{directory=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Perpendicular Memory IoT")}
            let runtime:URL
            if let override=ProcessInfo.processInfo.environment["PERPENDICULAR_RUNTIME"] {runtime=URL(fileURLWithPath:override)}
            else {runtime=try RuntimeStore.prepare(contents:Bundle.main.bundleURL.appendingPathComponent("Contents"),directory:directory)}
            machine=try VirtualMachineController(directory:directory,runtime:runtime)
            DesktopWindow.restoreFrame(of:window,key:"DesktopModeFrame.\(machine.configuration.id)")
            bridge=try GuestBridge(port:machine.configuration.guestPort,token:machine.configuration.token)
            configureMachineControllers();loadVMSettings()
            bridge.onConnection={ [weak self] value in
                guard let self else{return};self.connected=value;self.status=value ? L("Windows connected"):L("Reconnecting to Windows…")
                self.machine?.desktopCursorConnectionChanged()
                if value {self.awaitingInitialGuest=false;self.guestContactEstablished=true}
                if !value {
                    self.folderIntegration.cancel()
                    self.network.connectionChanged(false)
                    self.folderIntegrationStatus=L("Le cartelle saranno preparate quando Windows sarà collegato.")
                    self.folderIntegrationFailed=false;self.folderIntegrationBusy=false
                    self.desktopResizeTask?.cancel();self.desktopResizeTask=nil
                    self.displayReadTask?.cancel();self.displayReadTask=nil
                    self.desktopReadRequest=nil;self.desktopReadAgain=false
                    self.machine?.finishDesktopResolution()
                    self.desktopResizeRequest=nil;self.desktopFailedTarget=nil
                    self.desktopConfirmed = .zero;self.desktopConfirmedDPI=nil
                    self.guestCapabilities=[:];self.displayEpoch=nil;self.displayConfigurable=false
                    self.launcherDisplays=[]
                    self.displayStatus=L("In attesa dello schermo Windows…")
                }
                if value {
                    if ProcessInfo.processInfo.environment["PERPENDICULAR_AUDIT"] == "1" {self.bridge.command("diagnostics",timeout:.seconds(35)){result in
                        if case .success(let reply)=result,let data=try? JSONSerialization.data(withJSONObject:reply["value"] ?? [:],options:[.prettyPrinted,.sortedKeys]){
                            let report=directory.appendingPathComponent("guest-diagnostics.json")
                            try? data.write(to:report,options:.atomic)
                            try? FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:report.path)
                            try? FileManager.default.removeItem(at:directory.appendingPathComponent("guest-diagnostics-error.txt"))
                        }else if case .failure(let error)=result{
                            try? Data(error.localizedDescription.utf8).write(to:directory.appendingPathComponent("guest-diagnostics-error.txt"),options:.atomic)
                        }
                    }}
                }
            }
            bridge.onPacket={ [weak self] packet in self?.receive(packet) }
            do {
                localControl=try MacLocalControl(directory:directory.appendingPathComponent("Control")){[weak self] data,reply in
                    guard let self else{return}
                    self.localControlRequest(data,reply:reply)
                }
            }catch{
                try? FileHandle.standardError.write(contentsOf:Data(("Local control unavailable: "+error.localizedDescription+"\n").utf8))
            }
        }catch{status=error.localizedDescription;launcherNotice=L("Windows non può essere avviato. %@",error.localizedDescription)}
        installMenus()
        installMenuBarItem()
        showMainWindow()
        startMachineObservation()
        if machine?.checkpoint.exists == true {showWindows()}
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool{false}
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool)->Bool{showMainWindow();return false}
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply {
        if readyToQuit {return .terminateNow}
        guard let machine else{return .terminateNow}
        guard machineOperation == nil,!restarting,window.attachedSheet == nil else{return .terminateCancel}
        machineStateRevision=UUID();machineOperation = .quitting
        // Defer termination only for the state query. Release AppKit's quit
        // request before presenting the sheet or starting a checkpoint.
        Task{@MainActor [self] in
            let state=await machine.observedState()
            acceptMachineState(state)
            sender.reply(toApplicationShouldTerminate:state == .stopped)
            switch state {
            case .stopped:return
            case .unreachable:
                quitFailed(L("Impossibile uscire in sicurezza"),L("Lo spegnimento di Windows non è confermato. Controlla il desktop Windows."))
            case .running(let pid):
                let saveAvailable=machine.supportsCheckpoint && !machine.checkpoint.exists
                showQuitSheet().choose(canSave:saveAvailable){[weak self] choice in
                    guard let self,self.machineOperation == .quitting else{return}
                    self.machineOperation=nil
                    switch choice {
                    case .save:self.saveSessionAndQuit()
                    case .shutdown,.force:self.stopWindows(machine,pid:pid,force:choice == .force,quit:true)
                    case .cancel:self.dismissQuitSheet()
                    }
                }
            }
        }
        return .terminateLater
    }

    private func showQuitSheet()->QuitSheet {
        if let quitSheet {return quitSheet}
        settingsPopover.performClose(nil)
        raiseWindow()
        let sheet=QuitSheet(window:window)
        quitSheet=sheet
        return sheet
    }

    private func dismissQuitSheet(){
        quitSheet?.dismiss()
        quitSheet=nil
    }

    private func finishQuit(){
        // AppKit can refuse termination while a document sheet is attached.
        quitSheet?.dismiss { [self] in
            quitSheet=nil
            acceptMachineState(.stopped)
            machineOperation=nil
            readyToQuit=true
            NSApp.terminate(self)
        }
    }

    private func quitFailed(_ title:String,_ detail:String){
        dismissQuitSheet()
        machineOperation=nil
        launcherNotice=title+" "+detail
        let alert=NSAlert()
        alert.messageText=title
        alert.informativeText=detail
        _=alert.runModal()
    }

    private func menuCommand(_ key:String,_ action:Selector?,shortcut:String="",target:AnyObject?=nil)->NSMenuItem {
        let item=NSMenuItem(title:L(key),action:action,keyEquivalent:shortcut)
        item.target=target
        localizedMenuItems.append((item,key))
        return item
    }
    private func installMenus(){
        let main=NSMenu()
        let appItem=NSMenuItem()
        let menu=NSMenu()
        appItem.submenu=menu;main.addItem(appItem)
        menu.addItem(menuCommand("Mostra Perpendicular",#selector(showMainWindow),shortcut:"l",target:self))
        menu.addItem(menuCommand("Impostazioni…",#selector(showSettings),shortcut:",",target:self))
        menu.addItem(menuCommand("Apri desktop Windows",#selector(showWindows),shortcut:"d",target:self))
        let display=menuCommand("Display",nil)
        let displayMenu=NSMenu()
        display.submenu=displayMenu;menu.addItem(display)
        for (profile,key) in [("standard","Standard"),("native3D","Experimental 3D")] {
            let item=menuCommand(key,#selector(selectDisplay(_:)),target:self)
            item.representedObject=profile
            displayMenu.addItem(item)
        }
        displayMenu.addItem(.separator())
        displayMenu.addItem(menuCommand("Recovery Display",#selector(toggleRecoveryDisplay),target:self))
        menu.addItem(menuCommand("Salva stato e chiudi",#selector(saveSessionAndQuit),target:self))
        menu.addItem(menuCommand("Spegni Windows",#selector(shutdownWindows),target:self))
        menu.addItem(menuCommand("Arresta Windows forzatamente…",#selector(forceStopWindows),target:self))
        menu.addItem(.separator())
        menu.addItem(menuCommand("Nascondi Perpendicular",#selector(NSApplication.hide(_:)),shortcut:"h"))
        menu.addItem(menuCommand("Quit",#selector(NSApplication.terminate(_:)),shortcut:"q"))
        NSApp.mainMenu=main

        let editItem=NSMenuItem();main.addItem(editItem)
        let edit=NSMenu(title:L("Edit"));editItem.submenu=edit
        localizedMenus.append((edit,"Edit"))
        edit.addItem(menuCommand("Cut",#selector(NSText.cut(_:)),shortcut:"x"))
        edit.addItem(menuCommand("Copy",#selector(NSText.copy(_:)),shortcut:"c"))
        edit.addItem(menuCommand("Paste",#selector(NSText.paste(_:)),shortcut:"v"))
        edit.addItem(menuCommand("Select All",#selector(NSText.selectAll(_:)),shortcut:"a"))
        let windowItem=NSMenuItem();main.addItem(windowItem)
        let windowMenu=NSMenu(title:L("Window"));windowItem.submenu=windowMenu;NSApp.windowsMenu=windowMenu
        localizedMenus.append((windowMenu,"Window"))
        windowMenu.addItem(menuCommand("Schermo intero",#selector(NSWindow.toggleFullScreen(_:))))
        windowMenu.addItem(menuCommand("Minimize",#selector(NSWindow.performMiniaturize(_:)),shortcut:"m"))
        windowMenu.addItem(menuCommand("Close",#selector(closeCurrentWindow),shortcut:"w",target:self))
    }
    private func installMenuBarItem(){
        let item=NSStatusBar.system.statusItem(withLength:NSStatusItem.squareLength)
        item.autosaveName="PerpendicularStatusItem"
        let image=NSImage(systemSymbolName:WindowsIcon.systemName,accessibilityDescription:"Perpendicular")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize:16,weight:.regular))
        image?.isTemplate=true
        item.button?.image=image
        item.button?.toolTip="Perpendicular"
        item.button?.setAccessibilityLabel("Perpendicular")
        item.button?.setAccessibilityIdentifier("perpendicular-menu-bar")
        let menu=NSMenu(title:"Perpendicular")
        menu.addItem(menuCommand("Apri",#selector(showWindows),target:self))
        menu.addItem(menuCommand("Salva stato e chiudi",#selector(saveSessionAndQuit),target:self))
        menu.addItem(menuCommand("Spegni",#selector(shutdownWindows),target:self))
        menu.addItem(menuCommand("Forza spegnimento",#selector(forceStopWindows),target:self))
        item.menu=menu
        statusItem=item
    }
    private func showStandby(){
        window.contentView=standby
        window.title="Perpendicular"
        window.backgroundColor = .windowBackgroundColor
    }
    private func raiseWindow(){
        if window.isMiniaturized {window.deminiaturize(nil)}
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
    @objc func showMainWindow(){
        raiseWindow()
        if machineState.pid != nil,machine?.desktopState["visible"] as? Bool != true {
            showWindows()
        }
    }
    private func addTitlebarControls(to window:NSWindow){
        let settings=titlebarButton(symbol:"gearshape",label:"Impostazioni",id:"window-settings",action:#selector(showSettings))
        let power=titlebarButton(symbol:"power",label:"Alimentazione Windows",id:"window-power",action:#selector(showPowerMenu(_:)))
        settingsButton=settings
        let container=NSView(frame:NSRect(x:0,y:0,width:72,height:26))
        let controls=NSStackView(views:[settings,power])
        controls.orientation = .horizontal
        controls.spacing=4
        controls.translatesAutoresizingMaskIntoConstraints=false
        container.addSubview(controls)
        NSLayoutConstraint.activate([
            controls.centerYAnchor.constraint(equalTo:container.centerYAnchor),
            controls.trailingAnchor.constraint(equalTo:container.trailingAnchor,constant:-8)
        ])
        let accessory=NSTitlebarAccessoryViewController()
        accessory.view=container
        accessory.layoutAttribute = .right
        window.addTitlebarAccessoryViewController(accessory)
    }
    private func titlebarButton(symbol:String,label:String,id:String,action:Selector)->NSButton {
        let title=L(label)
        let icon=NSImage(systemSymbolName:symbol,accessibilityDescription:title)!
        let image=icon.withSymbolConfiguration(.init(pointSize:16,weight:.regular)) ?? icon
        let button=NSButton(image:image,target:self,action:action)
        button.isBordered=false
        button.setButtonType(.momentaryChange)
        button.toolTip=title
        button.setAccessibilityLabel(title)
        button.setAccessibilityIdentifier(id)
        button.widthAnchor.constraint(equalToConstant:28).isActive=true
        button.heightAnchor.constraint(equalToConstant:26).isActive=true
        titlebarButtons.append((button,label))
        return button
    }
    @objc func showSettings(){
        raiseWindow()
        if settingsPopover.isShown {settingsPopover.performClose(nil);return}
        guard let button=settingsButton,button.window === window else{return}
        settingsPopover.behavior = .transient
        settingsPopover.contentSize=NSSize(width:500,height:430)
        let content=MachineSettingsPanel(model:self)
        settingsPopover.contentViewController=NSHostingController(rootView:content)
        settingsPopover.show(relativeTo:button.bounds,of:button,preferredEdge:.minY)
    }
    @objc private func showPowerMenu(_ sender:NSButton){
        let menu=NSMenu()
        func add(_ title:String,_ action:Selector){
            let item=menu.addItem(withTitle:title,action:action,keyEquivalent:"")
            item.target=self
        }
        let currentStatus=launcherWindowsStatus
        let state=NSMenuItem(title:currentStatus.title,action:nil,keyEquivalent:"")
        state.toolTip=currentStatus.detail
        menu.addItem(state)
        menu.addItem(.separator())
        if machineState == .stopped {add(L("Avvia Windows"),#selector(showWindows))}
        else {
            add(L("Salva stato e chiudi"),#selector(saveSessionAndQuit))
            add(L("Spegni Windows"),#selector(shutdownWindows))
            add(L("Arresta Windows forzatamente…"),#selector(forceStopWindows))
        }
        menu.popUp(positioning:nil,at:NSPoint(x:0,y:sender.bounds.maxY),in:sender)
    }
    @objc func closeCurrentWindow(){
        if NSApp.sendAction(NSSelectorFromString("closeDocument:"),to:nil,from:self){return}
        window.performClose(nil)
    }
    func applicationWillTerminate(_ notification:Notification){network.stop();machineStateTask?.cancel();memoryController?.stop();localControl?.stop();machine?.closeDesktop()}
    var desktopAvailable:Bool {machine != nil}
    var canStopWindows:Bool {machine != nil && machineState.pid != nil && machineOperation == nil && !restarting}
    var canSaveSession:Bool {
        guard case .running=machineState,let machine else{return false}
        return canStopWindows && machine.supportsCheckpoint && !machine.checkpoint.exists
    }
    func setInterfaceLanguage(_ value:InterfaceLanguage){
        guard value != interfaceLanguage else{return}
        UserDefaults.standard.set(value.rawValue,forKey:InterfaceLanguage.preferenceKey)
        interfaceLanguage=value
        for (menu,key) in localizedMenus {menu.title=L(key)}
        for (item,key) in localizedMenuItems {item.title=L(key)}
        for (button,key) in titlebarButtons {
            let label=L(key)
            button.toolTip=label
            button.setAccessibilityLabel(label)
        }
        machine?.refreshDesktopTitle()
    }
    func setLauncherAppearance(_ value:LauncherAppearance){
        launcherAppearance=value
        UserDefaults.standard.set(value.rawValue,forKey:"LauncherAppearance")
    }
    var canOpenDesktop:Bool {desktopAvailable && machineOperation == nil && !restarting}
    var launcherWindowsStatus:LauncherWindowsStatus {
        let running:Bool?
        switch machineState {case .stopped:running=false;case .running:running=true;case .unreachable:running=nil}
        let warning:(title:String,detail:String)?
        if let launcherNotice {warning=(L("Avviso"),launcherNotice)}
        else if folderIntegrationFailed {warning=(L("Cartelle non collegate"),folderIntegrationStatus)}
        else {warning=nil}
        return .resolve(running:running,operation:machineOperation,restarting:restarting,connected:connected,
                        awaitingGuest:awaitingInitialGuest,contactEstablished:guestContactEstablished,warning:warning)
    }
    private var machineStateLabel:String {
        if let machineOperation {return machineOperation.title}
        switch machineState {
        case .stopped:return L("Windows spento")
        case .running:return connected ? L("Windows acceso e collegato"):L("Windows acceso · collegamento in attesa")
        case .unreachable:return L("Stato Windows non verificabile")
        }
    }
    private func acceptMachineState(_ state:MachineRuntimeState){
        let changed=machineState != state
        if changed {machineState=state}
        let memory=readMemoryOverview(for:state)
        let memoryChanged=vmMemoryOverview != memory
        if memoryChanged {vmMemoryOverview=memory}
        PipelineTrace.record("ui-state-poll","memory",["published":memoryChanged])
        if state == .stopped,changed {
            awaitingInitialGuest=false;guestContactEstablished=false
            bridge?.disconnect()
            machine?.closeDesktop();showStandby();status=L("Windows spento")
            launcherDisplays=[];displayStatus=L("Windows spento")
        }else if case .running=state,!connected {
            if changed {displayStatus=L("In attesa dello schermo Windows…")}
            status=L("Windows acceso · collegamento in attesa")
        }
        if changed,state.pid != nil,window.isVisible,machineOperation == nil,!restarting,
           machine?.desktopState["visible"] as? Bool != true {showWindows()}

    }
    private func startMachineObservation(){
        machineStateTask=Task{@MainActor [weak self] in
            while !Task.isCancelled {
                if let self,let machine=self.machine,self.machineOperation == nil,!self.restarting {
                    let revision=self.machineStateRevision
                    let state=await machine.observedState()
                    if !Task.isCancelled,self.machine === machine,self.machineStateRevision == revision,
                       self.machineOperation == nil,!self.restarting {
                        self.acceptMachineState(state)
                        self.cpuController?.observe(pid:state.pid,eligible:self.connected && self.machine?.desktopState["visible"] as? Bool != true)
                    }
                }
                do {try await Task.sleep(for:.seconds(2))}catch{return}
            }
        }
    }
    private func readMemoryOverview(for state:MachineRuntimeState)->VMMemoryOverview {
        switch state {
        case .stopped:return .off
        case .unreachable:return .unavailable
        case .running:break
        }
        guard let machine else{return .unavailable}
        guard machine.configuration.dynamicMemory != nil else {
            return .fixed(assignedMiB:UInt64(machine.configuration.memoryMiB))
        }
        guard connected,let measured=memoryController?.state else{return .waiting}
        if measured["error"] != nil {return .unavailable}
        guard measured["ready"] as? Bool == true,
              let assigned=measured["actualMiB"] as? UInt64,
              let reusable=measured["reusableBytes"] as? UInt64,
              let discarded=measured["discardedBytes"] as? UInt64 else{return .waiting}
        return .dynamic(assignedMiB:assigned,reusableMiB:reusable/1_048_576,discardedMiB:discarded/1_048_576)
    }
    private func configureMachineControllers(){
        machine.desktopHost=window
        cpuController=RuntimeCPUController(machine:machine)
        machine.beforeDesktop={ [weak cpuController] in try await cpuController?.requireInteractive() }
        network.configure(machine:machine,bridge:bridge,guestBusy:{[weak self] in self?.folderIntegrationBusy ?? true})
        memoryController?.stop();memoryController=nil;vmMemoryOverview = .waiting
        machine.desktopClipboardBridge=bridge
        machine.onDesktopSize={ [weak self] viewport in
            guard let self else{return}
            if self.desktopViewport != viewport {self.desktopFailedTarget=nil}
            self.desktopViewport=viewport
            self.scheduleDesktopResize()
        }
        if let configuration=machine.configuration.dynamicMemory,let bridge {
            memoryController=RuntimeMemoryController(machine:machine,bridge:bridge,configuration:configuration){[weak self] in
                guard let self,NSApp.isActive,!NSApp.isHidden else{return false}
                return self.machine?.desktopState["visible"] as? Bool == true
            }
            network.connectionChanged(guestCapabilities["execute"] == true)
            memoryController?.guestReady=guestCapabilities["memoryStatus"] == true
            memoryController?.start()
        }
    }
    func prepareSharedFolders(){
        guard connected,guestCapabilities["execute"] == true,let machine else{return}
        guard machine.usesSMBFolders else {
            folderIntegrationStatus=L("Le cartelle passeranno al nuovo collegamento al prossimo avvio di Windows.")
            return
        }
        folderIntegration.apply(exports:machine.configuration.folderExports,bridge:bridge,directory:machine.directory){[weak self] text,failed,busy in
            self?.folderIntegrationStatus=text;self?.folderIntegrationFailed=failed;self?.folderIntegrationBusy=busy
        }
    }
    private func loadVMSettings(){
        guard let machine else{return}
        currentVMSettings=machine.configuration.settings
        do {
            var pending=try MachineSettingsStore.pending(in:machine.directory,machineID:machine.configuration.id)
            if pending == nil,machine.configuration.sharedFolders == nil,var defaults=currentVMSettings {
                defaults.sharedFolderSelection=Dictionary(uniqueKeysWithValues:SharedFolderKind.allCases.map{($0.rawValue,true)})
                defaults.useAutomaticMemoryPolicy()
                try MachineSettingsStore.save(defaults,in:machine.directory,machineID:machine.configuration.id,current:machine.configuration.settings,forcePending:true)
                pending=defaults
            }
            vmSettings=pending ?? currentVMSettings;settingsPending=pending != nil
        }catch {
            vmSettings=currentVMSettings;settingsPending=false
            settingsFailed=true;settingsNotice=error.localizedDescription
        }
    }
    var canEditVMSettings:Bool {
        machine != nil && machineState == .stopped && machineOperation == nil &&
        !restarting && machine?.checkpoint.exists != true
    }
    func saveVMSettings(_ requested:MachineSettings){
        guard canEditVMSettings,let machine else{return}
        do {
            var settings=requested;settings.useAutomaticMemoryPolicy()
            try MachineSettingsStore.save(settings,in:machine.directory,machineID:machine.configuration.id,current:machine.configuration.settings,forcePending:machine.configuration.sharedFolders == nil)
            loadVMSettings();settingsFailed=false
            settingsNotice=nil
            machineOperation = .settings
            Task{@MainActor [weak self] in
                guard let self else{return}
                defer{self.machineOperation=nil}
                do {_ = try await self.prepareMachineForStart()}
                catch{self.settingsFailed=true;self.settingsNotice=error.localizedDescription}
            }
        }catch{settingsFailed=true;settingsNotice=error.localizedDescription}
    }
    private func prepareMachineForStart()async throws->VirtualMachineController {
        let previous=machine!
        let next=try await previous.applyingPendingSettings()
        if next !== previous {
            previous.closeDesktop();machine=next
            configureMachineControllers();loadVMSettings()
            settingsNotice=nil;settingsFailed=false
        }
        return next
    }
    @objc func forceStopWindows(){
        guard canStopWindows,let machine,let pid=machineState.pid else{return}
        let alert=NSAlert();alert.alertStyle = .warning
        alert.messageText=L("Arrestare forzatamente Windows?")
        alert.informativeText=L("Windows e tutte le sue app verranno interrotti immediatamente. Le modifiche non salvate possono andare perse. Usa Spegni Windows per una chiusura normale.")
        alert.addButton(withTitle:L("Annulla"))
        alert.addButton(withTitle:L("Arresta Windows")).hasDestructiveAction=true
        settingsPopover.performClose(nil)
        raiseWindow()
        alert.beginSheetModal(for:window){[weak self] response in
            guard response == .alertSecondButtonReturn else{return}
            self?.stopWindows(machine,pid:pid,force:true,quit:false)
        }
    }
    private func stopWindows(_ machine:VirtualMachineController,pid:Int32,force:Bool,quit:Bool){
        guard self.machine === machine,machineState.pid == pid,machineOperation == nil,!restarting else{return}
        let operation:MachineOperation=force ? .forcingStop:.shutdown
        machineStateRevision=UUID();machineOperation=operation;launcherNotice=nil
        if quit {showQuitSheet().progress(operation)}
        Task{@MainActor in
            var commandError:Error?
            do {
                if force {try await machine.forceStop(expectedPID:pid)}
                else {try await machine.shutdown(expectedPID:pid)}
            }catch {commandError=error}
            var actual=await machine.observedState()
            let deadline=ContinuousClock.now.advanced(by:.seconds(force ? 10:45))
            while commandError == nil,actual != .stopped,ContinuousClock.now<deadline {
                try? await Task.sleep(for:.milliseconds(250));actual=await machine.observedState()
            }
            acceptMachineState(actual)
            machineOperation=nil
            if actual == .stopped {
                if quit {finishQuit()}
            }else if quit {
                quitFailed(L("Impossibile uscire in sicurezza"),commandError?.localizedDescription ?? L("Lo spegnimento di Windows non è confermato. Controlla il desktop Windows."))
            }else {
                launcherNotice=L("L’arresto di Windows non è confermato. %@",commandError?.localizedDescription ?? L("Il processo è ancora attivo."))
            }
        }
    }
    @objc func showWindows(){
        guard machine != nil,machineOperation == nil,!restarting else{return}
        desktopFailedTarget=nil;launcherNotice=nil
        machineStateRevision=UUID()
        if machine?.checkpoint.exists == true {machineOperation = .resumingSession}
        else {machineOperation=machineState == .stopped ? .starting:.opening}
        Task{@MainActor [weak self] in
            guard let self else{return};defer{self.machineOperation=nil}
            do {
                let machine=try await self.prepareMachineForStart()
                if await machine.observedState() == .stopped {
                    self.awaitingInitialGuest=true;self.guestContactEstablished=false
                }
                try await machine.showDesktop()
                self.acceptMachineState(await machine.observedState())
            }
            catch {self.launcherNotice=L("Non riesco ad aprire il desktop Windows. %@",error.localizedDescription);self.raiseWindow()}
        }
    }
    @objc func shutdownWindows(){
        guard canStopWindows,let machine else{return}
        machineStateRevision=UUID();machineOperation = .shutdown;launcherNotice=nil
        Task{@MainActor [weak self] in
            guard let self else{return};defer{self.machineOperation=nil}
            do {try await machine.shutdown();self.acceptMachineState(await machine.observedState())}
            catch {self.launcherNotice=L("Non riesco a richiedere lo spegnimento. %@",error.localizedDescription)}
        }
    }

    private func refreshHiddenStart() async -> Bool {
        guard bridge.connected, guestCapabilities["execute"] == true,
              let url = Bundle.main.url(forResource:"refresh-hidden-start",withExtension:"ps1"),
              let script = try? String(contentsOf:url, encoding:.utf8),
              let data = script.data(using:.utf16LittleEndian) else { return false }
        let args = ["-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-EncodedCommand", data.base64EncodedString()]
        let values:[String:Any] = [
            "executable": #"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"#,
            "args": args, "timeoutSeconds": 6
        ]
        return await withCheckedContinuation { continuation in
            bridge.command("execute", values, timeout:.seconds(8)) { response in
                guard case .success(let reply) = response, let result = reply["value"] as? [String:Any],
                      result["exitCode"] as? Int == 0, let output = result["stdout"] as? String else {
                    continuation.resume(returning:false)
                    return
                }
                continuation.resume(returning:output.trimmingCharacters(in:.whitespacesAndNewlines) == "released")
            }
        }
    }

    @objc private func saveSessionAndQuit(){
        guard canSaveSession,let machine,let pid=machineState.pid else{dismissQuitSheet();return}
        showQuitSheet().progress(.savingSession)
        machineStateRevision=UUID();machineOperation = .savingSession;launcherNotice=nil
        desktopResizeTask?.cancel();desktopResizeTask=nil
        machine.finishDesktopResolution()
        Task{@MainActor [weak self] in
            guard let self else{return}
            await self.memoryController?.stopAndWait()
            do {
                try await machine.saveSession(expectedPID:pid) { [weak self] in
                    await self?.refreshHiddenStart() ?? false
                }
                self.finishQuit()
            }catch {
                self.acceptMachineState(await machine.observedState())
                self.memoryController?.guestReady=self.guestCapabilities["memoryStatus"] == true
                self.memoryController?.start()
                self.quitFailed(L("Impossibile salvare la sessione Windows."),error.localizedDescription)
            }
        }
    }

    private func localResponse(_ value:[String:Any],reply:MacLocalControl.Reply){
        let data=(try? JSONSerialization.data(withJSONObject:value,options:[.sortedKeys])) ?? Data("{\"ok\":false,\"error\":\"Response could not be encoded.\"}".utf8)
        reply(data)
    }
    private func localBridgeResponse(_ result:Result<[String:Any],Error>,reply:MacLocalControl.Reply){
        switch result {
        case .success(let value):localResponse(["ok":true,"result":value["value"] ?? [:]],reply:reply)
        case .failure(let error):localResponse(["ok":false,"error":error.localizedDescription],reply:reply)
        }
    }
    private func localControlRequest(_ data:Data,reply:@escaping MacLocalControl.Reply){
        guard let request=try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              let command=request["command"] as? String else {
            localResponse(["ok":false,"error":"Expected a JSON command."],reply:reply);return
        }
        if command == "desktop_cursor_probe" {
            guard Set(request.keys) == ["command","background"],
                  let color=request["background"] as? String,color.utf8.count==6,
                  let rgb=UInt32(color,radix:16),let machine else {
                localResponse(["ok":false,"error":"Expected the solid test background as six hex digits."],reply:reply);return
            }
            machine.probeDesktopCursor(background:rgb){[weak self] result in self?.localResponse(result,reply:reply)}
            return
        }
        let allowed:Set<String>=["status","memory_status","execute","display_info","display_topology","driver_info","graphics_info","process_list","process_terminate","pipeline_clock","pipeline_trace_start","pipeline_trace_stop"]
        guard allowed.contains(command) else {
            localResponse(["ok":false,"error":"This local command is not supported."],reply:reply);return
        }
        let fields:Set<String>=command == "execute" ? ["command","executable","args","timeoutSeconds"]:command == "process_terminate" ? ["command","pid","creation"]:["command"]
        guard Set(request.keys).isSubset(of:fields) else {
            localResponse(["ok":false,"error":"Unexpected command fields."],reply:reply);return
        }
        if command == "status" {
            let running:Any
            switch machineState {case .running:running=true;case .stopped:running=false;case .unreachable:running=NSNull()}
            let memoryState:[String:Any]=memoryController?.state ?? ["enabled":false]
            let sharedDownloads:[String:String]
            if let share=machine?.configuration.folderExports.first(where:{$0.kind == .downloads}) {sharedDownloads=["hostPath":share.hostPath]}
            else {sharedDownloads=[:]}
            let folderState:[String:Any]=["status":folderIntegrationStatus,"failed":folderIntegrationFailed,
                "active":machine?.configuration.folderExports.map{["id":$0.kind.rawValue,"hostPath":$0.hostPath]} ?? [],
                "selected":vmSettings?.enabledSharedFolders.map(\.rawValue) ?? []]
            localResponse(["ok":true,"result":["connected":connected,"machineRunning":running,
                "machineState":machineStateLabel,"machineOperation":machineOperation?.title as Any? ?? NSNull(),
                "status":status,"displayStatus":displayStatus,"displaySetupComplete":launcherDisplays.count==1,
                "memory":memoryState,"cpuIdle":cpuController?.state ?? [:],
                "networkObservation":network.observationDiagnostics,"sharedDownloads":sharedDownloads,"sharedFolders":folderState,
                "vmSettings":["pending":settingsPending,"initialMemoryMiB":vmSettings?.initialMemoryMiB ?? 0,"maximumMemoryMiB":vmSettings?.maximumMemoryMiB ?? 0,"cpus":vmSettings?.cpus ?? 0],
                "capabilities":guestCapabilities,
                "launcher":["visible":window.isVisible && window.contentView === standby,"appearance":launcherAppearance.rawValue,"indicator":launcherWindowsStatus.title],
                "desktop":machine?.desktopState ?? [:],"desktopResize":desktopResizeReport,
                "lastCommandRTTMilliseconds":bridge?.lastRoundTripMilliseconds ?? 0]],reply:reply);return
        }
        guard connected,let bridge else {
            localResponse(["ok":false,"error":"Windows is not connected."],reply:reply);return
        }
        if command == "pipeline_trace_start" {
            guard let value=PipelineTrace.restart() else {
                localResponse(["ok":false,"error":"Pipeline tracing needs a configured diagnostic destination and a new writable file."],reply:reply);return
            }
            localResponse(["ok":true,"result":value],reply:reply);return
        }
        if command == "pipeline_trace_stop" {
            localResponse(["ok":true,"result":PipelineTrace.stop()],reply:reply);return
        }
        if command == "pipeline_clock" {
            let started=ProcessInfo.processInfo.systemUptime
            bridge.command("trial_clock",timeout:.seconds(2)){[weak self] result in
                switch result {
                case .success(let value):self?.localResponse(["ok":true,"result":["hostBefore":started,"hostAfter":ProcessInfo.processInfo.systemUptime,"guest":value]],reply:reply)
                case .failure(let error):self?.localResponse(["ok":false,"error":error.localizedDescription],reply:reply)
                }
            };return
        }
        if command == "process_list" || command == "process_terminate" {
            guard guestCapabilities["processControl"] == true else {
                localResponse(["ok":false,"error":"Guest update required for process control."],reply:reply);return
            }
            var values:[String:Any]=[:]
            if command == "process_terminate" {
                guard let pid=request["pid"] as? Int,pid>0,pid<=Int(UInt32.max),
                    let creation=request["creation"] as? String,UInt64(creation) != nil else {
                    localResponse(["ok":false,"error":"Expected PID and exact creation identity."],reply:reply);return
                }
                values=["pid":pid,"creation":creation]
            }
            bridge.command(command,values,timeout:.seconds(6)){[weak self] result in self?.localBridgeResponse(result,reply:reply)}
            return
        }
        if command == "execute" {
            guard guestCapabilities["execute"] == true else {
                localResponse(["ok":false,"error":"The connected guest does not support execute."],reply:reply);return
            }
            let seconds=request["timeoutSeconds"] as? Int ?? 15
            guard let executable=request["executable"] as? String,!executable.isEmpty,!executable.contains("\0"),
                  let args=request["args"] as? [String],args.allSatisfy({!$0.contains("\0")}),
                  (1...60).contains(seconds) else {
                localResponse(["ok":false,"error":"Expected executable, string args and timeoutSeconds from 1 to 60."],reply:reply);return
            }
            let values:[String:Any]=["executable":executable,"args":args,"timeoutSeconds":seconds]
            guard let encoded=try? JSONSerialization.data(withJSONObject:values),encoded.count<=15_000 else {
                localResponse(["ok":false,"error":"Execute arguments exceed the guest protocol limit."],reply:reply);return
            }
            bridge.command("execute",values,timeout:.seconds(seconds+5)){[weak self] result in
                self?.localBridgeResponse(result,reply:reply)
            }
            return
        }
        let capabilities=["memory_status":"memoryStatus","display_info":"displayInfo","display_topology":"displayTopology","driver_info":"driverInfo","graphics_info":"graphicsInfo"]
        guard let capability=capabilities[command],guestCapabilities[capability] == true else {
            localResponse(["ok":false,"error":"The connected guest does not support this query."],reply:reply);return
        }
        bridge.command(command,timeout:.seconds(command == "driver_info" ? 35:6)){[weak self] result in
            self?.localBridgeResponse(result,reply:reply)
        }
    }
    @objc private func toggleRecoveryDisplay(){
        restartDisplay(graphics:nil,recovery:machine?.configuration.recoveryDisplay != true)
    }
    @objc private func selectDisplay(_ sender:NSMenuItem){
        guard let profile=sender.representedObject as? String,
              machine?.configuration.graphics != profile || machine?.configuration.recoveryDisplay == true else{return}
        restartDisplay(graphics:profile,recovery:false)
    }
    func validateMenuItem(_ item:NSMenuItem)->Bool {
        if item.action == #selector(showWindows) {return canOpenDesktop}
        if item.action == #selector(saveSessionAndQuit) {return canSaveSession}
        if item.action == #selector(forceStopWindows) || item.action == #selector(shutdownWindows) {return canStopWindows}
        if item.action == #selector(selectDisplay(_:)) {
            item.state=machine?.configuration.graphics == item.representedObject as? String && machine?.configuration.recoveryDisplay != true ? .on:.off
            return canChangeDisplay
        }
        if item.action == #selector(toggleRecoveryDisplay) {
            item.state=machine?.configuration.recoveryDisplay == true ? .on:.off
            return canChangeDisplay
        }
        return true
    }
    private var canChangeDisplay:Bool {
        machine != nil && !restarting && machineOperation == nil && machine?.checkpoint.exists != true
    }
    private func restartDisplay(graphics:String?,recovery:Bool){
        guard let previous=machine,canChangeDisplay else{return}
        restarting=true;status=L("Restarting Windows…")
        Task{@MainActor [weak self] in
            guard let self else{return}
            defer {self.restarting=false}
            do {
                try await previous.shutdown()
                let deadline=Date().addingTimeInterval(60)
                while await previous.observedState() != .stopped,Date()<deadline {try await Task.sleep(for:.milliseconds(500))}
                guard await previous.observedState() == .stopped else {
                    self.launcherNotice=L("Windows non si è spento. Salva il lavoro dal desktop Windows.");return
                }
                previous.closeDesktop();self.showStandby()
                self.machine=try previous.withDisplay(graphics:graphics,recovery:recovery)
                self.configureMachineControllers();self.loadVMSettings()
                let machine=try await self.prepareMachineForStart();try await machine.start();try await machine.showDesktop()
                self.status=L("Starting Windows…")
            }catch {self.launcherNotice=error.localizedDescription}
        }
    }
    private func readDesktopDisplay(){
        guard connected,guestCapabilities["displayInfo"] == true,let epoch=displayEpoch,desktopResizeRequest == nil else{return}
        guard desktopReadRequest == nil else{desktopReadAgain=true;return}
        let request=UUID();desktopReadRequest=request
        bridge.command("display_info",timeout:.seconds(5)){[weak self] result in
            guard let self,self.connected,self.displayEpoch == epoch,self.desktopReadRequest == request else{return}
            self.desktopReadRequest=nil
            if self.desktopReadAgain {self.desktopReadAgain=false;self.readDesktopDisplay();return}
            if case .success(let reply)=result,let snapshot=reply["value"] as? [String:Any] {self.acceptDisplay(snapshot)}
            else {self.displayStatus=L("Windows display could not be checked.");self.scheduleDesktopResize()}
        }
    }
    private var desktopDisplayTarget:DesktopDisplayTarget? {
        guard let desktopViewport else{return nil}
        let mode=desktopViewport.mode
        let dpi=guestCapabilities["desktopScaleAfterModeset"] == true ? desktopViewport.windowsDPI(for:mode):nil
        return DesktopDisplayTarget(size:mode,dpi:dpi)
    }
    private var desktopCanResize:Bool {
        connected && displayConfigurable
            && desktopResizeRequest == nil && desktopReadRequest == nil
            && machine?.desktopState["fullScreenTransition"] as? Bool != true
            && machine?.desktopState["visible"] as? Bool == true
    }
    private func scheduleDesktopResize(){
        guard desktopCanResize,desktopDisplayTarget != nil else{return}
        desktopResizeTask?.cancel()
        desktopResizeTask=Task{@MainActor [weak self] in
            try? await Task.sleep(for:.milliseconds(300))
            guard !Task.isCancelled,let self,self.desktopCanResize,let epoch=self.displayEpoch,
                  let target=self.desktopDisplayTarget,target != self.desktopFailedTarget else{return}
            let frame=self.machine?.desktopState ?? [:]
            let width=Int(target.size.width),height=Int(target.size.height)
            let frameMismatch=frame["nativeActive"] as? Bool == true
                && (frame["width"] as? Int != width || frame["height"] as? Int != height)
            let needsRaster=target.size != self.desktopConfirmed || frameMismatch
            guard needsRaster || target.dpi.map({$0 != self.desktopConfirmedDPI}) == true else{return}
            await self.resizeDesktop(target,epoch:epoch,publishRaster:needsRaster)
        }
    }
    private func resizeDesktop(_ target:DesktopDisplayTarget,epoch:String,publishRaster:Bool) async {
        let request=UUID();desktopResizeRequest=request
        let started=ProcessInfo.processInfo.systemUptime
        desktopResizeChangedAt=started
        let width=Int(target.size.width),height=Int(target.size.height)
        desktopResizeReport=["targetWidth":width,"targetHeight":height,"phase":"publishing","fallback":false,"events":0]
        if let dpi=target.dpi {desktopResizeReport["targetDPI"]=dpi}
        displayReadTask?.cancel();displayReadTask=nil

        func isCurrent()->Bool {
            !Task.isCancelled && connected && displayEpoch==epoch && desktopResizeRequest==request
                && machine?.desktopState["visible"] as? Bool == true
        }
        func command(_ operation:String,_ arguments:[String:Any]=[:]) async -> [String:Any]? {
            var snapshot:[String:Any]?
            await withCheckedContinuation { (continuation:CheckedContinuation<Void,Never>) in
                bridge.command(operation,arguments,timeout:.seconds(3)){result in
                    snapshot=(try? result.get())?["value"] as? [String:Any]
                    continuation.resume()
                }
            }
            return snapshot
        }
        func complete(_ phase:String,_ snapshot:[String:Any]?=nil){
            guard desktopResizeRequest==request else{return}
            machine?.finishDesktopResolution();desktopResizeRequest=nil;desktopReadAgain=false
            desktopResizeTask=nil
            desktopResizeReport["phase"]=phase
            desktopResizeReport["milliseconds"]=(ProcessInfo.processInfo.systemUptime-started)*1000
            if let snapshot {acceptDisplay(snapshot)}
            else if phase=="failed" || phase=="scaleFailed" {readDesktopDisplay()}
        }
        func frameMatches()->Bool {
            guard machine?.nativeGraphicsEnabled == true else{return true}
            let frame=machine?.desktopState ?? [:]
            return frame["nativeActive"] as? Bool == true && frame["width"] as? Int == width && frame["height"] as? Int == height
        }
        defer {if desktopResizeRequest==request {complete("cancelled")}}

        // The boot raster is already advertised. When Windows starts in a
        // different mode, use its topology API to apply and save the exact
        // raster before resorting to disconnecting the virtual monitor.
        var bootFrameDeadline:TimeInterval?
        if publishRaster,machine?.desktopBootMode == target.size,desktopConfirmed != target.size,
           guestCapabilities["displayTopology"] == true,launcherDisplays.count==1,let primary=launcherDisplays.first,
           let device=primary["device"] as? String,let modes=primary["modes"] as? [[String:Any]],
           modes.contains(where:{$0["width"] as? Int == width && $0["height"] as? Int == height}) {
            desktopResizeReport["phase"]="applyingBootLayout"
            let layout:[String:Any]=["device":device,"x":0,"y":0,"width":width,"height":height,"primary":true]
            let applied=await command("display_layout",["layout":[layout]])
            guard isCurrent() else{return}
            if applied != nil {bootFrameDeadline=ProcessInfo.processInfo.systemUptime+1.5}
        }
        if publishRaster,bootFrameDeadline == nil {machine?.requestDesktopResolution(target.size)}
        var slowRetry=false
        let deadline=started+16
        while ProcessInfo.processInfo.systemUptime<deadline {
            try? await Task.sleep(for:.milliseconds(150))
            guard isCurrent() else{return}
            if let frameDeadline=bootFrameDeadline,ProcessInfo.processInfo.systemUptime>=frameDeadline {
                bootFrameDeadline=nil
                if !frameMatches() {machine?.requestDesktopResolution(target.size)}
            }
            // The underlying monitor must be reattached before applying DPI.
            if machine?.desktopResolutionPending == true {continue}
            desktopResizeReport["phase"]="confirming"
            guard let snapshot=await command("display_info"),isCurrent() else {continue}
            guard let displays=snapshot["displays"] as? [[String:Any]],
                  let primary=displays.first(where:{$0["primary"] as? Bool == true}) else{continue}
            if primary["width"] as? Int != width || primary["height"] as? Int != height {
                let applied=await command("display_configure",["width":width,"height":height])
                guard isCurrent() else{return}
                if applied == nil,!slowRetry,machine?.nativeGraphicsEnabled == true {
                    slowRetry=true;desktopResizeReport["fallback"]=true
                    machine?.requestDesktopResolution(target.size,reconnectDelay:1)
                }
                continue
            }
            if !frameMatches() {
                desktopResizeReport["phase"]="waitingFrame"
                continue
            }
            guard ProcessInfo.processInfo.systemUptime-desktopResizeChangedAt>=0.3 else{continue}
            var confirmed=snapshot
            if let dpi=target.dpi,primary["dpi"] as? Int != dpi,desktopDisplayTarget == target {
                // Reuse the guest's per-monitor setter on the confirmed single
                // display. With matching geometry it neither modesets nor unplugs.
                guard displays.count==1,let device=primary["device"] as? String,
                      primary["x"] as? Int == 0,primary["y"] as? Int == 0 else {
                    desktopFailedTarget=target;complete("scaleFailed",snapshot);return
                }
                desktopResizeReport["phase"]="scaling"
                let layout:[String:Any]=["device":device,"x":0,"y":0,"width":width,"height":height,"primary":true,"dpi":dpi]
                let result=await command("display_layout",["layout":[layout]])
                guard isCurrent() else{return}
                guard let monitors=result?["monitors"] as? [String:Any],
                      let actual=monitors["displays"] as? [[String:Any]],
                      actual.count==1,actual[0]["dpi"] as? Int == dpi,
                      actual[0]["width"] as? Int == width,actual[0]["height"] as? Int == height else {continue}
                confirmed=monitors
            }
            desktopFailedTarget=nil
            if launcherNotice==L("Windows non ha confermato la risoluzione richiesta.") {launcherNotice=nil}
            complete("confirmed",confirmed)
            return
        }
        guard isCurrent() else{return}
        let frame=machine?.desktopState ?? [:]
        let rasterMatches=frame["width"] as? Int == width && frame["height"] as? Int == height
        desktopFailedTarget=target
        if !rasterMatches {launcherNotice=L("Windows non ha confermato la risoluzione richiesta.")}
        complete(rasterMatches && target.dpi != nil ? "scaleFailed":"failed")
    }
    private func acceptDisplay(_ snapshot:[String:Any]){
        launcherDisplays=snapshot["displays"] as? [[String:Any]] ?? []
        guard launcherDisplays.count == 1,let primary=launcherDisplays.first,primary["primary"] as? Bool == true,
              let width=primary["width"] as? Int,let height=primary["height"] as? Int else {
            displayStatus=L("Schermo Windows non disponibile.")
            return
        }
        desktopConfirmed=NSSize(width:width,height:height)
        desktopConfirmedDPI=primary["dpi"] as? Int
        let scale=desktopConfirmedDPI.map{" · \(Int((Double($0)*100/96).rounded()))%"} ?? ""
        displayStatus="\(width) × \(height)\(scale)"
        scheduleDesktopResize()
    }
    private func receive(_ value:[String:Any]){
        switch value["type"] as? String {
        case "hello":
            displayEpoch=value["epoch"] as? String
            let capabilities=value["capabilities"] as? [String:Any] ?? [:]
            guestCapabilities=Dictionary(uniqueKeysWithValues:
                ["memoryStatus","execute","displayInfo","displayTopology","desktopScaleAfterModeset",
                 "driverInfo","graphicsInfo","processControl","clipboard","desktopCursor"].map{($0,capabilities[$0] as? Bool == true)})
            displayConfigurable=capabilities["displayConfigure"] as? Bool == true
            network.connectionChanged(guestCapabilities["execute"] == true)
            memoryController?.guestReady=guestCapabilities["memoryStatus"] == true
            prepareSharedFolders()
            readDesktopDisplay()
        case "desktop_cursor":
            machine?.acceptDesktopCursor(value)
        case "display_changed":
            guard value["epoch"] as? String == displayEpoch else{return}
            if desktopResizeRequest != nil {
                desktopResizeChangedAt=ProcessInfo.processInfo.systemUptime
                desktopResizeReport["events"]=(desktopResizeReport["events"] as? Int ?? 0)+1
                return
            }
            displayReadTask?.cancel()
            displayReadTask=Task{@MainActor [weak self] in
                try? await Task.sleep(for:.milliseconds(250))
                guard !Task.isCancelled,let self else{return}
                self.displayReadTask=nil
                self.readDesktopDisplay()
            }
        default:break
        }
    }
}

@main
@MainActor
struct PerpendicularApplication{
    static func main(){
        let app=NSApplication.shared
        let delegate=ApplicationModel();app.delegate=delegate;app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate){app.run()}
    }
}

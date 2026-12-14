import Foundation

/// Targets are requests. Only device ACKs, current guest totals and host reclaim
/// counters describe completion. Pinned virtio-mem blocks may remain plugged.
@MainActor
final class RuntimeMemoryController {
    private let machine:VirtualMachineController
    private let bridge:GuestBridge
    private let config:DynamicMemoryConfiguration
    private let foreground:()->Bool
    private var task:Task<Void,Never>?
    private var connectedAt=ProcessInfo.processInfo.systemUptime
    private var emergencyUntil=0.0
    private var unplugProgress=MemoryUnplugProgress()
    private var quiesceVerifiedPID:Int32?
    var guestReady=false
    private(set) var state:[String:Any]=["enabled":true,"ready":false]
    private static let MiB:UInt64=1_048_576

    init(machine:VirtualMachineController,bridge:GuestBridge,configuration:DynamicMemoryConfiguration,foreground:@escaping ()->Bool){
        self.machine=machine;self.bridge=bridge;config=configuration;self.foreground=foreground
    }
    func start(){
        guard task == nil else{return}
        task=Task{@MainActor [weak self] in
            while !Task.isCancelled {
                if let self {await self.update()}
                do {try await Task.sleep(for:.seconds(3))}catch{return}
            }
        }
    }
    func stop(){task?.cancel();task=nil;guestReady=false;quiesceVerifiedPID=nil}
    func stopAndWait() async {
        let current=task
        stop()
        await current?.value
    }
    private struct Guest:Sendable {let total:UInt64;let available:UInt64}
    private struct Snapshot:Sendable {
        let actual:UInt64,plugged:UInt64,requested:UInt64,reusable:UInt64,discarded:UInt64
    }
    private func guestMemory()async throws->Guest {
        try await withCheckedThrowingContinuation { continuation in
            bridge.command("memory_status",timeout:.seconds(5)){result in
                do {
                    let reply=try result.get()["value"] as? [String:Any] ?? [:]
                    guard let total=reply["totalPhysicalBytes"] as? UInt64,
                          let available=reply["availablePhysicalBytes"] as? UInt64,
                          total>0,available<=total else{throw Self.failure(L("Invalid guest RAM measurement."))}
                    continuation.resume(returning:Guest(total:total,available:available))
                }catch{continuation.resume(throwing:error)}
            }
        }
    }
    private nonisolated static func snapshot(socket:String,id:String,pid:Int32,verifyQuiesce:Bool)throws->Snapshot {
        func stats(_ path:String,property:String="perp-reclaim-stats")throws->[String:Any]{
            let result=try MachineControl.value(socket:socket,operation:"qom-get",arguments:["path":path,"property":property],expectedUUID:id,expectedPID:pid)
            guard let text=result as? String,let data=text.data(using:.utf8),
                  let value=try JSONSerialization.jsonObject(with:data) as? [String:Any],
                  value["version"] as? Int == 1,
                  (property != "perp-reclaim-stats" || value["enabled"] as? Bool == true) else {
                throw failure(L("The running VM does not have the qualified RAM support."))
            }
            return value
        }
        if verifyQuiesce {
            _=try stats("/machine/peripheral/balloon0",property:"perp-quiesce-stats")
            _=try stats("/machine/peripheral/vmem0/virtio-backend",property:"perp-quiesce-stats")
        }
        let balloon=try stats("/machine/peripheral/balloon0")
        let memory=try stats("/machine/peripheral/vmem0/virtio-backend")
        // The guest can complete unplug requests between QMP calls. Read RAM,
        // base and balloon ownership together, rather than infer an inflated
        // balloon from two measurements taken at different instants.
        guard let ram=balloon["ramBytes"] as? UInt64,let base=balloon["baseBytes"] as? UInt64,
              let inflated=balloon["inflatedBytes"] as? UInt64,ram>=base,ram>=inflated,
              let requested=memory["requestedBytes"] as? UInt64,
              let discarded=memory["discardedBytes"] as? UInt64,
              let reusable=balloon["reusableBytes"] as? UInt64,
              balloon["failures"] as? UInt64 == 0 else{throw failure(L("RAM release is not verified."))}
        return Snapshot(actual:ram-inflated,plugged:ram-base,requested:requested,reusable:reusable,discarded:discarded)
    }
    private func update()async {
        guard bridge.connected,guestReady else {
            connectedAt=ProcessInfo.processInfo.systemUptime
            state=["enabled":true,"ready":false];return
        }
        do {
            guard case .running(let pid)=await machine.observedState() else{return}
            let socket=machine.controlSocket,id=machine.configuration.id
            let verifyQuiesce=quiesceVerifiedPID != pid
            let observed=try await Task.detached {try Self.snapshot(socket:socket,id:id,pid:pid,verifyQuiesce:verifyQuiesce)}.value
            quiesceVerifiedPID=pid
            let guest=try await guestMemory()
            guard !Task.isCancelled else{return}
            let base=UInt64(machine.configuration.memoryMiB)*Self.MiB
            let capacity=base+UInt64(config.hotplugMiB)*Self.MiB
            guard observed.plugged<=UInt64(config.hotplugMiB)*Self.MiB,
                  observed.actual<=base+observed.plugged else{throw Self.failure(L("Inconsistent RAM device totals."))}
            let inflated=base+observed.plugged-observed.actual
            let physical=base+observed.plugged
            let totalDifference=physical>guest.total ? physical-guest.total:guest.total-physical
            let guestTotalConfirmed=totalDifference<=64*Self.MiB
            let usedIncludingBalloon=guest.total-guest.available
            let used=usedIncludingBalloon>inflated ? usedIncludingBalloon-inflated:0
            let visible=foreground()
            let backgroundReserve=UInt64(config.reserveMiB)*Self.MiB
            let reserve=visible ? 2*backgroundReserve:backgroundReserve
            let minimum=visible ? base:UInt64(config.backgroundMiB)*Self.MiB
            let now=ProcessInfo.processInfo.systemUptime
            unplugProgress.observe(plugged:observed.plugged,requested:observed.requested,at:now)
            if guestTotalConfirmed,guest.available<reserve/2 {emergencyUntil=now+60}
            let holdRelease=now<emergencyUntil || now-connectedAt<15
            // A window needs headroom for new allocations, but visibility alone
            // says nothing about demand. A guest/device mismatch can be transient
            // during hotplug, so leave outstanding device requests intact then.
            let target=guestTotalConfirmed ? MemoryReleaseBudget.target(actual:observed.actual,used:used,
                available:guest.available,reserve:reserve,minimum:minimum,capacity:capacity,holdRelease:holdRelease):observed.actual
            let wantedPlugged=guestTotalConfirmed ? (target>base ? target-base:0):observed.requested
            let balloonTarget=min(target,physical)
            let growing=target>observed.actual
            let unplugStalled=observed.plugged>wantedPlugged && unplugProgress.stalled(at:now)
            // Restore balloon ownership first. Shrink physical RAM before
            // inflating a balloon, so it cannot pin blocks pending removal.
            // A small background increase needs only the requested headroom.
            // Deflating the entire balloon here overshoots, then shrinks again.
            if guestTotalConfirmed {
                try await Task.detached {
                    if (growing || observed.plugged<=wantedPlugged || unplugStalled),balloonTarget != observed.actual {
                        _=try MachineControl.execute(socket:socket,operation:"balloon",arguments:["value":balloonTarget],expectedUUID:id,expectedPID:pid)
                    }
                    if observed.requested != wantedPlugged {
                        _=try MachineControl.execute(socket:socket,operation:"qom-set",arguments:["path":"/machine/peripheral/vmem0","property":"requested-size","value":wantedPlugged],expectedUUID:id,expectedPID:pid)
                    }
                }.value
            }
            state=["enabled":true,"ready":true,"quiesceVerified":true,"foreground":visible,"targetMiB":target/Self.MiB,
                "viewForeground":visible,"updatedAt":Date().timeIntervalSince1970,
                "reserveMiB":reserve/Self.MiB,"releaseHeld":holdRelease || !guestTotalConfirmed,
                "releaseBudgetMiB":MemoryReleaseBudget.step(available:guest.available,reserve:reserve)/Self.MiB,
                "pressureGraceSeconds":max(0,Int(emergencyUntil-now)),
                "actualMiB":observed.actual/Self.MiB,"pluggedMiB":observed.plugged/Self.MiB,
                "requestedPluggedMiB":wantedPlugged/Self.MiB,"balloonMiB":inflated/Self.MiB,
                "guestTotalMiB":guest.total/Self.MiB,"guestAvailableMiB":guest.available/Self.MiB,
                "guestTotalConfirmed":guestTotalConfirmed,
                "reusableBytes":observed.reusable,"discardedBytes":observed.discarded,
                "unplugStalled":unplugStalled,
                "pending":observed.plugged != wantedPlugged || observed.actual != target || !guestTotalConfirmed]
        }catch{state=["enabled":true,"ready":false,"error":error.localizedDescription]}
    }
    private nonisolated static func failure(_ text:String)->NSError{NSError(domain:"Memory",code:1,userInfo:[NSLocalizedDescriptionKey:text])}
}

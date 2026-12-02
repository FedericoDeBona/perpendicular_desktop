import Foundation

@main struct LauncherStatusChecks {
    static func main(){
        precondition(LauncherWindowsStatus.resolve(running:false).kind == .off)
        precondition(LauncherWindowsStatus.resolve(running:true,awaitingGuest:true).kind == .starting,"A live process alone does not complete boot")
        precondition(LauncherWindowsStatus.resolve(running:true).kind == .preparing,"Attaching a frontend is not a lost connection")
        precondition(LauncherWindowsStatus.resolve(running:true,connected:true).kind == .connected)
        precondition(LauncherWindowsStatus.resolve(running:true,contactEstablished:true).kind == .disconnected)
        precondition(LauncherWindowsStatus.resolve(running:true,paused:true,contactEstablished:true).kind == .paused)
        precondition(LauncherWindowsStatus.resolve(running:true,paused:true,operation:.resuming).kind == .busy)
        precondition(LauncherWindowsStatus.resolve(running:nil).kind == .unknown)
        let warning=LauncherWindowsStatus.resolve(running:true,connected:true,warning:("Cartelle non collegate","Errore concreto"))
        precondition(warning.kind == .attention && warning.detail == "Errore concreto")
        precondition(LauncherWindowsStatus.resolve(running:false,operation:.starting).kind == .starting)
        print("Launcher status: boot, readiness, reconnect and warning boundaries passed")
    }
}

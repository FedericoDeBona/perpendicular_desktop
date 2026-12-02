import SwiftUI

enum MachineOperation {
    case starting, opening, pausing, resuming, shutdown, forcingStop, settings

    var title:String {
        switch self {
        case .starting:L("Avvio di Windows…")
        case .opening:L("Apertura desktop Windows…")
        case .pausing:L("Sospensione di Windows…")
        case .resuming:L("Ripresa di Windows…")
        case .shutdown:L("Richiesta di spegnimento…")
        case .forcingStop:L("Arresto forzato di Windows…")
        case .settings:L("Aggiornamento impostazioni…")
        }
    }
}

struct LauncherWindowsStatus {
    enum Kind {case off,starting,preparing,connected,paused,stopping,restarting,busy,attention,disconnected,unknown}
    let kind:Kind
    let title:String
    let detail:String
    var symbol:String {switch kind {
        case .off:"power";case .starting:"power.circle.fill";case .preparing:"square.grid.2x2.fill"
        case .connected:"checkmark.circle.fill";case .stopping:"stop.circle";case .restarting:"arrow.clockwise.circle"
        case .busy:"hourglass";case .attention:"exclamationmark.triangle.fill"
        case .disconnected:"network.slash";case .unknown:"questionmark.circle";case .paused:"pause.circle.fill"
    }}
    var color:Color {switch kind {
        case .off,.stopping:.secondary;case .connected:.green;case .starting,.restarting,.busy,.paused:.blue
        case .preparing:.indigo;case .attention,.disconnected,.unknown:.orange
    }}

    /// QEMU can be running while Windows is still starting or reconnecting.
    static func resolve(running:Bool?,paused:Bool=false,operation:MachineOperation?=nil,restarting:Bool=false,
                        connected:Bool=false,awaitingGuest:Bool=false,contactEstablished:Bool=false,
                        warning:(title:String,detail:String)?=nil)->Self {
        if let operation {
            switch operation {
            case .starting:return .init(kind:.starting,title:L("In avvio"),detail:L("Avvio di Windows in corso."))
            case .shutdown,.forcingStop:return .init(kind:.stopping,title:L("Spegnimento"),detail:operation.title)
            case .opening:return .init(kind:.preparing,title:L("Preparazione desktop"),detail:operation.title)
            case .pausing,.resuming:return .init(kind:.busy,title:operation.title,detail:"")
            case .settings:return .init(kind:.busy,title:L("Aggiornamento impostazioni"),detail:operation.title)
            }
        }
        if restarting {return .init(kind:.restarting,title:L("Riavvio"),detail:L("Attendo il nuovo collegamento con Windows."))}
        guard let running else {return .init(kind:.unknown,title:L("Stato sconosciuto"),detail:L("Non riesco a verificare se Windows è acceso o spento."))}
        guard running else {return .init(kind:.off,title:L("Spento"),detail:L("Windows è spento."))}
        if paused {return .init(kind:.paused,title:L("Windows in pausa"),detail:L("La sessione resta in memoria su questo Mac."))}
        if !connected {
            if awaitingGuest {return .init(kind:.starting,title:L("In avvio"),detail:L("Windows è in esecuzione; attendo il collegamento iniziale."))}
            if !contactEstablished {return .init(kind:.preparing,title:L("Collegamento a Windows"),detail:L("Attendo il primo collegamento con Windows."))}
            return .init(kind:.disconnected,title:L("Collegamento perso"),detail:L("Windows è ancora acceso. Sto ripristinando il collegamento."))
        }
        if let warning {return .init(kind:.attention,title:warning.title,detail:warning.detail)}
        return .init(kind:.connected,title:L("Acceso"),detail:L("Windows è acceso e collegato."))
    }
}

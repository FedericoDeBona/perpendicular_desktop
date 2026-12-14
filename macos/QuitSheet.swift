import AppKit
import SwiftUI

@MainActor
final class QuitSheet {
    enum Choice {case save,shutdown,force,cancel}

    private let window:NSWindow
    private var afterDismiss:(()->Void)?
    private let panel=NSPanel(contentRect:.zero,styleMask:[.titled,.fullSizeContentView],backing:.buffered,defer:false)

    init(window:NSWindow){
        self.window=window
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent=true
        panel.isReleasedWhenClosed=false
        panel.hidesOnDeactivate=false
        DesktopWindow.setQuitBlur(true,in:window)
    }

    private func present(_ view:some View){
        let host=NSHostingView(rootView:view)
        let size=host.fittingSize
        host.sizingOptions=[]
        panel.contentView=host
        panel.setContentSize(size)
        if panel.sheetParent == nil {
            window.beginSheet(panel){[weak self] _ in self?.afterDismiss?()}
        }
    }

    func choose(canSave:Bool,action:@escaping (Choice)->Void){
        present(VStack(spacing:16){
            Image(nsImage:NSApp.applicationIconImage).resizable().frame(width:58,height:58)
            VStack(spacing:6){
                Text(L("Uscire da Perpendicular?")).font(.headline)
                Text(canSave ? L("Salva lo stato per ritrovare le app e i documenti aperti alla riapertura.") :
                       L("Il salvataggio della sessione su disco non è ancora disponibile. Annulla per tenere aperta la sessione."))
                    .multilineTextAlignment(.center).fixedSize(horizontal:false,vertical:true)
            }
            VStack(spacing:8){
                Button {action(.save)} label:{Text(L("Salva stato e chiudi")).frame(maxWidth:.infinity)}
                    .buttonStyle(.borderedProminent).tint(.blue).keyboardShortcut(.defaultAction).disabled(!canSave)
                Button {action(.shutdown)} label:{Text(L("Spegni Windows")).frame(maxWidth:.infinity)}
                Button(role:.destructive){action(.force)} label:{
                    Text(L("Forza spegnimento")).foregroundStyle(.red).frame(maxWidth:.infinity)
                }
                Text(L("Forzando lo spegnimento puoi perdere le modifiche non salvate."))
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal:false,vertical:true)
                Button {action(.cancel)} label:{Text(L("Annulla")).frame(maxWidth:.infinity)}
                    .keyboardShortcut(.cancelAction).padding(.top,4)
            }.controlSize(.large).buttonStyle(.bordered)
        }.frame(width:280).padding(24))
    }

    func progress(_ operation:MachineOperation){
        present(VStack(spacing:16){
            ProgressView().controlSize(.large)
            Text(operation.title).font(.headline).multilineTextAlignment(.center)
        }.frame(width:280).padding(32))
    }

    func dismiss(completion:(()->Void)?=nil){
        afterDismiss=completion
        window.endSheet(panel)
        DesktopWindow.setQuitBlur(false,in:window)
    }
}

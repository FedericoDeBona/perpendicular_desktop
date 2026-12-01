import AppKit
import SwiftUI

enum WindowsIcon {
    static let systemName="square.grid.2x2.fill"
}

enum LauncherAppearance:String,CaseIterable,Identifiable {
    case system,light,dark
    var id:Self {self}
    var title:String {switch self {case .system:"Sistema";case .light:"Chiaro";case .dark:"Scuro"}}
    var native:NSAppearance? {switch self {case .system:nil;case .light:NSAppearance(named:.aqua);case .dark:NSAppearance(named:.darkAqua)}}
    var scheme:ColorScheme? {switch self {case .system:nil;case .light:.light;case .dark:.dark}}
}

@MainActor
struct Launcher:View {
    @ObservedObject var model:ApplicationModel
    @State private var settings=false

    var body:some View {
        VStack(spacing:0){
            if settings {
                HStack {
                    Button {settings=false} label: {
                        Label("Indietro",systemImage:"chevron.left")
                    }
                    .keyboardShortcut(.cancelAction)
                    Spacer()
                    Text("Impostazioni").font(.headline)
                    Spacer()
                }
                .padding()
                Divider()
                MachineSettingsPanel(model:model)
            } else {
                desktop
                Divider()
                controls
            }
        }
        .background(.regularMaterial)
        .preferredColorScheme(model.launcherAppearance.scheme)
        .onReceive(NotificationCenter.default.publisher(for:.launcherShowSettings)){_ in settings=true}
    }

    private var desktop:some View {
        let state=model.launcherWindowsStatus
        return VStack(spacing:15){
            Image(nsImage:NSApp.applicationIconImage)
                .resizable().interpolation(.high).frame(width:82,height:82)
                .accessibilityHidden(true)
            Text("Desktop Windows")
                .font(.system(size:31,weight:.semibold)).tracking(-0.75)
            Label(state.title,systemImage:state.symbol)
                .font(.subheadline).foregroundStyle(state.color)
                .accessibilityIdentifier("launcher-windows-status")
            if let notice=model.launcherNotice {
                Text(notice)
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).textSelection(.enabled)
            } else if state.kind != .off && state.kind != .connected {
                Text(state.detail)
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Button(action:model.showWindows) {
                Label(model.machineState == .stopped ? "Avvia Windows":"Apri desktop",systemImage:"display")
                    .font(.headline).frame(minWidth:180)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("launcher-open-desktop")
            .disabled(!model.canOpenDesktop)
        }
        .padding(32).frame(maxWidth:.infinity,maxHeight:.infinity)
    }

    private var controls:some View {
        HStack {
            Button {settings=true} label: {Label("Impostazioni",systemImage:"gearshape")}
                .accessibilityIdentifier("launcher-settings")
            Spacer()
            Button(action:model.shutdownWindows) {Label("Spegni Windows",systemImage:"power")}
                .disabled(!model.canStopWindows)
        }
        .controlSize(.regular).padding(18)
    }
}

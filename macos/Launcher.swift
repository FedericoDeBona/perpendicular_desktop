import AppKit
import SwiftUI

enum WindowsIcon {
    static let systemName="square.grid.2x2.fill"
}

enum LauncherAppearance:String,CaseIterable,Identifiable {
    case system,light,dark
    var id:Self {self}
    var title:String {switch self {case .system:L("Sistema");case .light:L("Chiaro");case .dark:L("Scuro")}}
    var scheme:ColorScheme? {switch self {case .system:nil;case .light:.light;case .dark:.dark}}
}

@MainActor
struct Launcher:View {
    @ObservedObject var model:ApplicationModel

    var body:some View {
        let state=model.launcherWindowsStatus
        let actionTitle=switch model.machineState {
        case .stopped:L("Avvia Windows")
        case .paused:L("Riprendi Windows")
        default:L("Apri desktop")
        }
        VStack(spacing:16){
            Image(nsImage:NSApp.applicationIconImage)
                .resizable().interpolation(.high).frame(width:76,height:76)
                .accessibilityHidden(true)
            Text(L("Desktop Windows")).font(.system(size:31,weight:.semibold)).tracking(-0.75)
            Label(state.title,systemImage:state.symbol)
                .font(.subheadline).foregroundStyle(state.color)
                .accessibilityIdentifier("launcher-windows-status")
            if let message=model.launcherNotice ?? (state.kind == .off || state.kind == .connected ? nil:state.detail),!message.isEmpty {
                Text(message).font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).textSelection(.enabled)
            }
            Button(action:model.showWindows) {
                Label(actionTitle,systemImage:"display")
                    .font(.headline).frame(minWidth:180)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("launcher-open-desktop")
            .disabled(!model.canOpenDesktop)
        }
        .padding(32).frame(maxWidth:.infinity,maxHeight:.infinity)
        .background(.regularMaterial)
        .preferredColorScheme(model.launcherAppearance.scheme)
    }
}

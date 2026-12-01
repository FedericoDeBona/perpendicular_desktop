import Foundation

enum InterfaceLanguage:String,CaseIterable,Identifiable {
    case system,it,en

    static let preferenceKey="InterfaceLanguage"
    static var selected:Self {
        Self(rawValue:UserDefaults.standard.string(forKey:preferenceKey) ?? "") ?? .system
    }
    private static let catalogs:[Self:Bundle]=[Self.it,Self.en].reduce(into:[:]) { catalogs,language in
        if let url=Bundle.main.url(forResource:language.rawValue,withExtension:"lproj"),let bundle=Bundle(url:url) {
            catalogs[language]=bundle
        }
    }
    var bundle:Bundle {Self.catalogs[self] ?? .main}
    var id:Self {self}
    var title:String {
        switch self {
        case .system:L("Sistema")
        case .it:"Italiano"
        case .en:"English"
        }
    }
}

func L(_ key:String,_ arguments:CVarArg...)->String {
    let translation=InterfaceLanguage.selected.bundle.localizedString(forKey:key,value:key,table:nil)
    return arguments.isEmpty ? translation : String(format:translation,locale:.current,arguments:arguments)
}

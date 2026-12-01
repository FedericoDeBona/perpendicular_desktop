import AppKit

struct HostDisplay {
    let frame:NSRect
    let scale:CGFloat
    let physicalWidthMM:Int?
    let physicalHeightMM:Int?
    let stableID:String?

    @MainActor static var primary:HostDisplay? {
        guard let screen=NSScreen.screens.first,
              let number=screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else{return nil}
        let id=number.uint32Value
        let physical=CGDisplayScreenSize(id)
        let identity=CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
        let stableID=identity.flatMap{CFUUIDCreateString(kCFAllocatorDefault,$0) as String?}
        return HostDisplay(frame:screen.frame,scale:screen.backingScaleFactor,
                           physicalWidthMM:millimetres(physical.width),
                           physicalHeightMM:millimetres(physical.height),
                           stableID:stableID.flatMap{UUID(uuidString:$0)?.uuidString.lowercased()})
    }

    private static func millimetres(_ value:CGFloat)->Int? {
        guard value.isFinite,(10...2550).contains(value) else{return nil}
        return Int(value.rounded())
    }
}

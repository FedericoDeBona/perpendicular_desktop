/// Keep the small release step near the guest reserve. With abundant measured
/// availability, avoid spending minutes returning memory after Desktop closes.
enum MemoryReleaseBudget {
    private static let quantum:UInt64=128*1_048_576

    static func step(available:UInt64,reserve:UInt64)->UInt64 {
        guard available>reserve,available-reserve>reserve else{return quantum}
        let surplus=available-reserve-reserve
        return min(4*quantum,max(quantum,(surplus/quantum)*quantum))
    }

    static func target(actual:UInt64,used:UInt64,available:UInt64,reserve:UInt64,
                       minimum:UInt64,capacity:UInt64,holdRelease:Bool)->UInt64 {
        let demand=min(capacity,((used+reserve+quantum-1)/quantum)*quantum)
        let needed=max(minimum,demand)
        guard needed<actual else{return needed}
        guard !holdRelease,actual-needed>quantum else{return actual}
        let budget=step(available:available,reserve:reserve)
        return max(needed,actual-min(actual,budget))
    }
}

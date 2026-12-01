@main struct MemoryReleaseBudgetChecks {
    static func main(){
        let MiB:UInt64=1_048_576
        let cases:[(UInt64,UInt64)]=[(0,128),(512,128),(1024,128),
            (1152,128),(1279,128),(1280,256),(1536,512),(8192,512)]
        for (available,expected) in cases {
            precondition(MemoryReleaseBudget.step(available:available*MiB,reserve:512*MiB)==expected*MiB,
                         "Release budget at \(available) MiB")
        }
        precondition(MemoryReleaseBudget.step(available:UInt64.max,reserve:UInt64.max)==128*MiB)
        precondition(MemoryReleaseBudget.step(available:UInt64.max,reserve:UInt64.max/2+1)==128*MiB)
        func target(_ actual:UInt64,_ used:UInt64,_ available:UInt64,hold:Bool=false)->UInt64 {
            MemoryReleaseBudget.target(actual:actual*MiB,used:used*MiB,available:available*MiB,
                reserve:1024*MiB,minimum:2048*MiB,capacity:8192*MiB,holdRelease:hold)/MiB
        }
        precondition(target(2048,1676,362,hold:true)==2816,"Boot grows by measured demand")
        precondition(target(8192,1850,6341)==7680,"An open desktop with headroom gives back RAM")
        precondition(target(8192,1850,6341,hold:true)==8192,"Pressure grace delays release")
        precondition(target(3072,1810,1100)==3072,"A one-step fluctuation does not shrink RAM")
        precondition(target(3072,2920,152,hold:true)==3968,"Pressure grace still allows growth")
        precondition(target(8192,8060,132)==8192,"Configured maximum is respected")
        print("Memory policy: demand, pressure hold, release budget and capacity passed")
    }
}

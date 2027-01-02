import Foundation

// Fixed seed and repeated rows exercise both scoring and stable ordering of ties.
var seed: UInt64 = 1087
func vector(_ width: Int) -> [Float] {
    (0..<width).map { _ in
        seed = 6364136223846793005 &* seed &+ 1442695040888963407
        return Float(Int(seed >> 40) - 8388608) / 8388608
    }
}
let repetitions = Int(CommandLine.arguments.dropFirst().first ?? "25") ?? 25
var cases = [[String: Any]]()
for (n, width) in [(128,1024), (1024,1024), (4096,1024), (16384,1024), (4096,4096), (32768,1024)] {
    let v = (0..<1024).map { _ in KnowledgeVectorCodec.prepared(vector(width), dimensions: nil)! }
    var matrix = KnowledgeMatrix(dimensions:width)
    for i in 0..<n {
        matrix.append(id:Int64(i),source:Int64(i%13),vector:v[i%v.count])
    }
    for k in [20,50,100] {
        let q = KnowledgeVectorCodec.prepared(vector(width), dimensions:nil)!
        var times = [Double]()
        var answer = [(id:Int64,score:Float)]()
        for i in 0..<(repetitions + 4) {
            let start = DispatchTime.now().uptimeNanoseconds
            answer = matrix.top(k,for:q)
            let duration = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            precondition(answer.count == min(n,k))
            if i>=4 { times.append(duration) }
        }
        let sorted = times.sorted()
        cases.append(["rows":n,"dimensions":width,"limit":k,"milliseconds":times,
                      "p50_ms":sorted[sorted.count/2], "p95_ms":sorted[Int(ceil(Double(sorted.count)*0.95))-1],
                      "ids":answer.map(\.id), "scores":answer.map { $0.score.bitPattern }])
    }
}
let report: [String:Any] = ["warmups":4,"runs":cases,"workload":"retrieval","seed":1087]
FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject:report,options:[.sortedKeys]))

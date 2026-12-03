// 調査用: フォーカスを移し直す判断を1行ずつ書く。AXなど時間のかかる問い合わせはしない（記録で挙動のタイミングを変えないため）。
import Foundation

private let debugLogHandle: FileHandle? = {
    let path = "/tmp/nori-debug.log"
    if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
    let handle = FileHandle(forWritingAtPath: path)
    handle?.seekToEndOfFile()
    return handle
}()
private let debugLogFormat: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f }()

func debugLog(_ message: String) {
    debugLogHandle?.write("\(debugLogFormat.string(from: Date())) \(message)\n".data(using: .utf8)!)
}

import Foundation
import Darwin

@main struct ArcherCoreTests {
    static func main() throws {
        precondition(ArcherCore.ports("3000, 3000, 65535") == [3000, 65535])
        for bad in ["", "0", "65536", "-1", "80,", "1,2,3,4,5,6,7,8,9"] {
            precondition(ArcherCore.ports(bad) == nil)
        }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                precondition(bind(fd, $0, length) == 0)
                precondition(getsockname(fd, $0, &length) == 0)
            }
        }
        let port = UInt16(bigEndian: address.sin_port)
        precondition(!ArcherCore.listening(port))
        precondition(listen(fd, 1) == 0 && ArcherCore.listening(port))
        close(fd)

        var history = [String]()
        for i in 0...24 { ArcherCore.record(String(i), in: &history) }
        ArcherCore.record("15", in: &history)
        ArcherCore.record("   ", in: &history)
        ArcherCore.record(String(repeating: "z", count: 16385), in: &history)
        precondition(history.count == 20 && history.first == "15" && history.last == "5")
        precondition(ArcherCore.ignoredTypes.contains("org.nspasteboard.ConcealedType"))

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let first = try ArcherCore.capture("# Test 🧪", folder: root)
        let second = try ArcherCore.capture("Other", folder: root)
        let body = try String(contentsOf: first, encoding: .utf8)
        precondition(first != second && first.pathExtension == "md" && body == "# Test 🧪\n")
        let start = #"{"type":"event_msg","payload":{"type":"task_started"}}"#
        let end = #"{"type":"event_msg","payload":{"type":"task_complete"}}"#
        precondition(ArcherCore.status(Data(start.utf8)) == "Started")
        precondition(ArcherCore.status(Data("invalid".utf8)) == nil)
        let date = Date.now.ISO8601Format().prefix(10).replacingOccurrences(of: "-", with: "/")
        let dir = root.appendingPathComponent(date)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let log = String(repeating: "x", count: 150000) + "\n" + start + "\n" + end + "\n{"
        try Data(log.utf8).write(to: dir.appendingPathComponent("session-12345678.jsonl"))
        let events = try ArcherCore.sessions(in: root)
        precondition(events.count == 1 && events.first?.state == "Completed" && events.first?.id == "12345678")
        print("Passed port, clipboard, Markdown and Codex session checks")
    }
}

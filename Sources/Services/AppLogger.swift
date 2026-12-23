import Combine
import Foundation

@MainActor
final class AppLogger: ObservableObject {
    static let shared = AppLogger()

    @Published private(set) var entries: [String] = []

    private init() {}

    nonisolated static func log(_ tag: String, _ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        let timestamp = formatter.string(from: Date())
        let line = "\(timestamp) [\(tag)] \(message)"
        print(line)

        Task { @MainActor in
            let logger = AppLogger.shared
            logger.entries.append(line)
            if logger.entries.count > 150 {
                logger.entries.removeFirst(logger.entries.count - 150)
            }
        }
    }

    @MainActor
    func clear() {
        entries.removeAll()
    }

    var fullText: String {
        entries.joined(separator: "\n")
    }
}

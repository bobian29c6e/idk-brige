import AppKit

enum ResourceLoader {
    static func url(name: String, extension ext: String) -> URL? {
        if let bundled = Bundle.main.url(forResource: name, withExtension: ext) {
            return bundled
        }
        let sourceDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Resources", isDirectory: true)
        let source = sourceDirectory.appendingPathComponent("\(name).\(ext)")
        return FileManager.default.fileExists(atPath: source.path) ? source : nil
    }

    static func image(name: String) -> NSImage? {
        guard let url = url(name: name, extension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }
}

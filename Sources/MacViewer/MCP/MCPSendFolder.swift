import Foundation

/// The fixed folders of the file tools. `send_file` reads from one: agents name a
/// file inside it and never pass a path, so a wrong guess cannot send another file
/// on this Mac.
enum MCPSendFolder {
    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("MacViewer Send", isDirectory: true)
    }

    /// Where `save_file` puts files offered by the other computer.
    static var receivedURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("MacViewer Received", isDirectory: true)
    }

    static func create(_ folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    /// The regular file called `name` directly inside `folder`, or nil for paths,
    /// hidden files, folders and links that could lead elsewhere.
    static func file(named name: String, in folder: URL) -> URL? {
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("\0") else { return nil }
        let url = folder.appendingPathComponent(name, isDirectory: false)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
              values.isRegularFile == true else { return nil }
        return url
    }
}

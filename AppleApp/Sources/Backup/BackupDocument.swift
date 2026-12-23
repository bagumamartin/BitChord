import SwiftUI
import UniformTypeIdentifiers

/// The document the system save panel writes. The panel itself is the document
/// provider pick: iCloud Drive, Google Drive's file provider when its app is
/// installed, or any local folder — the app never talks to those services
/// directly and holds no grant of its own.
///
/// Kept in its own file so `BackupSnapshot.swift` stays pure Foundation and
/// the check scripts can compile the codec without the SwiftUI SDK.
struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    var text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        text = String(data: configuration.file.regularFileContents ?? Data(), encoding: .utf8) ?? "{}"
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

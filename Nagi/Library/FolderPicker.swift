import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Ask for access to the current folder, never for copies of its videos.
struct FolderPicker: UIViewControllerRepresentable {
    let finish: (URL?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        makePicker(delegate: context.coordinator)
    }

    func makePicker(delegate: Coordinator) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.delegate = delegate
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private var finish: ((URL?) -> Void)?

        init(_ finish: @escaping (URL?) -> Void) {
            self.finish = finish
        }

        private func complete(_ url: URL?) {
            let callback = finish
            finish = nil
            callback?(url)
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            complete(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            complete(nil)
        }
    }
}

import SwiftUI
import UIKit
import UniformTypeIdentifiers

public extension UTType {
    static let miBandRpk = UTType(importedAs: "com.xiaomi.vela.rpk")
    static let sqliteDB = UTType(importedAs: "org.sqlite.database")
}

/// Native UIKit presenter for UIDocumentPickerViewController:
/// - Avoids SwiftUI `.sheet` / `.formSheet` bugs on iOS 18+ when tapping "Mở" on folders.
/// - Copies picked files synchronously inside `didPickDocumentsAt`.
@MainActor
public final class NativeDocumentPicker: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    public static let shared = NativeDocumentPicker()

    public static var rpkFileTypes: [UTType] {
        uniqueTypes([
            UTType("com.xiaomi.vela.rpk"),
            UTType(filenameExtension: "rpk"),
            .zip,
            .archive,
            .data
        ])
    }

    public static var miFitnessFileTypes: [UTType] {
        uniqueTypes([
            UTType("org.sqlite.database"),
            UTType(filenameExtension: "sqlite"),
            UTType(filenameExtension: "sqlite3"),
            UTType(filenameExtension: "db"),
            .zip,
            .archive,
            .json,
            .propertyList,
            .plainText,
            .data
        ])
    }

    private var onPick: (([URL]) -> Void)?
    private var onCancel: (() -> Void)?
    private var copyPickedFilesToStableTemp = false

    private override init() {
        super.init()
    }

    public func presentFolderPicker(
        onPick: @escaping (URL) -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.allowsMultipleSelection = false
        present(
            picker,
            copyToStableTemp: false,
            onPick: { urls in
                if let first = urls.first {
                    onPick(first)
                }
            },
            onCancel: onCancel
        )
    }

    public func presentFilePicker(
        contentTypes: [UTType],
        allowsMultipleSelection: Bool = false,
        asCopy: Bool = true,
        onPick: @escaping ([URL]) -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        let safeTypes = contentTypes.isEmpty ? [UTType.data] : contentTypes
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: safeTypes, asCopy: asCopy)
        picker.allowsMultipleSelection = allowsMultipleSelection
        present(picker, copyToStableTemp: asCopy, onPick: onPick, onCancel: onCancel)
    }

    private func present(
        _ picker: UIDocumentPickerViewController,
        copyToStableTemp: Bool,
        onPick: @escaping ([URL]) -> Void,
        onCancel: (() -> Void)?
    ) {
        guard let presenter = Self.topMostViewController() else { return }
        if presenter is UIDocumentPickerViewController { return }

        self.onPick = onPick
        self.onCancel = onCancel
        self.copyPickedFilesToStableTemp = copyToStableTemp

        picker.shouldShowFileExtensions = true
        picker.delegate = self
        picker.presentationController?.delegate = self
        presenter.present(picker, animated: true)
    }

    public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let callback = onPick
        let shouldCopy = copyPickedFilesToStableTemp
        resetState()

        guard !urls.isEmpty else { return }
        if shouldCopy {
            let stableURLs = urls.map { Self.copyToStableTempLocation($0) ?? $0 }
            callback?(stableURLs)
        } else {
            callback?(urls)
        }
    }

    public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        let cancelCallback = onCancel
        resetState()
        cancelCallback?()
    }

    public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        resetState()
    }

    private func resetState() {
        onPick = nil
        onCancel = nil
        copyPickedFilesToStableTemp = false
    }

    private static func copyToStableTempLocation(_ sourceURL: URL) -> URL? {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory
            .appendingPathComponent("mibandnav-picked-\(UUID().uuidString)", isDirectory: true)
        let destURL = stagingDir.appendingPathComponent(sourceURL.lastPathComponent)
        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }
            try fm.copyItem(at: sourceURL, to: destURL)
            return destURL
        } catch {
            return nil
        }
    }

    private static func topMostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let root = activeScene?.windows.first(where: \.isKeyWindow)?.rootViewController
            ?? activeScene?.windows.first?.rootViewController

        var top = root
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }

    private static func uniqueTypes(_ types: [UTType?]) -> [UTType] {
        var seen = Set<String>()
        var result: [UTType] = []
        for item in types {
            guard let t = item, !seen.contains(t.identifier) else { continue }
            seen.insert(t.identifier)
            result.append(t)
        }
        return result
    }
}

public struct ShareSheet: UIViewControllerRepresentable {
    public let items: [Any]

    public init(items: [Any]) {
        self.items = items
    }

    public func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    public func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

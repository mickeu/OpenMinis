import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Share sheet

/// `UIActivityItemSource` for the package.
///
/// A bare `URL` is not enough: on iPad "Save to Files" resolves it through a
/// file-provider domain, which fails for an app-`tmp/` URL and saves an EMPTY
/// file — the failure mode already documented for skill export
/// ([T-ios-ipad-skill-export-file-empty-save]). Declaring the concrete UTI lets
/// the document picker copy the real bytes.
final class BackupActivityItemSource: NSObject, UIActivityItemSource {
    private let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
        super.init()
    }

    func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any {
        fileURL
    }

    func activityViewController(_ controller: UIActivityViewController,
                                itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        fileURL
    }

    func activityViewController(_ controller: UIActivityViewController,
                                dataTypeIdentifierForActivityType activityType: UIActivity.ActivityType?) -> String {
        BackupDelivery.contentTypeIdentifier
    }

    func activityViewController(_ controller: UIActivityViewController,
                                subjectForActivityType activityType: UIActivity.ActivityType?) -> String {
        fileURL.lastPathComponent
    }
}

/// Share sheet for a backup package.
struct BackupShareSheet: UIViewControllerRepresentable {
    let url: URL
    var onDismiss: (() -> Void)?

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(
            activityItems: [BackupActivityItemSource(fileURL: url)],
            applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in onDismiss?() }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// "Save to Files" — `UIDocumentPickerViewController` in export mode, the same
/// component the session export already uses.
struct BackupDocumentExportPicker: UIViewControllerRepresentable {
    let url: URL
    var onDismiss: (() -> Void)?

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url])
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onDismiss: onDismiss) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onDismiss: (() -> Void)?
        init(onDismiss: (() -> Void)?) { self.onDismiss = onDismiss }

        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            onDismiss?()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onDismiss?()
        }
    }
}

// MARK: - Folder picker presenter

/// 「选文件夹」用的 UIKit 弹窗：直接从当前最顶层 VC `present`
/// `UIDocumentPickerViewController(forOpeningContentTypes: [.folder])`。
///
/// 自签环境里把这个选择器作为 SwiftUI `.sheet` 的内容（UIViewControllerRepresentable）
/// 时，点「打开」后 delegate 不回调（无报错、无反应）；直接 present 走 UIKit 自己的
/// 呈现路径，回调由本类的 delegate 方法接住。
final class FolderPickerPresenter: NSObject, UIDocumentPickerDelegate {
    static let shared = FolderPickerPresenter()

    /// 回调 URL，用户取消时回调 nil。
    private var completion: ((URL?) -> Void)?
    /// 选择器期间的后台断言：日志里按「打开」时宿主 app 被判进入后台
    /// （DocumentManager「App did enter background」→ invalidateConnection），
    /// 连接被掐断后回调永远不回来；选文件那条因为 asCopy 先复制副本才没踩到。
    private var bgTask: UIBackgroundTaskIdentifier = .invalid

    override private init() { super.init() }

    func pick(_ completion: @escaping (URL?) -> Void) {
        DispatchQueue.main.async {
            guard let host = Self.topViewController() else {
                completion(nil)
                return
            }
            self.completion = completion
            self.bgTask = UIApplication.shared.beginBackgroundTask(withName: "folder-picker") { [weak self] in
                self?.endBackgroundTask()
            }
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
            picker.delegate = self
            picker.allowsMultipleSelection = false
            picker.modalPresentationStyle = .fullScreen
            host.present(picker, animated: true)
        }
    }

    private func endBackgroundTask() {
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let cb = completion
        completion = nil
        endBackgroundTask()
        cb?(urls.first)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        let cb = completion
        completion = nil
        endBackgroundTask()
        cb?(nil)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap(\.windows)
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first else { return nil }
        var top = window.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}

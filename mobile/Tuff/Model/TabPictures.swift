import UIKit

/// The tabs' pictures on disk, one JPEG per open tab, so the tab view shows the pages as they were left
/// before they're loaded again. Left out of the phone's backups: they'd only be old pictures.
enum TabPictures {
    private static let folder: URL = {
        var folder = Paths.appSupport.appendingPathComponent("TabPictures", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        return folder
    }()
    /// One at a time and in order, so a tab's newest picture is the one that stays.
    private static let queue = DispatchQueue(label: "tuff.tab-pictures", qos: .utility)

    static func file(for id: UUID) -> URL {
        folder.appendingPathComponent(id.uuidString).appendingPathExtension("jpg")
    }

    /// Ready to draw, so showing it doesn't hold up an animation.
    static func read(_ id: UUID) async -> UIImage? {
        await withCheckedContinuation { continuation in
            queue.async(qos: .userInitiated) {
                let image = (try? Data(contentsOf: file(for: id))).flatMap { UIImage(data: $0, scale: 3) }
                continuation.resume(returning: image?.preparingForDisplay() ?? image)
            }
        }
    }

    /// `completion` is told, on the main thread, whether it was saved.
    static func write(_ image: UIImage, for id: UUID, completion: @escaping @MainActor (Bool) -> Void) {
        queue.async {
            let saved = image.jpegData(compressionQuality: 0.75)
                .map { (try? $0.write(to: file(for: id), options: .atomic)) != nil } ?? false
            DispatchQueue.main.async { completion(saved) }
        }
    }

    static func remove(_ id: UUID) {
        queue.async { try? FileManager.default.removeItem(at: file(for: id)) }
    }

    static func sweep(keeping ids: Set<UUID>) {
        let live = Set(ids.map { $0.uuidString + ".jpg" })
        queue.async {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !live.contains(name) {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
        }
    }
}

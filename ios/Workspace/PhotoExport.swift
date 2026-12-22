import ImageIO
import Photos
import SwiftUI
import UniformTypeIdentifiers

enum PhotoExport: LocalizedError {
    case invalid, unavailable, denied

    var errorDescription: String? {
        switch self {
        case .invalid: "图片格式或内容无效，无法存入相册。"
        case .unavailable: "暂时未能存入相册，可通过分享菜单存到「文件」。"
        case .denied: "未获添加照片权限，可在 iPhone 设置中允许 Workspace 添加照片。"
        }
    }

    static func supports(_ name: String) -> Bool {
        ["jpg", "jpeg", "heif", "heic", "png", "gif", "tif", "tiff"].contains((name as NSString).pathExtension.lowercased())
    }

    static func validate(_ url: URL, file: Delivery) throws {
        try file.validate()
        guard url.lastPathComponent == file.name, supports(file.name),
              let expected = UTType(filenameExtension: url.pathExtension),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let encoding = CGImageSourceGetType(source),
              let actual = UTType(encoding as String),
              actual.conforms(to: expected) || expected.conforms(to: actual),
              CGImageSourceGetCount(source) > 0, CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceCopyPropertiesAtIndex(source, 0, nil) != nil else { throw PhotoExport.invalid }
        guard try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(exactly: file.size),
              try Downloads.checksum(url) == file.sha256 else { throw NodeError.integrity }
    }

    static func save(_ url: URL, file: Delivery) async throws {
        try await Task.detached { try validate(url, file: file) }.value
        try Task.checkCancellation()
        let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard access == .authorized || access == .limited else { throw PhotoExport.denied }
        try Task.checkCancellation()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, fileURL: url, options: nil)
            }
        } catch { throw PhotoExport.unavailable }
    }
}

struct SaveDeliveryPhoto: View {
    let url: URL
    let file: Delivery
    @State private var writing = false
    @State private var saved = false
    @State private var issue: String?

    var body: some View {
        if saved {
            Label("已存入相册", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        } else {
            Button(writing ? "正在保存图片…" : "保存图片到相册", systemImage: "photo.badge.plus") { writing = true }
                .disabled(writing)
                .accessibilityIdentifier("saveDeliveryPhoto")
                .task(id: writing) {
                    guard writing else { return }
                    defer { writing = false }
                    issue = nil
                    do {
                        try await PhotoExport.save(url, file: file)
                        saved = true
                    } catch { if !Task.isCancelled { issue = error.localizedDescription } }
                }
            if let issue { Text(issue).font(.callout).foregroundStyle(.secondary) }
        }
    }
}

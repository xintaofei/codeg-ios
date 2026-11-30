import PhotosUI
import SwiftUI

/// "Attach image" for a to-do's description or a note: picked photos are
/// prepared like a chat's (downscaled, re-encoded — `AttachmentPrep`) into
/// `image` blocks, off the main work; `attach` is told how many were picked
/// and gets the preparation to run (the owner counts it as in progress).
struct TaskImagePickerButton: View {
    /// How many more fit (the count cap).
    let remaining: Int
    let attach: (_ requested: Int, _ prepare: @escaping @Sendable () async -> [JSONValue]) -> Void
    @State private var items: [PhotosPickerItem] = []

    var body: some View {
        PhotosPicker(selection: $items, maxSelectionCount: max(1, remaining), matching: .images) {
            Label("Attach image", systemImage: "photo.badge.plus")
                .font(.subheadline.weight(.medium))
        }
        .disabled(remaining <= 0)
        .tint(Theme.accent)
        .onChange(of: items) { _, picked in
            guard !picked.isEmpty else { return }
            items = []
            attach(picked.count) {
                var blocks: [JSONValue] = []
                for item in picked {
                    guard let data = try? await item.loadTransferable(type: Data.self),
                          let prepared = AttachmentPrep.make(fromImageData: data, name: "image") else { continue }
                    blocks.append(DescriptionBlocks.image(base64: prepared.base64, mimeType: prepared.mimeType))
                }
                return blocks
            }
        }
    }
}

/// A row of image thumbnails, each named ("Image 2") so a merged set can be
/// told apart, with a remove button when `onRemove` is given. A picked image
/// shows itself; a stored one (an upload the server holds) a placeholder.
struct TaskImageStrip: View {
    let images: [JSONValue]
    var onRemove: ((Int) -> Void)?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(images.enumerated()), id: \.offset) { index, image in
                    VStack(spacing: 4) {
                        ZStack(alignment: .topTrailing) {
                            thumbnail(image)
                                .frame(width: 64, height: 64)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous).stroke(Theme.hairline, lineWidth: 1))
                            if let onRemove {
                                Button { onRemove(index) } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, .black.opacity(0.6))
                                }
                                .buttonStyle(.plain)
                                .padding(3)
                                .accessibilityLabel("Remove image")
                            }
                        }
                        Text("Image \(index + 1)").font(.caption2).foregroundStyle(Theme.textTertiary)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func thumbnail(_ image: JSONValue) -> some View {
        if let base64 = image["data"]?.stringValue, let data = Data(base64Encoded: base64), let ui = UIImage(data: data) {
            Image(uiImage: ui).resizable().scaledToFill()
        } else {
            ZStack {
                Theme.surface
                Image(systemName: "photo").foregroundStyle(Theme.textTertiary)
            }
        }
    }
}

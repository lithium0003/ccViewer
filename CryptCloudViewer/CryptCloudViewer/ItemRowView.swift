import SwiftUI
import RemoteCloud

extension ItemKind {
    var tintColor: Color {
        switch self {
        case .folder: return .blue
        case .archive: return .orange
        case .video: return .purple
        case .audio: return .pink
        case .image: return .green
        case .pdf: return .red
        case .code: return .indigo
        case .text: return .teal
        case .other: return .secondary
        }
    }
}

struct ItemRowView: View {
    let item: RemoteDataDTO
    let dateFormatter: DateFormatter
    let byteFormatter: ByteCountFormatter

    var body: some View {
        let kind = ItemKind.classify(isFolder: item.folder, hasSubitems: item.hasSubitems, ext: item.ext, name: item.name)
        let subtitle = ItemSubtitle.format(isFolder: item.folder, mdate: item.mdate, size: item.size, subinfo: item.subinfo, dateFormatter: dateFormatter, byteFormatter: byteFormatter)
        HStack(spacing: 12) {
            Image(systemName: kind.symbolName)
                .font(.title3)
                .foregroundStyle(kind.tintColor)
                .frame(width: 28, alignment: .center)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.name ?? "")
                    .font(.headline)
                    .lineLimit(2)
                Text(verbatim: subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

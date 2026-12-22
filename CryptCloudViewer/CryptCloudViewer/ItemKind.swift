import Foundation
internal import UniformTypeIdentifiers

enum ItemKind: Equatable {
    case folder, archive, video, audio, image, pdf, code, text, other

    static let codeExtensions: Set<String> = [
        "js", "jsx", "mjs", "cjs", "ts", "tsx", "html", "htm", "xml", "svg",
        "css", "scss", "sass", "less", "styl", "json", "json5", "yaml", "yml", "toml",
        "php", "rb", "py", "pyw", "gql", "graphql", "proto",

        "c", "h", "cpp", "hpp", "cc", "cxx", "hh", "hxx", "cs", "java", "kt", "kts",
        "swift", "go", "rs", "d", "nim", "zig", "m", "mm", "v", "sv", "vhd", "vhdl",

        "sh", "bash", "zsh", "fish", "ps1", "psm1", "bat", "cmd", "dockerfile",
        "nginx", "conf", "ini", "properties", "pf", "mk", "makefile", "cmake",

        "hs", "lhs", "ml", "mli", "clj", "cljs", "cljc", "edn", "ex", "exs",
        "erl", "hrl", "fs", "fsi", "fsscript", "lisp", "lsp", "scm", "ss", "rkt",

        "f", "for", "f77", "f90", "f95", "f03", "f08", "m", "mat", "jl", "r",
        "tex", "sty", "cls", "sql", "pls", "plsql", "gcode", "nc",

        "pas", "pp", "inc", "dpr", "as", "ahk", "au3", "basic", "bas", "vb",
        "vbs", "vbe", "lua", "tcl", "tk", "pl", "pm", "elm", "cr", "dart",
        "gd", "gml", "groovy", "gradle", "haml", "hbs", "handlebars", "twig",
        "blade", "sol", "wast", "wasm", "diff", "patch",
    ]

    private static let archiveExtensions: Set<String> = ["zip", "7z", "rar", "tar", "gz", "bz2", "xz", "cbz", "cbr", "cue"]
    private static let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "avi", "3gp", "mkv", "webm", "flv", "wmv", "ts", "m2ts"]
    private static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "wav", "opus", "ogg", "flac", "alac", "wma"]
    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "bmp", "tif", "tiff", "webp", "heic"]
    private static let textExtensions: Set<String> = ["md", "txt", "rtf", "csv"]

    static func classify(isFolder: Bool, hasSubitems: Bool, ext: String?, name: String?) -> ItemKind {
        if isFolder { return .folder }
        if hasSubitems { return .archive }

        let trimmed = ext.map { $0.hasPrefix(".") ? String($0.dropFirst()) : $0 } ?? ""
        let e = (trimmed.isEmpty ? ((name ?? "") as NSString).pathExtension : trimmed).lowercased()
        if e.isEmpty { return .other }

        let type = UTType(filenameExtension: e)
        func conforms(_ targets: UTType...) -> Bool {
            guard let type else { return false }
            return targets.contains { type.conforms(to: $0) }
        }

        if archiveExtensions.contains(e) || conforms(.archive) { return .archive }
        if videoExtensions.contains(e) || conforms(.movie, .video) { return .video }
        if audioExtensions.contains(e) || conforms(.audio) { return .audio }
        if imageExtensions.contains(e) || conforms(.image) { return .image }
        if e == "pdf" || conforms(.pdf) { return .pdf }
        if codeExtensions.contains(e) || conforms(.sourceCode) { return .code }
        if textExtensions.contains(e) || conforms(.plainText, .text) { return .text }
        return .other
    }

    var symbolName: String {
        switch self {
        case .folder: return "folder.fill"
        case .archive: return "doc.zipper"
        case .video: return "film"
        case .audio: return "music.note"
        case .image: return "photo"
        case .pdf: return "doc.richtext"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .text: return "doc.text"
        case .other: return "doc"
        }
    }
}

enum ItemSubtitle {
    static func format(isFolder: Bool, mdate: Date?, size: Int64, subinfo: String?, dateFormatter: DateFormatter, byteFormatter: ByteCountFormatter) -> String {
        var parts: [String] = []
        if let mdate {
            parts.append(dateFormatter.string(from: mdate))
        }
        if isFolder {
            parts.append("folder")
        }
        else {
            parts.append(byteFormatter.string(fromByteCount: size))
            if let info = subinfo?.trimmingCharacters(in: .whitespacesAndNewlines), !info.isEmpty {
                parts.append(info)
            }
        }
        return parts.joined(separator: " · ")
    }
}

import Foundation

private func check(_ condition: Bool, _ message: String = "", line: Int = #line) {
    if !condition {
        print("FAIL line \(line): \(message)")
        exit(1)
    }
}

private func kind(_ ext: String?, name: String? = nil, folder: Bool = false, subitems: Bool = false) -> ItemKind {
    ItemKind.classify(isFolder: folder, hasSubitems: subitems, ext: ext, name: name)
}

@main struct ItemKindTests {
    static func main() {
        check(kind("mp4", folder: true) == .folder, "folder wins over ext")
        check(kind("mp4", subitems: true) == .archive, "subitems wins over ext")
        check(kind(nil, name: "Movie.MKV") == .video, "falls back to name")
        check(kind("", name: "song.flac") == .audio, "empty ext falls back to name")
        check(kind(".PDF") == .pdf, "leading dot and uppercase")
        check(kind(nil, name: "README") == .other, "no extension")
        check(kind(nil, name: nil) == .other)

        for e in ["mp4", "mov", "mkv", "webm", "flv", "wmv", "ts", "m2ts", "avi"] {
            check(kind(e) == .video, e)
        }
        for e in ["mp3", "m4a", "wav", "opus", "ogg", "flac", "alac", "wma"] {
            check(kind(e) == .audio, e)
        }
        for e in ["jpg", "png", "gif", "webp", "heic"] {
            check(kind(e) == .image, e)
        }
        for e in ["zip", "7z", "rar", "tar", "gz", "bz2", "xz", "cbz", "cbr", "cue"] {
            check(kind(e) == .archive, e)
        }
        for e in ["swift", "py", "js", "json", "c", "go", "rs", "sh", "html"] {
            check(kind(e) == .code, e)
        }
        for e in ["txt", "md", "rtf", "csv"] {
            check(kind(e) == .text, e)
        }
        check(kind("qqzz") == .other)

        check(ItemKind.folder.symbolName == "folder.fill")
        check(ItemKind.other.symbolName == "doc")

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(identifier: "UTC")
        df.dateFormat = "yyyy/MM/dd HH:mm:ss"
        let bf = ByteCountFormatter()
        bf.allowedUnits = [.useAll]
        bf.countStyle = .file
        let date = Date(timeIntervalSince1970: 0)
        let size = bf.string(fromByteCount: 1_234_567)

        func subtitle(folder: Bool, _ mdate: Date?, _ subinfo: String?) -> String {
            ItemSubtitle.format(isFolder: folder, mdate: mdate, size: 1_234_567, subinfo: subinfo, dateFormatter: df, byteFormatter: bf)
        }

        check(subtitle(folder: true, date, "x") == "1970/01/01 00:00:00 · folder")
        check(subtitle(folder: true, nil, nil) == "folder")
        check(subtitle(folder: false, date, nil) == "1970/01/01 00:00:00 · \(size)")
        check(subtitle(folder: false, nil, nil) == size)
        check(subtitle(folder: false, date, " 3 tracks ") == "1970/01/01 00:00:00 · \(size) · 3 tracks")
        check(subtitle(folder: false, nil, "  \t") == size, "blank subinfo dropped")

        let full = subtitle(folder: false, date, "info")
        check(!full.contains("\t"), "no tabs")
        check(!full.contains("bytes") && !full.contains("1,234,567") && !full.contains("1234567"), "no raw byte count")
        print("PASS item kind")
    }
}

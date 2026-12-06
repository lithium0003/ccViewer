//
//  WebVTT.swift
//  ffconverter
//
//  Created by rei8 on 2019/11/13.
//  Copyright © 2019 lithium03. All rights reserved.
//

import Foundation

// WebVTT subtitle playlist that follows the segments of the main TS stream.
// The segment boundaries are decided by the main stream (video, or audio for sound only):
// every time the main stream lists a segment [t1, t2), close_segment(t1:t2:) writes the
// subtitle segment of the same range and lists it with the same duration.
// A range without any cue becomes an empty WebVTT file (header only), which is valid in HLS.
class WebVTTwriter {
    let dest_url: URL
    let time_hint: Double
    var last_write_m3u8 = -1
    var isFinished = false

    struct Cue {
        let start: Double
        let end: Double
        let text: String
    }
    // cues not yet written, or still shown after the last written segment
    var cues: [Cue] = []
    var segment_count = 0
    var finalized = false

    let writeQueue = DispatchQueue(label: "write")

    init(dest: URL, time_hint: Double) {
        dest_url = dest
        self.time_hint = time_hint
    }

    func write_m3u8(duration: Double) {
        let m3u8file = OutputStream(url: dest_url.appendingPathComponent("stream.m3u8"), append: last_write_m3u8 < 0 ? false : true)
        m3u8file?.open()
        defer {
            m3u8file?.close()
        }
        if last_write_m3u8 < 0 {
            let header = [
                "#EXTM3U",
                "#EXT-X-VERSION:3",
                "#EXT-X-TARGETDURATION:\(Int(time_hint))",
                "#EXT-X-MEDIA-SEQUENCE:0",
                "#EXT-X-PLAYLIST-TYPE:EVENT",
                ].joined(separator: "\r\n")+"\r\n"
            let data = Array(header.utf8)
            m3u8file?.write(data, maxLength: data.count)
            last_write_m3u8 = 0
        }
        let entry = [
            "#EXTINF:\(String(format: "%.5f", duration)),",
            String(format: "stream%08d.vtt", last_write_m3u8),
            ].joined(separator: "\r\n")+"\r\n"
        let data = Array(entry.utf8)
        m3u8file?.write(data, maxLength: data.count)
        last_write_m3u8 += 1
    }

    func write_segment(t1: Double, t2: Double) {
        // a cue goes to every segment it overlaps.
        // A cue that arrived late (it starts before t1) goes to the current segment.
        let selected = cues.filter { $0.start < t2 }
        // keep the cues that continue into the next segments
        cues = cues.filter { $0.end > t2 }

        var content = "WEBVTT\r\n\r\n"
        for cue in selected {
            content += "\(convert_timestamp(t: cue.start)) --> \(convert_timestamp(t: cue.end))\r\n" + cue.text + "\r\n\r\n"
        }
        let outfile = OutputStream(url: dest_url.appendingPathComponent(String(format: "stream%08d.vtt", segment_count)), append: false)
        outfile?.open()
        let data = Array(content.utf8)
        outfile?.write(data, maxLength: data.count)
        outfile?.close()
        segment_count += 1
        write_m3u8(duration: t2 - t1)
    }

    // called when the main stream lists its segment [t1, t2)
    func close_segment(t1: Double, t2: Double) {
        writeQueue.async {
            if self.finalized { return }
            self.write_segment(t1: t1, t2: t2)
        }
    }

    func finalize() {
        writeQueue.sync {
            if finalized { return }
            finalized = true
            if last_write_m3u8 < 0 {
                // the main stream listed nothing: put every cue into one segment
                let end = max(1, cues.map(\.end).max() ?? 0)
                write_segment(t1: 0, t2: end)
            }
            let m3u8file = OutputStream(url: dest_url.appendingPathComponent("stream.m3u8"), append: true)
            m3u8file?.open()
            defer {
                m3u8file?.close()
            }
            let entry = [
                "#EXT-X-ENDLIST",
                ].joined(separator: "\r\n")+"\r\n"
            let data = Array(entry.utf8)
            m3u8file?.write(data, maxLength: data.count)
            isFinished = true
        }
    }

    func convert_timestamp(t: Double) -> String {
        let hour = Int(t / 3600)
        let min = Int((t - Double(hour) * 3600) / 60)
        let sec = Int(t - Double(hour * 3600 + min * 60))
        let msec = Int((t - Double(hour * 3600 + min * 60 + sec)) * 1000)
        return String(format: "%02d:%02d:%02d.%03d", hour, min, sec, msec)
    }

    func sanitize_str(str: String) -> String {
        var str2 = str.replacingOccurrences(of: "&", with: "＆")
        str2 = str2.replacingOccurrences(of: "<", with: "＜")
        str2 = str2.replacingOccurrences(of: ">", with: "＞")
        return str2
    }

    func write_text(caption: String, pts_start: Double, pts_end: Double) {
        if caption.filter({ !$0.isWhitespace }).isEmpty { return }
        writeQueue.async {
            if self.finalized { return }
            self.cues.append(Cue(start: pts_start, end: pts_end, text: self.sanitize_str(str: caption)))
        }
    }
}

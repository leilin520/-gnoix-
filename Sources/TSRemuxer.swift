//
//  TSRemuxer.swift
//  VideoSnifferBrowser
//
//  MPEG-TS -> MP4 重封装（不重编码）：自己解析 TS（PAT/PMT/PES）、
//  抽 H.264/H.265 视频与 AAC 音频的样本，写 MP4 盒子（ftyp/moov/mdat）。
//
//  为什么不用 AVAssetExportSession（v1.2.2 及以前三条路都失败）：
//  用户那条流合并后文件头是 47 40 11 10 00 42 F0 25 ... 46 46 6D 70 65 67
//  （"FFmpeg"），是合法的 FFmpeg 封装 MPEG-TS（首包是 DVB SDT），解密与容器
//  都没问题；但 AVFoundation 用 AVURLAsset 解析这种裸拼接的 MPEG-TS 就是
//  给 0 条轨道（改 .ts 扩展名、补 video/mp2t MIME 提示都没用）。所以 v1.3.0
//  起 TS 转 MP4 改走本文件的重封装；AVAssetExportSession 只留作最后兜底。
//
//  设计要点：
//  - 流式 I/O：输入按块读、样本边抽边写临时 mdat 文件，内存里只留样本表；
//    合并文件可以到 ~700 MB，不能整文件读进内存。
//  - moov 在 mdat 前（faststart）：先把样本写临时文件并建样本表，再组装
//    ftyp + moov + mdat；co64 固定 8 字节，moov 大小与偏移值无关，可先量后写。
//  - 每个样本一个 chunk（stsc 一条记录），样本按到达（解码）顺序交错写，
//    stco/co64 一样本一条——表略大但简单可靠，本地播放/拖动都正常。
//  - 时间戳：PTS/DTS 是 33 位 90kHz，做回绕展开；视频轨 timescale 90000，
//    stts 用 DTS 差分，ctts 用 PTS-DTS；音频轨 timescale = 采样率，
//    stts 用 PTS 间距换算；两轨起始偏移用 elst（空编辑 + media_time）对齐，
//    保持原始音画同步。
//  - 支持：H.264（0x1B）+ AAC ADTS（0x0F）必备，H.265（0x24）一并支持；
//    其它编码（MPEG-2/AV1/MP3/AC-3/LATM 等）明确报错并写明流类型，
//    外层保留 .ts 兜底。
//  - 本逻辑先用 Python 原型在真实 FFmpeg TS（H.264/H.265 + AAC、单/双声道、
//    AUD、HLS 分片拼接、纯视频）上验证过：ffprobe 轨道/时长/帧数正确，
//    全片解码无错误，音画相对偏移与源 TS 一致。Swift 版是同一算法的移植。
//

import Foundation

/// 重封装失败原因（文案会进任务备注，用户截图就能看懂卡在哪）。
enum TSRemuxError: LocalizedError {
    /// 视频编码不支持（带上 PMT 里看到的全部流类型，方便诊断）。
    case unsupportedVideoCodec([UInt8])
    /// 音频编码不支持（带流类型）：宁可失败留 .ts，也不生成没声音的 MP4。
    case unsupportedAudioCodec(UInt8)
    case noVideoStream
    case noSamples(String)
    case invalidStream(String)
    case ioError(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedVideoCodec(let types):
            let list = types.map { Self.streamTypeName($0) }.joined(separator: "、")
            return "视频编码暂不支持转换（流类型：\(list)）"
        case .unsupportedAudioCodec(let type):
            return "音频编码暂不支持转换（流类型：\(Self.streamTypeName(type))），无法生成带声音的 MP4"
        case .noVideoStream:
            return "合并文件中没有视频流"
        case .noSamples(let detail):
            return detail
        case .invalidStream(let detail):
            return detail
        case .ioError(let detail):
            return detail
        }
    }

    private static func streamTypeName(_ type: UInt8) -> String {
        let name: String?
        switch type {
        case 0x01: name = "MPEG-1 视频"
        case 0x02: name = "MPEG-2 视频"
        case 0x03, 0x04: name = "MP3 音频"
        case 0x06: name = "私有数据（可能是 AC-3/字幕）"
        case 0x0F: name = "AAC 音频"
        case 0x10: name = "MPEG-4 视频"
        case 0x11: name = "AAC LATM 音频"
        case 0x1B: name = "H.264 视频"
        case 0x24: name = "H.265 视频"
        case 0x42: name = "AVS 视频"
        case 0x81: name = "AC-3 音频"
        default: name = nil
        }
        let hex = String(format: "0x%02X", Int(type))
        return name.map { "\($0) \(hex)" } ?? hex
    }
}

enum TSRemuxer {

    /// 把合并好的 MPEG-TS 重封装为 MP4（不重编码）。
    /// 在后台队列跑（700 MB 文件不能堵主线程/协作池）；取消通过标志位传递，
    /// 中途取消会删掉临时文件与半成品输出。
    /// - Parameter progress: 0...1（解复用占 0...0.9，最后组装占 0.9...1）。
    static func remux(
        tsURL: URL,
        to destURL: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let flag = CancellationFlag()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let session = Session(
                            tsURL: tsURL,
                            destURL: destURL,
                            progress: progress,
                            isCancelled: { flag.isCancelled }
                        )
                        try session.run()
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    /// 跨线程取消标志（外层 Task 取消 -> 后台重封装尽快停下）。
    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    // MARK: - 样本表

    private struct Sample {
        var offset: UInt64  // 在临时 mdat 载荷中的偏移
        var size: UInt32
        var dts: Int64      // 90kHz，已展开回绕
        var pts: Int64      // 90kHz，已展开回绕
        var sync: Bool
    }

    /// 33 位时间戳回绕展开：以首个原始值为起点累加带符号差分。
    private struct TimestampUnwrapper {
        private var lastRaw: Int64?
        private var accumulated: Int64 = 0

        mutating func unwrap(_ raw: Int64) -> Int64 {
            guard let last = lastRaw else {
                lastRaw = raw
                accumulated = raw
                return accumulated
            }
            accumulated += Self.wrapDiff(raw, last)
            lastRaw = raw
            return accumulated
        }

        static func wrapDiff(_ a: Int64, _ b: Int64) -> Int64 {
            var diff = (a - b) & ((Int64(1) << 33) - 1)
            if diff >= (Int64(1) << 32) {
                diff -= Int64(1) << 33
            }
            return diff
        }
    }

    // MARK: - 会话（一次重封装的全部状态）

    private final class Session {
        private let tsURL: URL
        private let destURL: URL
        private let progress: @Sendable (Double) -> Void
        private let isCancelled: () -> Bool

        // 解复用状态
        private var pmtPID: UInt16?
        private var streamTypes: [UInt16: UInt8] = [:]
        private var videoPID: UInt16?
        private var videoType: UInt8 = 0
        private var audioPID: UInt16?
        private var pesBuffers: [UInt16: [UInt8]] = [:]

        // 视频配置与样本
        private var vps: [UInt8]?
        private var sps: [UInt8]?
        private var pps: [UInt8]?
        private var width = 0
        private var height = 0
        private var hevcPTL: HEVCProfileTierLevel?
        private var startedVideo = false
        private var videoSamples: [Sample] = []
        private var videoUnwrapper = TimestampUnwrapper()

        // 音频配置与样本
        private var audioSpecificConfig: [UInt8]?
        private var sampleRate = 0
        private var channels = 0
        private var audioSamples: [Sample] = []
        private var audioUnwrapper = TimestampUnwrapper()

        // 临时 mdat
        private var tempHandle: FileHandle?
        private var tempURL: URL?
        private var mdatBytesWritten: UInt64 = 0
        /// 是否已开始写输出文件（失败清理时只删自己创建的半成品，
        /// 不能误删调用方预先存在的同名文件）。
        private var destCreated = false

        init(tsURL: URL, destURL: URL,
             progress: @escaping @Sendable (Double) -> Void,
             isCancelled: @escaping () -> Bool) {
            self.tsURL = tsURL
            self.destURL = destURL
            self.progress = progress
            self.isCancelled = isCancelled
        }

        func run() throws {
            let fm = FileManager.default
            guard let input = try? FileHandle(forReadingFrom: tsURL) else {
                throw TSRemuxError.ioError("无法读取合并文件")
            }
            defer { try? input.close() }

            let attributes = try? fm.attributesOfItem(atPath: tsURL.path)
            let fileSize = (attributes?[.size] as? NSNumber)?.int64Value ?? 0

            // 临时 mdat 放输入文件同目录（Downloads/tmp/），不进“已下载”列表。
            let temp = tsURL.deletingLastPathComponent()
                .appendingPathComponent("remux-\(UUID().uuidString).mdat")
            tempURL = temp
            guard fm.createFile(atPath: temp.path, contents: nil),
                  let handle = try? FileHandle(forWritingTo: temp) else {
                throw TSRemuxError.ioError("无法创建重封装临时文件")
            }
            tempHandle = handle

            do {
                try demux(input: input, fileSize: fileSize)
                try? handle.close()
                tempHandle = nil
                try validateAndAssemble(tempURL: temp)
            } catch {
                try? handle.close()
                tempHandle = nil
                try? fm.removeItem(at: temp)
                // 半成品输出也删掉，不能留一个播不了的 .mp4 冒充成功；
                // 但只删自己创建的（组装开始前失败时 dest 可能原本就存在）。
                if destCreated {
                    try? fm.removeItem(at: destURL)
                }
                throw error
            }
            try? fm.removeItem(at: temp)
            progress(1)
        }

        // MARK: 解复用

        private func demux(input: FileHandle, fileSize: Int64) throws {
            var buffer: [UInt8] = []
            buffer.reserveCapacity(2 << 20)
            var offset = 0  // buffer 中已消费的前缀长度
            var bytesRead: Int64 = 0

            while true {
                if isCancelled() { throw CancellationError() }
                let chunk = input.readData(ofLength: 2 << 20)
                if chunk.isEmpty { break }
                bytesRead += Int64(chunk.count)
                buffer.append(contentsOf: chunk)
                try processPackets(buffer: &buffer, offset: &offset, final: false)
                // 定期压掉已消费前缀，避免 buffer 无限长。
                if offset > (1 << 20) {
                    buffer.removeFirst(offset)
                    offset = 0
                }
                if fileSize > 0 {
                    progress(min(0.9, Double(bytesRead) / Double(fileSize) * 0.9))
                }
            }
            try processPackets(buffer: &buffer, offset: &offset, final: true)
            // 冲掉最后未完的 PES。
            if let pid = videoPID { try finishPES(pid: pid) }
            if let pid = audioPID { try finishPES(pid: pid) }
        }

        /// 处理 buffer 中完整的 188 字节包；同步丢失时重同步到下一个 0x47
        /// （要求再隔 188 字节也是 0x47，避免把载荷里的 0x47 误认成包头）。
        private func processPackets(buffer: inout [UInt8], offset: inout Int, final: Bool) throws {
            while buffer.count - offset >= 188 {
                if buffer[offset] != 0x47 {
                    // 找下一个可信的同步位置
                    var found: Int?
                    var i = offset + 1
                    while i + 188 <= buffer.count {
                        if buffer[i] == 0x47 && (i + 188 >= buffer.count || buffer[i + 188] == 0x47) {
                            found = i
                            break
                        }
                        i += 1
                    }
                    guard let syncAt = found else {
                        if final {
                            offset = buffer.count
                        } else {
                            // 留最后 187 字节等下一块数据再判断
                            offset = max(offset, buffer.count - 187)
                        }
                        return
                    }
                    offset = syncAt
                    continue
                }
                let packet = Array(buffer[offset..<(offset + 188)])
                offset += 188
                try processPacket(packet)
            }
        }

        private func processPacket(_ packet: [UInt8]) throws {
            let pusi = (packet[1] >> 6) & 0x01 == 1
            let pid = (UInt16(packet[1] & 0x1F) << 8) | UInt16(packet[2])
            let adaptationControl = (packet[3] >> 4) & 0x03
            guard adaptationControl != 0 else { return }
            var payloadOffset = 4
            if adaptationControl == 2 || adaptationControl == 3 {
                payloadOffset += 1 + Int(packet[4])
                if adaptationControl == 2 { return }  // 只有自适应字段，无载荷
            }
            guard payloadOffset < 188 else { return }
            let payload = Array(packet[payloadOffset..<188])

            if pid == 0 {
                parsePAT(payload: payload, pusi: pusi)
                return
            }
            if let pmt = pmtPID, pid == pmt {
                parsePMT(payload: payload, pusi: pusi)
                return
            }
            guard pid == videoPID || pid == audioPID else { return }
            if pusi {
                try finishPES(pid: pid)
                pesBuffers[pid] = payload
            } else if pesBuffers[pid] != nil {
                pesBuffers[pid]?.append(contentsOf: payload)
            }
        }

        private func parsePAT(payload: [UInt8], pusi: Bool) {
            var bytes = payload
            if pusi {
                let pointer = Int(bytes[0])
                guard 1 + pointer < bytes.count else { return }
                bytes = Array(bytes[(1 + pointer)...])
            }
            guard bytes.count >= 12, bytes[0] == 0x00 else { return }
            let sectionLength = (Int(bytes[1] & 0x0F) << 8) | Int(bytes[2])
            let end = min(3 + sectionLength - 4, bytes.count)
            var i = 8
            while i + 4 <= end {
                let program = (Int(bytes[i]) << 8) | Int(bytes[i + 1])
                let pid = (UInt16(bytes[i + 2] & 0x1F) << 8) | UInt16(bytes[i + 3])
                if program != 0 && pmtPID == nil {
                    pmtPID = pid
                }
                i += 4
            }
        }

        private func parsePMT(payload: [UInt8], pusi: Bool) {
            var bytes = payload
            if pusi {
                let pointer = Int(bytes[0])
                guard 1 + pointer < bytes.count else { return }
                bytes = Array(bytes[(1 + pointer)...])
            }
            guard bytes.count >= 12, bytes[0] == 0x02 else { return }
            let sectionLength = (Int(bytes[1] & 0x0F) << 8) | Int(bytes[2])
            let programInfoLength = (Int(bytes[10] & 0x0F) << 8) | Int(bytes[11])
            var i = 12 + programInfoLength
            let end = min(3 + sectionLength - 4, bytes.count)
            while i + 5 <= end {
                let streamType = bytes[i]
                let pid = (UInt16(bytes[i + 1] & 0x1F) << 8) | UInt16(bytes[i + 2])
                let esInfoLength = (Int(bytes[i + 3] & 0x0F) << 8) | Int(bytes[i + 4])
                if streamTypes[pid] == nil {
                    streamTypes[pid] = streamType
                    if (streamType == 0x1B || streamType == 0x24) && videoPID == nil {
                        videoPID = pid
                        videoType = streamType
                    } else if streamType == 0x0F && audioPID == nil {
                        audioPID = pid
                    }
                }
                i += 5 + esInfoLength
            }
        }

        /// 一个 PES 收齐了：解析 PES 头（PTS/DTS），把基本流载荷交给视频/音频处理。
        private func finishPES(pid: UInt16) throws {
            guard let buffered = pesBuffers[pid], !buffered.isEmpty else { return }
            pesBuffers[pid] = []
            var payload = buffered
            var ptsRaw: Int64?
            var dtsRaw: Int64?
            if payload.count >= 9,
               payload[0] == 0x00, payload[1] == 0x00, payload[2] == 0x01 {
                let streamID = payload[3]
                let noHeaderIDs: Set<UInt8> = [0xBC, 0xBE, 0xBF, 0xF0, 0xF1, 0xFF, 0xF2, 0xF8]
                if !noHeaderIDs.contains(streamID) {
                    let ptsDtsFlags = (payload[7] >> 6) & 0x03
                    let headerDataLength = Int(payload[8])
                    if ptsDtsFlags == 0b10, payload.count >= 14 {
                        ptsRaw = Self.parseTimestamp(Array(payload[9..<14]))
                    } else if ptsDtsFlags == 0b11, payload.count >= 19 {
                        ptsRaw = Self.parseTimestamp(Array(payload[9..<14]))
                        dtsRaw = Self.parseTimestamp(Array(payload[14..<19]))
                    }
                    let bodyStart = 9 + headerDataLength
                    payload = bodyStart < payload.count ? Array(payload[bodyStart...]) : []
                }
            }
            if pid == videoPID {
                try handleVideoPES(payload: payload, ptsRaw: ptsRaw, dtsRaw: dtsRaw)
            } else if pid == audioPID {
                try handleAudioPES(payload: payload, ptsRaw: ptsRaw)
            }
        }

        private static func parseTimestamp(_ b: [UInt8]) -> Int64 {
            (Int64((b[0] >> 1) & 0x07) << 30)
                | (Int64(b[1]) << 22)
                | (Int64((b[2] >> 1) & 0x7F) << 15)
                | (Int64(b[3]) << 7)
                | Int64((b[4] >> 1) & 0x7F)
        }

        // MARK: 视频样本

        private func handleVideoPES(payload: [UInt8], ptsRaw: Int64?, dtsRaw: Int64?) throws {
            guard let ptsRaw else { return }
            let dts = videoUnwrapper.unwrap(dtsRaw ?? ptsRaw)
            let pts = dts + TimestampUnwrapper.wrapDiff(ptsRaw, dtsRaw ?? ptsRaw)

            var sampleNALs: [[UInt8]] = []
            var isSync = false
            for nal in Self.splitAnnexB(payload) {
                guard let first = nal.first else { continue }
                if videoType == 0x1B {
                    switch first & 0x1F {
                    case 7:  // SPS
                        if sps == nil {
                            sps = nal
                            let size = try SPSParser.h264Size(sps: nal)
                            width = size.width
                            height = size.height
                        }
                    case 8:  // PPS
                        if pps == nil { pps = nal }
                    case 9:  // AUD：样本里不带
                        continue
                    case 5:  // IDR
                        isSync = true
                        sampleNALs.append(nal)
                    default:
                        sampleNALs.append(nal)
                    }
                } else {  // H.265
                    switch (first >> 1) & 0x3F {
                    case 32:  // VPS
                        if vps == nil { vps = nal }
                    case 33:  // SPS
                        if sps == nil {
                            sps = nal
                            let parsed = try SPSParser.h265(sps: nal)
                            width = parsed.width
                            height = parsed.height
                            hevcPTL = parsed.ptl
                        }
                    case 34:  // PPS
                        if pps == nil { pps = nal }
                    case 35:  // AUD
                        continue
                    case 16...21:  // IRAP（关键帧）
                        isSync = true
                        sampleNALs.append(nal)
                    default:
                        sampleNALs.append(nal)
                    }
                }
            }
            guard !sampleNALs.isEmpty else { return }
            if !startedVideo {
                // 从第一个带齐配置的关键帧开始，避免把半截 GOP 写进 MP4。
                guard isSync, sps != nil, pps != nil, videoType != 0x24 || vps != nil else { return }
                startedVideo = true
            }
            var sampleData = Data()
            for nal in sampleNALs {
                sampleData.appendU32(UInt32(nal.count))
                sampleData.append(contentsOf: nal)
            }
            let offset = mdatBytesWritten
            try writeToTemp(sampleData)
            videoSamples.append(Sample(
                offset: offset,
                size: UInt32(sampleData.count),
                dts: dts, pts: pts, sync: isSync
            ))
        }

        /// Annex B 起始码切分（00 00 01 / 00 00 00 01）。
        private static func splitAnnexB(_ data: [UInt8]) -> [[UInt8]] {
            var starts: [(pos: Int, codeLength: Int)] = []
            var i = 0
            let n = data.count
            while i + 3 <= n {
                if data[i] == 0, data[i + 1] == 0, data[i + 2] == 1 {
                    starts.append((i, 3))
                    i += 3
                } else if i + 4 <= n, data[i] == 0, data[i + 1] == 0, data[i + 2] == 0, data[i + 3] == 1 {
                    starts.append((i, 4))
                    i += 4
                } else {
                    i += 1
                }
            }
            var nals: [[UInt8]] = []
            for (index, start) in starts.enumerated() {
                let begin = start.pos + start.codeLength
                let end = index + 1 < starts.count ? starts[index + 1].pos : n
                if begin < end {
                    nals.append(Array(data[begin..<end]))
                }
            }
            return nals
        }

        // MARK: 音频样本（AAC ADTS）

        private static let aacSampleRates = [
            96000, 88200, 64000, 48000, 44100, 32000, 24000,
            22050, 16000, 12000, 11025, 8000, 7350,
        ]

        private func handleAudioPES(payload: [UInt8], ptsRaw: Int64?) throws {
            guard let ptsRaw else { return }
            let basePTS = audioUnwrapper.unwrap(ptsRaw)
            var i = 0
            var frameIndex = 0
            while i + 7 <= payload.count {
                guard payload[i] == 0xFF, payload[i + 1] & 0xF0 == 0xF0 else {
                    // 同步丢失：找下一个 0xFF 再试
                    guard let next = payload[(i + 1)...].firstIndex(of: 0xFF) else { break }
                    i = next
                    continue
                }
                let protectionAbsent = payload[i + 1] & 0x01 == 1
                let profile = Int((payload[i + 2] >> 6) & 0x03)
                let sfIndex = Int((payload[i + 2] >> 2) & 0x0F)
                var channelConfig = (Int(payload[i + 2] & 0x01) << 2) | Int((payload[i + 3] >> 6) & 0x03)
                let frameLength = (Int(payload[i + 3] & 0x03) << 11)
                    | (Int(payload[i + 4]) << 3)
                    | Int((payload[i + 5] >> 5) & 0x07)
                guard sfIndex < Self.aacSampleRates.count,
                      frameLength >= 7,
                      i + frameLength <= payload.count else { break }
                let headerLength = protectionAbsent ? 7 : 9
                guard frameLength > headerLength else { break }
                if audioSpecificConfig == nil {
                    sampleRate = Self.aacSampleRates[sfIndex]
                    // channel_configuration 0 表示由 PCE 定义，MP4 里没法表达；
                    // 7 表示 7.1（8 声道）。其余与声道数一致。
                    if channelConfig == 0 { channelConfig = 2 }
                    channels = channelConfig == 7 ? 8 : channelConfig
                    let audioObjectType = profile + 1
                    audioSpecificConfig = [
                        UInt8((audioObjectType << 3) | (sfIndex >> 1)),
                        UInt8(((sfIndex & 1) << 7) | (channelConfig << 3)),
                    ]
                }
                let frame = Array(payload[(i + headerLength)..<(i + frameLength)])
                // 同一 PES 内多帧：按每帧 1024 个采样推算各自 PTS。
                let pts = basePTS + Int64((Double(frameIndex) * 1024 * 90000 / Double(sampleRate)).rounded())
                let offset = mdatBytesWritten
                try writeToTemp(Data(frame))
                audioSamples.append(Sample(
                    offset: offset,
                    size: UInt32(frame.count),
                    dts: pts, pts: pts, sync: true
                ))
                i += frameLength
                frameIndex += 1
            }
        }

        private func writeToTemp(_ data: Data) throws {
            guard let handle = tempHandle else {
                throw TSRemuxError.ioError("重封装临时文件未打开")
            }
            do {
                try handle.write(contentsOf: data)
            } catch {
                throw TSRemuxError.ioError("写入重封装临时文件失败（可能是存储空间不足）")
            }
            mdatBytesWritten += UInt64(data.count)
        }

        // MARK: 校验 + 组装 MP4

        private func validateAndAssemble(tempURL: URL) throws {
            if videoPID == nil {
                // 没有支持的视频流：区分“根本没视频”与“编码不支持”，文案写明流类型。
                let types = Array(streamTypes.values)
                let videoLike: Set<UInt8> = [0x01, 0x02, 0x10, 0x42, 0xD2, 0xEA]
                if types.contains(where: { videoLike.contains($0) }) || !types.isEmpty {
                    throw TSRemuxError.unsupportedVideoCodec(types.sorted())
                }
                throw TSRemuxError.noVideoStream
            }
            guard !videoSamples.isEmpty, sps != nil, pps != nil,
                  videoType != 0x24 || vps != nil, width > 0, height > 0 else {
                throw TSRemuxError.noSamples("合并文件中没有可用的视频帧（可能分片不完整）")
            }
            if audioPID != nil {
                guard !audioSamples.isEmpty, audioSpecificConfig != nil, sampleRate > 0 else {
                    throw TSRemuxError.noSamples("合并文件中没有可用的音频帧（AAC 数据异常）")
                }
            } else if let unsupportedAudio = streamTypes.values.first(where: {
                [0x03, 0x04, 0x06, 0x11, 0x81, 0x87].contains($0)
            }) {
                // 有音频但不是 AAC ADTS：宁可失败留 .ts，也不生成没声音的 MP4。
                throw TSRemuxError.unsupportedAudioCodec(unsupportedAudio)
            }

            let ftyp = MP4Boxes.ftyp(videoType: videoType)
            // co64 固定 8 字节：moov 大小与偏移值无关，先用 0 偏移量一遍大小。
            let moovSize = buildMoov(mdatPayloadOffset: 0).count
            let mdatHeaderSize: UInt64 = mdatBytesWritten < 0xFFFF_FFF0 ? 8 : 16
            let mdatPayloadOffset = UInt64(ftyp.count + moovSize) + mdatHeaderSize
            let moov = buildMoov(mdatPayloadOffset: mdatPayloadOffset)

            let fm = FileManager.default
            if fm.fileExists(atPath: destURL.path) {
                try? fm.removeItem(at: destURL)
            }
            guard fm.createFile(atPath: destURL.path, contents: nil),
                  let out = try? FileHandle(forWritingTo: destURL) else {
                throw TSRemuxError.ioError("无法创建 MP4 文件（可能是存储空间不足）")
            }
            destCreated = true
            do {
                try out.write(contentsOf: ftyp)
                try out.write(contentsOf: moov)
                if mdatHeaderSize == 8 {
                    var header = Data()
                    header.appendU32(UInt32(8 + mdatBytesWritten))
                    header.append(contentsOf: Array("mdat".utf8))
                    try out.write(contentsOf: header)
                } else {
                    var header = Data()
                    header.appendU32(1)
                    header.append(contentsOf: Array("mdat".utf8))
                    header.appendU64(16 + mdatBytesWritten)
                    try out.write(contentsOf: header)
                }
                // 流式拷贝样本载荷（可能 ~700 MB，不能整读进内存）。
                guard let tempIn = try? FileHandle(forReadingFrom: tempURL) else {
                    throw TSRemuxError.ioError("无法读取重封装临时文件")
                }
                defer { try? tempIn.close() }
                var copied: UInt64 = 0
                while true {
                    if isCancelled() { throw CancellationError() }
                    let chunk = tempIn.readData(ofLength: 4 << 20)
                    if chunk.isEmpty { break }
                    try out.write(contentsOf: chunk)
                    copied += UInt64(chunk.count)
                    if mdatBytesWritten > 0 {
                        progress(0.9 + 0.1 * Double(copied) / Double(mdatBytesWritten))
                    }
                }
                try? out.close()
            } catch let error as TSRemuxError {
                try? out.close()
                throw error
            } catch is CancellationError {
                try? out.close()
                throw CancellationError()
            } catch {
                try? out.close()
                throw TSRemuxError.ioError("写入 MP4 文件失败（可能是存储空间不足）")
            }
        }

        // MARK: moov 构建（时间戳/样本表数学与 Python 原型一致，已用 ffprobe 验证）

        private func buildMoov(mdatPayloadOffset: UInt64) -> Data {
            // 视频解码差分（stts）与合成偏移（ctts = PTS-DTS）
            var videoDeltas: [UInt32] = []
            for i in videoSamples.indices {
                var delta: Int64
                if i + 1 < videoSamples.count {
                    delta = videoSamples[i + 1].dts - videoSamples[i].dts
                } else {
                    delta = videoDeltas.last.map(Int64.init) ?? 3600
                }
                if delta <= 0 {
                    delta = videoDeltas.last.map(Int64.init) ?? 3600
                }
                videoDeltas.append(UInt32(min(delta, Int64(UInt32.max))))
            }
            let videoCTTS: [UInt32] = videoSamples.map {
                UInt32(min(max($0.pts - $0.dts, 0), Int64(UInt32.max)))
            }
            let hasCTTS = videoCTTS.contains { $0 != 0 }

            var origin = videoSamples[0].pts
            if let firstAudio = audioSamples.first {
                origin = min(origin, firstAudio.pts)
            }
            func movieTimescale(_ units90k: Int64) -> UInt32 {
                UInt32(max(0, (Double(units90k) * 1000 / 90000).rounded()))
            }

            let videoDurationMedia = videoDeltas.reduce(UInt64(0)) { $0 + UInt64($1) }
            let videoPresentationEnd = videoSamples[videoSamples.count - 1].pts
                + Int64(videoDeltas[videoDeltas.count - 1])
            let videoDurationMovie = movieTimescale(videoPresentationEnd - origin)
            var videoEdits: [(duration: UInt32, mediaTime: Int32)] = []
            if videoSamples[0].pts > origin {
                videoEdits.append((movieTimescale(videoSamples[0].pts - origin), -1))
            }
            let videoEmptyDuration = videoEdits.reduce(UInt32(0)) { $0 + $1.duration }
            videoEdits.append((
                videoDurationMovie >= videoEmptyDuration ? videoDurationMovie - videoEmptyDuration : 0,
                Int32(min(videoCTTS[0], UInt32(Int32.max)))
            ))

            let syncIndices: [UInt32] = videoSamples.enumerated().compactMap {
                $0.element.sync ? UInt32($0.offset + 1) : nil
            }

            let entry: Data
            if videoType == 0x1B {
                entry = MP4Boxes.visualSampleEntry(
                    codec: "avc1", width: width, height: height,
                    config: MP4Boxes.avcC(sps: sps ?? [], pps: pps ?? [])
                )
            } else {
                entry = MP4Boxes.visualSampleEntry(
                    codec: "hvc1", width: width, height: height,
                    config: MP4Boxes.hvcC(
                        vps: vps ?? [], sps: sps ?? [], pps: pps ?? [],
                        ptl: hevcPTL ?? HEVCProfileTierLevel()
                    )
                )
            }

            var videoStbl = Data()
            videoStbl.append(MP4Boxes.fullBox("stsd", version: 0, flags: 0,
                                               payload: MP4Boxes.u32Data(1) + entry))
            videoStbl.append(MP4Boxes.stts(videoDeltas))
            if hasCTTS {
                videoStbl.append(MP4Boxes.ctts(videoCTTS))
            }
            if !syncIndices.isEmpty && syncIndices.count < videoSamples.count {
                videoStbl.append(MP4Boxes.stss(syncIndices))
            }
            videoStbl.append(MP4Boxes.stsc())
            videoStbl.append(MP4Boxes.stsz(videoSamples.map { $0.size }))
            videoStbl.append(MP4Boxes.co64(videoSamples.map { mdatPayloadOffset + $0.offset }))

            var videoMinf = Data()
            videoMinf.append(MP4Boxes.fullBox("vmhd", version: 0, flags: 1,
                                              payload: Data(count: 8)))
            videoMinf.append(MP4Boxes.dinf())
            videoMinf.append(MP4Boxes.box("stbl", videoStbl))

            var videoMdia = Data()
            videoMdia.append(MP4Boxes.mdhd(timescale: 90000,
                                           duration: UInt32(min(videoDurationMedia, UInt64(UInt32.max)))))
            videoMdia.append(MP4Boxes.hdlr("vide", name: "VideoHandler"))
            videoMdia.append(MP4Boxes.box("minf", videoMinf))

            var videoTrak = Data()
            videoTrak.append(MP4Boxes.tkhd(trackID: 1, duration: videoDurationMovie,
                                           width: width, height: height,
                                           volume: 0, alternateGroup: 0))
            videoTrak.append(MP4Boxes.box("edts", MP4Boxes.elst(videoEdits)))
            videoTrak.append(MP4Boxes.box("mdia", videoMdia))

            var traks = MP4Boxes.box("trak", videoTrak)
            var movieDuration = videoDurationMovie
            var nextTrackID: UInt32 = 2

            if !audioSamples.isEmpty {
                // 音频差分：PTS 间距换算到采样率 timescale（保留原始间隔/同步）
                var audioDeltas: [UInt32] = []
                for i in audioSamples.indices {
                    var delta: Int64
                    if i + 1 < audioSamples.count {
                        delta = Int64((Double(audioSamples[i + 1].pts - audioSamples[i].pts)
                            * Double(sampleRate) / 90000).rounded())
                    } else {
                        delta = 1024
                    }
                    if delta <= 0 { delta = 1024 }
                    audioDeltas.append(UInt32(min(delta, Int64(UInt32.max))))
                }
                let audioDurationMedia = audioDeltas.reduce(UInt64(0)) { $0 + UInt64($1) }
                let audioPresentationEnd = audioSamples[audioSamples.count - 1].pts
                    + Int64((Double(audioDeltas[audioDeltas.count - 1]) * 90000
                        / Double(sampleRate)).rounded())
                let audioDurationMovie = movieTimescale(audioPresentationEnd - origin)
                var audioEdits: [(duration: UInt32, mediaTime: Int32)] = []
                if audioSamples[0].pts > origin {
                    audioEdits.append((movieTimescale(audioSamples[0].pts - origin), -1))
                }
                let audioEmptyDuration = audioEdits.reduce(UInt32(0)) { $0 + $1.duration }
                audioEdits.append((
                    audioDurationMovie >= audioEmptyDuration ? audioDurationMovie - audioEmptyDuration : 0,
                    0
                ))

                var audioStbl = Data()
                audioStbl.append(MP4Boxes.fullBox(
                    "stsd", version: 0, flags: 0,
                    payload: MP4Boxes.u32Data(1) + MP4Boxes.audioSampleEntry(
                        channels: channels, sampleRate: sampleRate,
                        asc: audioSpecificConfig ?? []
                    )
                ))
                audioStbl.append(MP4Boxes.stts(audioDeltas))
                audioStbl.append(MP4Boxes.stsc())
                audioStbl.append(MP4Boxes.stsz(audioSamples.map { $0.size }))
                audioStbl.append(MP4Boxes.co64(audioSamples.map { mdatPayloadOffset + $0.offset }))

                var audioMinf = Data()
                audioMinf.append(MP4Boxes.fullBox("smhd", version: 0, flags: 0,
                                                  payload: Data(count: 4)))
                audioMinf.append(MP4Boxes.dinf())
                audioMinf.append(MP4Boxes.box("stbl", audioStbl))

                var audioMdia = Data()
                audioMdia.append(MP4Boxes.mdhd(
                    timescale: UInt32(sampleRate),
                    duration: UInt32(min(audioDurationMedia, UInt64(UInt32.max)))
                ))
                audioMdia.append(MP4Boxes.hdlr("soun", name: "SoundHandler"))
                audioMdia.append(MP4Boxes.box("minf", audioMinf))

                var audioTrak = Data()
                audioTrak.append(MP4Boxes.tkhd(trackID: 2, duration: audioDurationMovie,
                                               width: 0, height: 0,
                                               volume: 0x0100, alternateGroup: 1))
                audioTrak.append(MP4Boxes.box("edts", MP4Boxes.elst(audioEdits)))
                audioTrak.append(MP4Boxes.box("mdia", audioMdia))
                traks.append(MP4Boxes.box("trak", audioTrak))
                movieDuration = max(movieDuration, audioDurationMovie)
                nextTrackID = 3
            }

            var moov = Data()
            moov.append(MP4Boxes.mvhd(duration: movieDuration, nextTrackID: nextTrackID))
            moov.append(traks)
            return MP4Boxes.box("moov", moov)
        }
    }

    // MARK: - SPS 解析（宽高 + HEVC profile_tier_level）

    struct HEVCProfileTierLevel {
        var profileSpace = 0
        var tier = 0
        var profileIDC = 1
        var compatibilityFlags: UInt32 = 0
        var constraintFlags: UInt64 = 0  // 48 位
        var levelIDC = 0
        var chromaFormat = 1
        var maxSubLayers = 0
    }

    private enum SPSParser {
        static func h264Size(sps: [UInt8]) throws -> (width: Int, height: Int) {
            guard sps.count > 4 else { throw TSRemuxError.invalidStream("H.264 SPS 数据异常") }
            var reader = BitReader(Array(sps.dropFirst()))
            let profile = try reader.bits(8)
            _ = try reader.bits(8)
            _ = try reader.bits(8)
            _ = try reader.ue()
            var chroma = 1
            if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
                chroma = try reader.ue()
                if chroma == 3 { _ = try reader.bit() }
                _ = try reader.ue()
                _ = try reader.ue()
                _ = try reader.bit()
                if try reader.bit() == 1 {
                    let count = chroma == 3 ? 12 : 8
                    for i in 0..<count {
                        guard try reader.bit() == 1 else { continue }
                        let size = i < 6 ? 16 : 64
                        var last = 8
                        var next = 8
                        for _ in 0..<size {
                            if next != 0 {
                                let delta = try reader.se()
                                next = (last + delta + 256) % 256
                            }
                            last = next != 0 ? next : last
                        }
                    }
                }
            }
            _ = try reader.ue()  // log2_max_frame_num
            let pocType = try reader.ue()
            if pocType == 0 {
                _ = try reader.ue()
            } else if pocType == 1 {
                _ = try reader.bit()
                _ = try reader.se()
                _ = try reader.se()
                let cycles = try reader.ue()
                for _ in 0..<cycles { _ = try reader.se() }
            }
            _ = try reader.ue()  // max_num_ref_frames
            _ = try reader.bit()  // gaps
            let widthMBs = try reader.ue() + 1
            let heightMapUnits = try reader.ue() + 1
            let frameMbsOnly = try reader.bit()
            if frameMbsOnly == 0 { _ = try reader.bit() }
            _ = try reader.bit()  // direct_8x8
            var cropLeft = 0, cropRight = 0, cropTop = 0, cropBottom = 0
            if try reader.bit() == 1 {
                cropLeft = try reader.ue()
                cropRight = try reader.ue()
                cropTop = try reader.ue()
                cropBottom = try reader.ue()
            }
            let subWidth: Int
            let subHeight: Int
            switch chroma {
            case 0: subWidth = 1; subHeight = 2 - frameMbsOnly
            case 1: subWidth = 2; subHeight = 2 * (2 - frameMbsOnly)
            case 2: subWidth = 2; subHeight = 2 - frameMbsOnly
            case 3: subWidth = 1; subHeight = 2 - frameMbsOnly
            default: subWidth = 1; subHeight = 1
            }
            let width = widthMBs * 16 - (cropLeft + cropRight) * subWidth
            let height = (2 - frameMbsOnly) * heightMapUnits * 16
                - (cropTop + cropBottom) * subHeight
            guard width > 0, height > 0, width <= 16384, height <= 16384 else {
                throw TSRemuxError.invalidStream("H.264 SPS 宽高异常")
            }
            return (width, height)
        }

        static func h265(sps: [UInt8]) throws
            -> (width: Int, height: Int, ptl: HEVCProfileTierLevel) {
            guard sps.count > 4 else { throw TSRemuxError.invalidStream("H.265 SPS 数据异常") }
            var reader = BitReader(Array(sps.dropFirst(2)))
            _ = try reader.bits(4)  // sps_video_parameter_set_id
            let maxSubLayers = try reader.bits(3)
            _ = try reader.bit()  // temporal_id_nesting
            var ptl = HEVCProfileTierLevel()
            ptl.profileSpace = try reader.bits(2)
            ptl.tier = try reader.bit()
            ptl.profileIDC = try reader.bits(5)
            ptl.compatibilityFlags = UInt32(try reader.bits(32))
            ptl.constraintFlags = try reader.bits64(48)
            ptl.levelIDC = try reader.bits(8)
            var subProfile: [Int] = []
            var subLevel: [Int] = []
            for _ in 0..<maxSubLayers {
                subProfile.append(try reader.bit())
                subLevel.append(try reader.bit())
            }
            if maxSubLayers > 0 {
                for _ in 0..<(8 - maxSubLayers) {
                    _ = try reader.bits(2)
                }
            }
            for i in 0..<maxSubLayers {
                if subProfile[i] == 1 {
                    _ = try reader.bits(2)
                    _ = try reader.bit()
                    _ = try reader.bits(5)
                    _ = try reader.bits(32)
                    _ = try reader.bits64(48)
                }
                if subLevel[i] == 1 {
                    _ = try reader.bits(8)
                }
            }
            _ = try reader.ue()  // sps id
            let chroma = try reader.ue()
            ptl.chromaFormat = chroma
            ptl.maxSubLayers = maxSubLayers
            if chroma == 3 { _ = try reader.bit() }
            var width = try reader.ue()
            var height = try reader.ue()
            if try reader.bit() == 1 {
                let cropLeft = try reader.ue()
                let cropRight = try reader.ue()
                let cropTop = try reader.ue()
                let cropBottom = try reader.ue()
                switch chroma {
                case 1:
                    width -= (cropLeft + cropRight) * 2
                    height -= (cropTop + cropBottom) * 2
                case 2:
                    width -= (cropLeft + cropRight) * 2
                    height -= cropTop + cropBottom
                default:
                    width -= cropLeft + cropRight
                    height -= cropTop + cropBottom
                }
            }
            guard width > 0, height > 0, width <= 16384, height <= 16384 else {
                throw TSRemuxError.invalidStream("H.265 SPS 宽高异常")
            }
            return (width, height, ptl)
        }
    }

    /// SPS 位读取器（先去掉防竞争字节 00 00 03 -> 00 00）。
    private struct BitReader {
        private let data: [UInt8]
        private var position = 0

        init(_ raw: [UInt8]) {
            var cleaned: [UInt8] = []
            cleaned.reserveCapacity(raw.count)
            var i = 0
            while i < raw.count {
                if i + 2 < raw.count, raw[i] == 0, raw[i + 1] == 0, raw[i + 2] == 3 {
                    cleaned.append(0)
                    cleaned.append(0)
                    i += 3
                } else {
                    cleaned.append(raw[i])
                    i += 1
                }
            }
            data = cleaned
        }

        mutating func bit() throws -> Int {
            guard position < data.count * 8 else {
                throw TSRemuxError.invalidStream("SPS 数据不完整")
            }
            let byte = data[position >> 3]
            let value = Int((byte >> UInt8(7 - (position & 7))) & 1)
            position += 1
            return value
        }

        mutating func bits(_ count: Int) throws -> Int {
            var value = 0
            for _ in 0..<count {
                value = (value << 1) | (try bit())
            }
            return value
        }

        mutating func bits64(_ count: Int) throws -> UInt64 {
            var value: UInt64 = 0
            for _ in 0..<count {
                value = (value << 1) | UInt64(try bit())
            }
            return value
        }

        mutating func ue() throws -> Int {
            var zeros = 0
            while try bit() == 0 {
                zeros += 1
                if zeros > 31 {
                    throw TSRemuxError.invalidStream("SPS 数据异常")
                }
            }
            return (1 << zeros) - 1 + (try bits(zeros))
        }

        mutating func se() throws -> Int {
            let value = try ue()
            return value % 2 == 1 ? (value + 1) / 2 : -(value / 2)
        }
    }

    // MARK: - MP4 盒子

    private enum MP4Boxes {
        private static var creationTime: UInt32 {
            // MP4 纪元 1904-01-01 与 Unix 纪元差 2082844800 秒
            UInt32(max(0, Date().timeIntervalSince1970 + 2082844800))
        }

        static func u32Data(_ value: UInt32) -> Data {
            var data = Data()
            data.appendU32(value)
            return data
        }

        static func box(_ type: String, _ payload: Data) -> Data {
            var data = Data()
            data.appendU32(UInt32(8 + payload.count))
            data.append(contentsOf: Array(type.utf8))
            data.append(payload)
            return data
        }

        static func fullBox(_ type: String, version: UInt8, flags: UInt32, payload: Data) -> Data {
            var body = Data()
            body.append(version)
            body.append(UInt8((flags >> 16) & 0xFF))
            body.append(UInt8((flags >> 8) & 0xFF))
            body.append(UInt8(flags & 0xFF))
            body.append(payload)
            return box(type, body)
        }

        private static var identityMatrix: Data {
            var data = Data()
            for value: UInt32 in [0x00010000, 0, 0, 0, 0x00010000, 0, 0, 0, 0x40000000] {
                data.appendU32(value)
            }
            return data
        }

        static func ftyp(videoType: UInt8) -> Data {
            var payload = Data()
            payload.append(contentsOf: Array("isom".utf8))
            payload.appendU32(0x200)
            let brands = videoType == 0x24
                ? ["isom", "iso2", "hvc1", "mp41"]
                : ["isom", "iso2", "avc1", "mp41"]
            for brand in brands {
                payload.append(contentsOf: Array(brand.utf8))
            }
            return box("ftyp", payload)
        }

        static func mvhd(duration: UInt32, nextTrackID: UInt32) -> Data {
            var payload = Data()
            payload.appendU32(creationTime)
            payload.appendU32(creationTime)
            payload.appendU32(1000)
            payload.appendU32(duration)
            payload.appendU32(0x00010000)  // rate 1.0
            payload.appendU16(0x0100)      // volume 1.0
            payload.appendU16(0)
            payload.appendU32(0)
            payload.appendU32(0)
            payload.append(identityMatrix)
            payload.append(Data(count: 24))
            payload.appendU32(nextTrackID)
            return fullBox("mvhd", version: 0, flags: 0, payload: payload)
        }

        static func tkhd(trackID: UInt32, duration: UInt32, width: Int, height: Int,
                         volume: UInt16, alternateGroup: Int16) -> Data {
            var payload = Data()
            payload.appendU32(creationTime)
            payload.appendU32(creationTime)
            payload.appendU32(trackID)
            payload.appendU32(0)
            payload.appendU32(duration)
            payload.appendU32(0)
            payload.appendU32(0)
            payload.appendU16(0)  // layer
            payload.appendU16(UInt16(bitPattern: alternateGroup))
            payload.appendU16(volume)
            payload.appendU16(0)
            payload.append(identityMatrix)
            payload.appendU32(UInt32(width) << 16)
            payload.appendU32(UInt32(height) << 16)
            return fullBox("tkhd", version: 0, flags: 0x000007, payload: payload)
        }

        static func mdhd(timescale: UInt32, duration: UInt32) -> Data {
            var payload = Data()
            payload.appendU32(creationTime)
            payload.appendU32(creationTime)
            payload.appendU32(timescale)
            payload.appendU32(duration)
            payload.appendU16(0x55C4)  // language 'und'
            payload.appendU16(0)
            return fullBox("mdhd", version: 0, flags: 0, payload: payload)
        }

        static func hdlr(_ handlerType: String, name: String) -> Data {
            var payload = Data()
            payload.appendU32(0)
            payload.append(contentsOf: Array(handlerType.utf8))
            payload.appendU32(0)
            payload.appendU32(0)
            payload.appendU32(0)
            payload.append(contentsOf: Array(name.utf8))
            payload.append(0)
            return fullBox("hdlr", version: 0, flags: 0, payload: payload)
        }

        static func dinf() -> Data {
            let url = fullBox("url ", version: 0, flags: 1, payload: Data())
            var drefPayload = Data()
            drefPayload.appendU32(1)
            drefPayload.append(url)
            return box("dinf", fullBox("dref", version: 0, flags: 0, payload: drefPayload))
        }

        private static func runLengthEncoded(_ values: [UInt32]) -> [(count: UInt32, value: UInt32)] {
            var entries: [(count: UInt32, value: UInt32)] = []
            for value in values {
                if var last = entries.last, last.value == value {
                    last.count += 1
                    entries[entries.count - 1] = last
                } else {
                    entries.append((1, value))
                }
            }
            return entries
        }

        static func stts(_ deltas: [UInt32]) -> Data {
            let entries = runLengthEncoded(deltas)
            var payload = Data()
            payload.appendU32(UInt32(entries.count))
            for entry in entries {
                payload.appendU32(entry.count)
                payload.appendU32(entry.value)
            }
            return fullBox("stts", version: 0, flags: 0, payload: payload)
        }

        static func ctts(_ offsets: [UInt32]) -> Data {
            let entries = runLengthEncoded(offsets)
            var payload = Data()
            payload.appendU32(UInt32(entries.count))
            for entry in entries {
                payload.appendU32(entry.count)
                payload.appendU32(entry.value)
            }
            return fullBox("ctts", version: 0, flags: 0, payload: payload)
        }

        static func stss(_ syncIndices: [UInt32]) -> Data {
            var payload = Data()
            payload.appendU32(UInt32(syncIndices.count))
            for index in syncIndices {
                payload.appendU32(index)
            }
            return fullBox("stss", version: 0, flags: 0, payload: payload)
        }

        /// 每样本一个 chunk：一条记录（first_chunk=1, samples_per_chunk=1, desc=1）。
        static func stsc() -> Data {
            var payload = Data()
            payload.appendU32(1)
            payload.appendU32(1)
            payload.appendU32(1)
            payload.appendU32(1)
            return fullBox("stsc", version: 0, flags: 0, payload: payload)
        }

        static func stsz(_ sizes: [UInt32]) -> Data {
            var payload = Data()
            payload.appendU32(0)
            payload.appendU32(UInt32(sizes.count))
            for size in sizes {
                payload.appendU32(size)
            }
            return fullBox("stsz", version: 0, flags: 0, payload: payload)
        }

        static func co64(_ offsets: [UInt64]) -> Data {
            var payload = Data()
            payload.appendU32(UInt32(offsets.count))
            for offset in offsets {
                payload.appendU64(offset)
            }
            return fullBox("co64", version: 0, flags: 0, payload: payload)
        }

        static func elst(_ edits: [(duration: UInt32, mediaTime: Int32)]) -> Data {
            var payload = Data()
            payload.appendU32(UInt32(edits.count))
            for edit in edits {
                payload.appendU32(edit.duration)
                payload.appendU32(UInt32(bitPattern: edit.mediaTime))
                payload.appendU16(1)  // rate integer
                payload.appendU16(0)  // rate fraction
            }
            return fullBox("elst", version: 0, flags: 0, payload: payload)
        }

        static func avcC(sps: [UInt8], pps: [UInt8]) -> Data {
            var payload = Data()
            payload.append(1)
            payload.append(sps.count > 1 ? sps[1] : 0x64)
            payload.append(sps.count > 2 ? sps[2] : 0)
            payload.append(sps.count > 3 ? sps[3] : 0)
            payload.append(0xFF)  // lengthSizeMinusOne = 3
            payload.append(0xE1)  // numOfSPS = 1
            payload.appendU16(UInt16(sps.count))
            payload.append(contentsOf: sps)
            payload.append(1)     // numOfPPS = 1
            payload.appendU16(UInt16(pps.count))
            payload.append(contentsOf: pps)
            return box("avcC", payload)
        }

        static func hvcC(vps: [UInt8], sps: [UInt8], pps: [UInt8],
                         ptl: HEVCProfileTierLevel) -> Data {
            var payload = Data()
            payload.append(1)
            payload.append(UInt8((ptl.profileSpace << 6) | (ptl.tier << 5) | ptl.profileIDC))
            payload.appendU32(ptl.compatibilityFlags)
            for shift in stride(from: 40, through: 0, by: -8) {
                payload.append(UInt8((ptl.constraintFlags >> UInt64(shift)) & 0xFF))
            }
            payload.append(UInt8(ptl.levelIDC))
            payload.appendU16(0xF000)  // min_spatial_segmentation_idc（保留位全 1）
            payload.append(0xFC)       // parallelismType
            payload.append(UInt8(0xFC | ptl.chromaFormat))
            payload.append(0xF8)       // bitDepthLumaMinus8 = 0
            payload.append(0xF8)       // bitDepthChromaMinus8 = 0
            payload.appendU16(0)       // avgFrameRate
            // constantFrameRate=0, numTemporalLayers, temporalIdNested=1, lengthSizeMinusOne=3
            payload.append(UInt8(((ptl.maxSubLayers + 1) << 3) | (1 << 2) | 3))
            let arrays: [(UInt8, [UInt8])] = [(32, vps), (33, sps), (34, pps)]
            payload.append(UInt8(arrays.count))
            for (nalType, nal) in arrays {
                payload.append(0x80 | nalType)  // array_completeness=1
                payload.appendU16(1)
                payload.appendU16(UInt16(nal.count))
                payload.append(contentsOf: nal)
            }
            return box("hvcC", payload)
        }

        static func visualSampleEntry(codec: String, width: Int, height: Int,
                                      config: Data) -> Data {
            var payload = Data()
            payload.append(Data(count: 6))
            payload.appendU16(1)  // data_reference_index
            payload.appendU16(0)
            payload.appendU16(0)
            payload.appendU32(0)
            payload.appendU32(0)
            payload.appendU32(0)
            payload.appendU16(UInt16(width))
            payload.appendU16(UInt16(height))
            payload.appendU32(0x00480000)  // 72 dpi
            payload.appendU32(0x00480000)
            payload.appendU32(0)
            payload.appendU16(1)           // frame_count
            payload.append(Data(count: 32))  // compressorname
            payload.appendU16(0x0018)      // depth
            payload.appendU16(0xFFFF)      // pre_defined = -1
            payload.append(config)
            return box(codec, payload)
        }

        static func audioSampleEntry(channels: Int, sampleRate: Int, asc: [UInt8]) -> Data {
            var payload = Data()
            payload.append(Data(count: 6))
            payload.appendU16(1)  // data_reference_index
            payload.appendU32(0)
            payload.appendU32(0)
            payload.appendU16(UInt16(channels))
            payload.appendU16(16)  // sample size
            payload.appendU16(0)
            payload.appendU16(0)
            payload.appendU32(UInt32(sampleRate) << 16)
            payload.append(esds(asc: asc))
            return box("mp4a", payload)
        }

        private static func esds(asc: [UInt8]) -> Data {
            func descriptor(_ tag: UInt8, _ payload: Data) -> Data {
                var data = Data()
                data.append(tag)
                // 描述符长度的变长编码（本文件里长度都 < 128，但按规范写全）
                var size = payload.count
                var encoded: [UInt8] = []
                repeat {
                    encoded.append(UInt8(size & 0x7F))
                    size >>= 7
                } while size > 0
                encoded.reverse()
                for i in encoded.indices {
                    data.append(i == encoded.count - 1 ? encoded[i] : encoded[i] | 0x80)
                }
                data.append(payload)
                return data
            }
            let decoderSpecific = descriptor(0x05, Data(asc))
            var decoderConfigPayload = Data()
            decoderConfigPayload.append(0x40)  // objectTypeIndication: AAC
            decoderConfigPayload.append(0x15)  // streamType: audio
            decoderConfigPayload.append(Data(count: 3))   // bufferSizeDB
            decoderConfigPayload.appendU32(0)             // maxBitrate
            decoderConfigPayload.appendU32(0)             // avgBitrate
            decoderConfigPayload.append(decoderSpecific)
            let decoderConfig = descriptor(0x04, decoderConfigPayload)
            let slConfig = descriptor(0x06, Data([0x02]))
            var esPayload = Data()
            esPayload.appendU16(2)  // ES_ID
            esPayload.append(0)     // flags
            esPayload.append(decoderConfig)
            esPayload.append(slConfig)
            return fullBox("esds", version: 0, flags: 0,
                           payload: descriptor(0x03, esPayload))
        }
    }
}

// MARK: - Data 大端追加（仅本文件用）

private extension Data {
    mutating func appendU16(_ value: UInt16) {
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    mutating func appendU32(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    mutating func appendU64(_ value: UInt64) {
        appendU32(UInt32(value >> 32))
        appendU32(UInt32(value & 0xFFFF_FFFF))
    }
}

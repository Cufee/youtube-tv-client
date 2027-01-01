import Foundation
import Libavcodec
import Libavformat
import Libavutil

/// Decodes an MP4 audio track.
enum TrackDecoder {
    /// - Parameters:
    ///   - reading: Fills the buffer with what comes next in the file, and says how much. Zero ends the file.
    ///   - sound: Takes interleaved samples, the time of the first in seconds, the sample rate and the channels.
    /// - Returns: Whether it came to the end, or nil for a track it can't read.
    static func decode(reading: @escaping (UnsafeMutableRawBufferPointer) -> Int,
                       sound: (UnsafeBufferPointer<Float>, Double, Double, Int) -> Void) -> Bool? {
        let source = Source(read: reading)
        return withExtendedLifetime(source) { decode(source, sound) }
    }

    private final class Source {
        let read: (UnsafeMutableRawBufferPointer) -> Int
        init(read: @escaping (UnsafeMutableRawBufferPointer) -> Int) { self.read = read }
    }

    /// FFmpeg's `AVERROR_EOF`, a macro that doesn't reach Swift.
    private static let endOfFile: Int32 = -0x20464F45

    private static func decode(_ source: Source, _ sound: (UnsafeBufferPointer<Float>, Double, Double, Int) -> Void) -> Bool? {
        var format = avformat_alloc_context()
        let size: Int32 = 64 << 10
        var io = avio_alloc_context(av_malloc(Int(size)).assumingMemoryBound(to: UInt8.self), size, 0,
                                    Unmanaged.passUnretained(source).toOpaque(), { source, bytes, count in
            let read = Unmanaged<Source>.fromOpaque(source!).takeUnretainedValue()
                .read(UnsafeMutableRawBufferPointer(start: bytes, count: Int(count)))
            return read > 0 ? Int32(read) : TrackDecoder.endOfFile
        }, nil, nil)
        format?.pointee.pb = io
        var decoder: UnsafeMutablePointer<AVCodecContext>?
        var packet = av_packet_alloc()
        var frame = av_frame_alloc()
        defer {
            av_frame_free(&frame)
            av_packet_free(&packet)
            avcodec_free_context(&decoder)
            avformat_close_input(&format)
            av_free(io?.pointee.buffer)
            avio_context_free(&io)
        }
        // The header says all there is to know. Probing further would only read ahead.
        guard avformat_open_input(&format, nil, nil, nil) == 0, let format, let packet, let frame,
              format.pointee.nb_streams == 1, let track = format.pointee.streams[0],
              let codec = avcodec_find_decoder(track.pointee.codecpar.pointee.codec_id) else { return nil }
        decoder = avcodec_alloc_context3(codec)
        guard let decoder, avcodec_parameters_to_context(decoder, track.pointee.codecpar) >= 0,
              avcodec_open2(decoder, codec, nil) == 0 else { return nil }
        decoder.pointee.pkt_timebase = track.pointee.time_base

        var shape: (rate: Int32, channels: Int32)?
        var samples: [Float] = []
        var status: Int32 = 0
        while status == 0 {
            status = av_read_frame(format, packet)
            // Without a packet, this asks for the frames the decoder still holds.
            avcodec_send_packet(decoder, status == 0 ? packet : nil)
            av_packet_unref(packet)
            while avcodec_receive_frame(decoder, frame) == 0 {
                let now = (rate: frame.pointee.sample_rate, channels: frame.pointee.ch_layout.nb_channels)
                // More channels are mixed down on the way out, to sound this can't foresee.
                guard frame.pointee.format == AV_SAMPLE_FMT_FLTP.rawValue, 1...2 ~= now.channels, shape.map({ $0 == now }) ?? true,
                      let planes = frame.pointee.extended_data else { return nil }
                shape = now
                let channels = Int(now.channels), count = Int(frame.pointee.nb_samples)
                samples.removeAll(keepingCapacity: true)
                for i in 0..<count {
                    for channel in 0..<channels {
                        planes[channel]!.withMemoryRebound(to: Float.self, capacity: count) { samples.append($0[i]) }
                    }
                }
                let base = track.pointee.time_base
                let time = Double(frame.pointee.best_effort_timestamp) * Double(base.num) / Double(base.den)
                samples.withUnsafeBufferPointer { sound($0, time, Double(now.rate), channels) }
            }
        }
        return status == endOfFile
    }
}

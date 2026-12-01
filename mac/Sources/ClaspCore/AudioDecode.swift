import AudioToolbox
import Foundation

/// Decodes a recording (the page's MediaRecorder output: MP4/AAC, also WAV, CAF, MP3) held in
/// memory to 16 kHz mono float samples for Whisper. Nothing is written to disk.
public enum AudioDecode {
    public struct Failed: Error, CustomStringConvertible {
        public let status: OSStatus
        public var description: String { "audio decode failed (\(status))" }
    }

    private final class Source {
        let data: Data
        init(_ d: Data) { data = d }
    }

    public static func pcm16k(_ data: Data, hint: AudioFileTypeID = 0) throws -> [Float] {
        let src = Source(data)
        let ctx = Unmanaged.passRetained(src)
        defer { ctx.release() }
        let read: AudioFile_ReadProc = { ctx, pos, count, buf, actual in
            let s = Unmanaged<Source>.fromOpaque(ctx).takeUnretainedValue()
            let start = Int(pos)
            guard start < s.data.count else { actual.pointee = 0; return noErr }
            let n = min(Int(count), s.data.count - start)
            s.data.withUnsafeBytes { raw in
                buf.copyMemory(from: raw.baseAddress!.advanced(by: start), byteCount: n)
            }
            actual.pointee = UInt32(n)
            return noErr
        }
        let size: AudioFile_GetSizeProc = { ctx in
            Int64(Unmanaged<Source>.fromOpaque(ctx).takeUnretainedValue().data.count)
        }
        var fileID: AudioFileID?
        var st = AudioFileOpenWithCallbacks(ctx.toOpaque(), read, nil, size, nil, hint, &fileID)
        if st != noErr, hint == 0 {
            // A fragmented MP4 from MediaRecorder is not always recognised without the hint.
            st = AudioFileOpenWithCallbacks(ctx.toOpaque(), read, nil, size, nil, kAudioFileMPEG4Type, &fileID)
        }
        guard st == noErr, let fileID else { throw Failed(status: st) }
        defer { AudioFileClose(fileID) }

        var ext: ExtAudioFileRef?
        st = ExtAudioFileWrapAudioFileID(fileID, false, &ext)
        guard st == noErr, let ext else { throw Failed(status: st) }
        defer { ExtAudioFileDispose(ext) }

        var fmt = AudioStreamBasicDescription(
            mSampleRate: 16000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1,
            mBitsPerChannel: 32, mReserved: 0)
        st = ExtAudioFileSetProperty(ext, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout.size(ofValue: fmt)), &fmt)
        guard st == noErr else { throw Failed(status: st) }

        var out: [Float] = []
        let chunk = 16000
        var buf = [Float](repeating: 0, count: chunk)
        while true {
            var frames = UInt32(chunk)
            let status: OSStatus = buf.withUnsafeMutableBytes { raw in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
                return ExtAudioFileRead(ext, &frames, &list)
            }
            // A recording cut off mid-packet (live text while you still talk) ends in an error: keep what decoded.
            if status != noErr { if out.isEmpty { throw Failed(status: status) }; break }
            if frames == 0 { break }
            out.append(contentsOf: buf[0..<Int(frames)])
        }
        return out
    }
}

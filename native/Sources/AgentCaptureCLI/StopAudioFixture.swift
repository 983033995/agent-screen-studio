import AVFoundation
import CoreMedia

/// A quarter-second stereo PCM input for exercising the real AAC writer at stop.
enum StopAudioFixture {
    static func sample(at pts: CMTime) throws -> CMSampleBuffer {
        let frames = 12_000, stride = 4
        var pcm = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0
        )
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &pcm, layoutSize: 0,
                layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil,
                formatDescriptionOut: &format) == noErr, let format else {
            throw CaptureEngineError.captureFailed("Could not describe stop-test audio")
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil,
                blockLength: frames * stride, blockAllocator: nil, customBlockSource: nil,
                offsetToData: 0, dataLength: frames * stride, flags: 0,
                blockBufferOut: &block) == noErr, let block,
              CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0,
                                         dataLength: frames * stride) == noErr else {
            throw CaptureEngineError.captureFailed("Could not allocate stop-test audio")
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                       presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var size = stride
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block,
                formatDescription: format, sampleCount: frames, sampleTimingEntryCount: 1,
                sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
                sampleBufferOut: &sample) == noErr, let sample else {
            throw CaptureEngineError.captureFailed("Could not create stop-test PCM sample")
        }
        return sample
    }
}

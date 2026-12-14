import AppKit
@preconcurrency import ScreenCaptureKit
@preconcurrency import AVFoundation

@MainActor
final class ScreenSelection: NSObject, SCContentSharingPickerObserver {
    static let shared = ScreenSelection()
    private weak var owner: ProjectCapture?
    private var pending = false

    func present(for panel: ProjectCapture) -> Bool {
        guard !pending else { return false }
        owner = panel
        pending = true
        let picker = SCContentSharingPicker.shared
        var config = SCContentSharingPickerConfiguration()
        config.allowedPickerModes = [.singleWindow, .singleDisplay]
        config.allowsChangingSelectedContent = false
        picker.defaultConfiguration = config
        picker.add(self)
        picker.isActive = true
        picker.present()
        return true
    }

    func abandon(_ panel: ProjectCapture) {
        if owner === panel { owner = nil }
    }

    private func finish(_ filter: SCContentFilter?, failed: Bool = false) {
        guard pending else { return }
        let panel = owner
        owner = nil
        pending = false
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        picker.isActive = false
        panel?.selected(filter, failed:failed)
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        if stream == nil { Task { @MainActor in self.finish(nil) } }
    }
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        if stream == nil { Task { @MainActor in self.finish(filter) } }
    }
    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in self.finish(nil,failed:true) }
    }
}

// SCStream delivers both tracks to the same queue. Close the writer only after
// the queue has consumed the last sample. A static window may send just one frame.
nonisolated final class ScreenRecording: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label:"Ferrila.recording.samples")
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput?
    private var first: CMTime?
    private var last: CMTime?
    private var started: TimeInterval = 0
    private var ended = false
    private var failed = false
    var interrupted: (@MainActor @Sendable () -> Void)?

    init(url:URL, width:Int, height:Int, sound:Bool) throws {
        writer = try AVAssetWriter(outputURL:url,fileType:.mov)
        video = AVAssetWriterInput(mediaType:.video,outputSettings:[
            AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:width,AVVideoHeightKey:height])
        audio = sound ? AVAssetWriterInput(mediaType:.audio,outputSettings:[
            AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:48000,AVNumberOfChannelsKey:2]) : nil
        super.init()
        for input in [video,audio].compactMap({$0}) {
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
            writer.add(input)
        }
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in self.interrupted?() }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard buffer.isValid, CMSampleBufferDataIsReady(buffer) else { return }
        if type == .screen {
            guard let frames = CMSampleBufferGetSampleAttachmentsArray(buffer,createIfNecessary:false) as? [[SCStreamFrameInfo:Any]],
                  let status = frames.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue else { return }
        }
        append(buffer,videoFrame:type == .screen)
    }

    private func append(_ buffer: CMSampleBuffer, videoFrame: Bool) {
        guard !ended, !failed, let input = videoFrame ? video : audio else { return }
        let time = buffer.presentationTimeStamp
        if first == nil {
            guard videoFrame else { return }
            writer.startSession(atSourceTime:time)
            first = time
            started = ProcessInfo.processInfo.systemUptime
        }
        guard let first, time >= first, input.isReadyForMoreMediaData else { return }
        if !input.append(buffer) { failed = true }
        last = max(last ?? time,time)
    }

    #if DEBUG
    func syntheticFrames() throws {
        try queue.sync {
            for index in 0..<3 {
                var image: CVPixelBuffer?
                CVPixelBufferCreate(nil,64,48,kCVPixelFormatType_32BGRA,nil,&image)
                guard let image else { throw CocoaError(.fileWriteUnknown) }
                CVPixelBufferLockBaseAddress(image,[])
                memset(CVPixelBufferGetBaseAddress(image),60+Int32(index)*50,CVPixelBufferGetBytesPerRow(image)*48)
                CVPixelBufferUnlockBaseAddress(image,[])
                var format: CMVideoFormatDescription?
                CMVideoFormatDescriptionCreateForImageBuffer(allocator:nil,imageBuffer:image,formatDescriptionOut:&format)
                guard let format else { throw CocoaError(.fileWriteUnknown) }
                var timing = CMSampleTimingInfo(duration:CMTime(value:1,timescale:10),
                    presentationTimeStamp:CMTime(value:Int64(index),timescale:10),decodeTimeStamp:.invalid)
                var sample: CMSampleBuffer?
                CMSampleBufferCreateReadyWithImageBuffer(allocator:nil,imageBuffer:image,formatDescription:format,
                                                         sampleTiming:&timing,sampleBufferOut:&sample)
                guard let sample else { throw CocoaError(.fileWriteUnknown) }
                append(sample,videoFrame:true)
            }
        }
    }
    #endif

    func finish() async -> Bool {
        await withCheckedContinuation { done in
            queue.async { [self] in
                guard !ended else { done.resume(returning:false); return }
                ended = true
                guard !failed, let first, let last else {
                    writer.cancelWriting()
                    done.resume(returning:false)
                    return
                }
                let duration = CMTime(seconds:ProcessInfo.processInfo.systemUptime - started,preferredTimescale:600)
                writer.endSession(atSourceTime:max(last + CMTime(value:1,timescale:30),first + duration))
                video.markAsFinished()
                audio?.markAsFinished()
                writer.finishWriting { [self] in done.resume(returning:writer.status == .completed) }
            }
        }
    }

    func cancel() {
        queue.async { [self] in
            guard !ended else { return }
            ended = true
            writer.cancelWriting()
        }
    }
}

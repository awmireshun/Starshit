import AVFoundation
import Foundation

enum ProjectMixdownExporter {
    private static let sampleRate = Project.sampleRate
    private static let blockSize: AVAudioFrameCount = 8_192

    static func export(project: Project, audioFolder: URL, destination: URL) throws {
        let duration = project.durationFrames
        guard duration > 0 else {
            throw NSError(domain: "ProjectMixdownExporter", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "پروژه هنوز کلیپ صوتی قابل خروجی ندارد."
            ])
        }

        let anySolo = project.tracks.contains { $0.isSolo }
        var readers: [UUID: AVAudioFile] = [:]
        for asset in project.assets {
            let url = audioFolder.appendingPathComponent(asset.fileName)
            let file = try AVAudioFile(forReading: url)
            guard file.processingFormat.sampleRate == sampleRate,
                  file.processingFormat.channelCount == 2,
                  file.length >= asset.frames else {
                throw NSError(domain: "ProjectMixdownExporter", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "فایل صوتی «\(asset.fileName)» معتبر نیست."
                ])
            }
            readers[asset.id] = file
        }

        let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 2,
            interleaved: false
        )!
        let output = try AVAudioFile(
            forWriting: destination,
            settings: outputFormat.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        do {
            var blockStart: Int64 = 0
            while blockStart < duration {
                let frameCount = AVAudioFrameCount(
                    min(Int64(blockSize), duration - blockStart)
                )
                guard let mixed = AVAudioPCMBuffer(
                    pcmFormat: outputFormat,
                    frameCapacity: frameCount
                ), let left = mixed.floatChannelData?[0],
                   let right = mixed.floatChannelData?[1] else {
                    throw NSError(domain: "ProjectMixdownExporter", code: 3, userInfo: [
                        NSLocalizedDescriptionKey: "ساخت بافر خروجی ناموفق بود."
                    ])
                }
    
                mixed.frameLength = frameCount
                left.initialize(repeating: 0, count: Int(frameCount))
                right.initialize(repeating: 0, count: Int(frameCount))
    
                for track in project.tracks {
                    let audible = anySolo ? track.isSolo : !track.isMuted
                    guard audible, track.volume > 0 else { continue }
    
                    let leftPan = track.pan > 0 ? 1 - track.pan : 1
                    let rightPan = track.pan < 0 ? 1 + track.pan : 1
                    let leftGain = track.volume * leftPan
                    let rightGain = track.volume * rightPan
    
                    for clip in track.clips {
                        guard let asset = project.asset(clip.assetID),
                              let file = readers[clip.assetID] else { continue }
    
                        var sourceStart = project.effectiveOffsetFrames(for: clip)
                        var timelineStart = clip.startFrame
                        var clipLength = clip.lengthFrames
    
                        if sourceStart < 0 {
                            let skipped = -sourceStart
                            timelineStart += skipped
                            clipLength -= skipped
                            sourceStart = 0
                        }
    
                        guard clipLength > 0, sourceStart < file.length else { continue }
                        clipLength = min(clipLength, file.length - sourceStart)
                        let clipEnd = timelineStart + clipLength
                        let blockEnd = blockStart + Int64(frameCount)
                        let overlapStart = max(blockStart, timelineStart)
                        let overlapEnd = min(blockEnd, clipEnd)
                        guard overlapEnd > overlapStart else { continue }
    
                        let sourceFrame = sourceStart + (overlapStart - timelineStart)
                        let destinationOffset = Int(overlapStart - blockStart)
                        let requestedFrames = AVAudioFrameCount(overlapEnd - overlapStart)
    
                        guard let input = AVAudioPCMBuffer(
                            pcmFormat: file.processingFormat,
                            frameCapacity: requestedFrames
                        ), let inputLeft = input.floatChannelData?[0],
                           let inputRight = input.floatChannelData?[1] else {
                            throw NSError(domain: "ProjectMixdownExporter", code: 4, userInfo: [
                                NSLocalizedDescriptionKey: "خواندن یکی از کلیپ‌ها ناموفق بود."
                            ])
                        }
    
                        file.framePosition = sourceFrame
                        try file.read(into: input, frameCount: requestedFrames)
                        let available = Int(input.frameLength)
                        guard available == Int(requestedFrames) else {
                            throw NSError(domain: "ProjectMixdownExporter", code: 5, userInfo: [
                                NSLocalizedDescriptionKey: "خواندن کامل محدودهٔ صوتی یکی از کلیپ‌ها ناموفق بود."
                            ])
                        }

                        for index in 0..<available {
                            let target = destinationOffset + index
                            left[target] += inputLeft[index] * leftGain
                            right[target] += inputRight[index] * rightGain
                        }
                    }
                }
    
                // Keep Float32 headroom instead of hard-clipping the mix.
                // Users can lower the master or normalize/limit the exported
                // file later without the irreversible distortion of clipping.
                let master = project.masterVolume
                for index in 0..<Int(frameCount) {
                    left[index] *= master
                    right[index] *= master
                }
    
                try output.write(from: mixed)
                blockStart += Int64(frameCount)
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }
}

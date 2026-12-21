import XCTest
@testable import MediaCore

/// One test per bug found in the December 2026 review.
final class RegressionTests: XCTestCase {
    var out: URL!

    override func setUpWithError() throws {
        try XCTSkipIf(FFmpegLocator.find() == nil, "ffmpeg not installed")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: IntegrationTests.media.appendingPathComponent("sample_pal_ac3.mpg").path), "run scripts/make_test_media.sh")
        out = FileManager.default.temporaryDirectory.appendingPathComponent("regress-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    }

    override func tearDown() { if let out { try? FileManager.default.removeItem(at: out) } }

    // MARK: Helpers

    func media(_ n: String) -> URL { IntegrationTests.media.appendingPathComponent(n) }
    func source(_ n: String) throws -> SourceMedia { try SourceMedia.open([media(n)]) }

    func request(_ s: SourceMedia, _ ranges: [ClosedRange<Double>]? = nil) -> RenderRequest {
        let segs = (ranges ?? [0...s.info.duration]).map { Segment(sourceID: s.id, start: $0.lowerBound, end: $0.upperBound) }
        return RenderRequest(sources: [s], segments: segs, videoStream: s.info.videoStreams.first?.index,
                             audioStreams: Array(s.info.audioStreams.prefix(1).map(\.index)))
    }

    func run(_ kind: JobKind, _ req: RenderRequest, _ name: String, _ label: String = "", file: StaticString = #filePath, line: UInt = #line) throws -> MediaInfo {
        let plan = try CommandBuilder.plan(for: JobSpec(kind: kind, request: req, output: out.appendingPathComponent(name)), temporaryDirectory: out)
        if case .failed(let m) = FFmpegProcess(plan: plan, executable: FFmpegLocator.find()!).run() { XCTFail("\(label) \(name): \(m)", file: file, line: line) }
        return try MediaProbe.probe(plan.outputs[0].path)
    }

    @discardableResult
    func ffmpeg(_ args: [String]) throws -> String {
        let p = Process(), err = Pipe()
        p.executableURL = FFmpegLocator.find()!
        p.arguments = ["-hide_banner", "-nostdin", "-y"] + args
        p.standardError = err; p.standardOutput = FileHandle.nullDevice
        try p.run()
        let d = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: d, as: UTF8.self)
    }

    func frameHashes(_ input: String) throws -> [String] {
        let list = out.appendingPathComponent("hashes")
        try ffmpeg(["-i", input, "-map", "0:v:0", "-pix_fmt", "rgb24", "-f", "framemd5", list.path])
        return try String(contentsOf: list, encoding: .utf8).split(separator: "\n").filter { !$0.hasPrefix("#") }
            .map { $0.split(separator: ",").last!.trimmingCharacters(in: .whitespaces) }
    }

    // MARK: Conversions

    func testLosslessCutsInStreamsThatStartLate() throws {
        let late = out.appendingPathComponent("late.ts")
        try ffmpeg(["-i", media("sample_h264.ts").path, "-c", "copy", "-output_ts_offset", "1000", "-f", "mpegts", late.path])
        for s in [try SourceMedia.open([late]), try source("sample_h264.ts")] {
            let info = try run(.convert(.ts), request(s, [0...4, 8...12]), "cut-\(s.baseName).ts")
            XCTAssertEqual(info.duration, 8, accuracy: 0.4, s.displayName)
        }
    }

    /// Decoded frames are looked up in the source by checksum.
    func testExportsAndLosslessCutsStartOnTheRightFrame() throws {
        for name in ["sample_h264.ts", "sample_pal_ac3.mpg"] {
            let s = try source(name), v = s.info.videoStreams[0], origin = v.startTime - s.info.startTime
            let all = try frameHashes(s.inputSpec)
            func firstFrame(_ file: String) throws -> Int? { all.firstIndex(of: try frameHashes(out.appendingPathComponent(file).path).first ?? "") }
            let index = try StreamIndex.build(input: s.inputSpec, streamIndex: v.index)
            // Lossless: cut at two keyframes; both pieces must be whole.
            let k1 = index.keyframes[3], k2 = index.keyframes[7], end = index.keyframes[9]
            let single = try run(.convert(.mkv), request(s, [k1...k2]), "one.mkv", name)
            XCTAssertEqual(try firstFrame("one.mkv"), Int(((k1 - origin) * v.frameRate).rounded()), name)
            XCTAssertGreaterThan(single.duration, k2 - k1 - 0.1)
            _ = try run(.convert(.mkv), request(s, [k1...index.keyframes[4], k2...end]), "two.mkv", name)
            let joined = try frameHashes(out.appendingPathComponent("two.mkv").path)
            for k in [k1, k2] { XCTAssertTrue(joined.contains(all[Int(((k - origin) * v.frameRate).rounded())]), "\(name): keyframe at \(k) lost") }
            // Exports: any frame, with filtered and with copied audio, one or two segments.
            for (i, ranges) in [[0.5...1.5], [14.5...14.9], [5.3...6.3, 12.5...13.5]].enumerated() {
                let r = request(s, ranges)
                let hits = try CommandBuilder.plan(for: JobSpec(kind: .export(ExportSettings(kind: .mpeg4)), request: r, output: out.appendingPathComponent("n.mp4"))).commands[0].joined()
                XCTAssertTrue(hits.contains("trim=start="), name)
                for format in [AudioFormat.aac, .passThrough] {
                    var e = ExportSettings(kind: .quickTime); e.audioFormat = format; e.frameSize = FrameSize(320, 180)
                    let info = try run(.export(e), r, "e\(i).mov", "\(name) \(format)")
                    let want = ranges.reduce(0) { $0 + $1.upperBound - $1.lowerBound }
                    XCTAssertEqual(info.duration, want, accuracy: 0.12, "\(name) \(ranges) \(format)")
                    let frames = try frameHashes(out.appendingPathComponent("e\(i).mov").path).count
                    XCTAssertEqual(Double(frames), want * v.frameRate, accuracy: 2.5, "\(name) \(ranges) \(format)")
                }
            }
        }
    }

    func testElementaryVideoWithCompanionAudio() throws {
        let p = try source("sample_pal_ac3.mpg")
        _ = try run(.convert(.demuxM2VAC3), request(p), "d.m2v")
        let v = out.appendingPathComponent("d.m2v")
        let s = try SourceMedia.open([v], companionAudio: SequenceDetector.companionAudio(for: v))
        XCTAssertEqual(s.info.duration, 20, accuracy: 0.1)
        for (kind, name) in [(JobKind.convert(.mpeg), "a.mpg"), (.saveAs(.original), "b." + SaveAsFormat.original.fileExtension(source: s))] {
            let info = try run(kind, request(s), name)
            XCTAssertEqual(info.duration, 20, accuracy: 0.5, name)
            XCTAssertEqual(info.audioStreams.count, 1, name)
        }
    }

    func testSaveAsKeepsRecorderExtensions() throws {
        for (ext, sample) in [("mod", "sample_pal_ac3.mpg"), ("vro", "sample_pal_ac3.mpg"), ("dat", "sample_pal_ac3.mpg"), ("tod", "sample_h264.ts"),
                              ("rec", "sample_h264.ts"), ("vid", "sample_h264.ts"), ("tp0", "sample_h264.ts"), ("pvr", "sample_h264.ts"), ("m4v", "sample_portrait.mp4")] {
            let u = out.appendingPathComponent("cam.\(ext)")
            try FileManager.default.copyItem(at: media(sample), to: u)
            let s = try SourceMedia.open([u])
            let info = try run(.saveAs(.original), request(s), "saved.\(ext)")
            XCTAssertEqual(info.formatName, s.info.formatName, ext)
            XCTAssertEqual(info.duration, s.info.duration, accuracy: 0.5, ext)
        }
    }

    func testSilentFirstClipKeepsLaterSound() throws {
        let a = try source("sample_silent.mp4"), b = try source("sample_h264.ts")
        var r = request(a, [0...2])
        r.sources.append(b)
        r.segments.append(Segment(sourceID: b.id, start: 0, end: 2))
        r.selections[b.id] = StreamSelection(video: b.info.videoStreams[0].index, audio: [b.info.audioStreams[0].index])
        let info = try run(.export(ExportSettings(kind: .mpeg4)), r, "join.mp4")
        XCTAssertEqual(info.audioStreams.count, 1)
        XCTAssertEqual(info.duration, 4, accuracy: 0.3)
    }

    func testOnlyAppendedClipLeftWithOtherStreamNumbers() throws {
        let swapped = out.appendingPathComponent("swap.mp4")
        try ffmpeg(["-i", media("sample_portrait.mp4").path, "-map", "0:a", "-map", "0:v", "-c", "copy", swapped.path])
        let a = try source("sample_silent.mp4"), c = try SourceMedia.open([swapped])
        var r = request(a, [])
        r.sources.append(c)
        r.segments = [Segment(sourceID: c.id, start: 0, end: 2)]
        r.selections[c.id] = StreamSelection(video: c.info.videoStreams[0].index, audio: [c.info.audioStreams[0].index])
        for (kind, name) in [(JobKind.export(ExportSettings(kind: .mpeg4)), "x.mp4"), (.convert(.mkv), "y.mkv"), (.saveAs(.mov), "z.mov")] {
            let info = try run(kind, r, name)
            XCTAssertEqual(info.videoStreams.count, 1, name)
            XCTAssertEqual(info.audioStreams.count, 1, name)
        }
    }

    func testFrameExportMatchesThePlayersFrame() throws {
        for name in ["sample_pal_ac3.mpg", "sample_h264.ts", "sample_silent.mp4"] {
            let s = try source(name)
            let all = try frameHashes(s.inputSpec), length = 1 / s.info.videoStreams[0].frameRate
            func exported(_ t: Double) throws -> Int? {
                var r = request(s); r.frameTime = t
                _ = try run(.export(ExportSettings(kind: .frame)), r, "f.png")
                return all.firstIndex(of: try frameHashes(out.appendingPathComponent("f.png").path).first ?? "")
            }
            for offset in [0, 0.0001, 0.3 * length] { XCTAssertEqual(try exported(30 * length + offset), 30, "\(name) +\(offset)") }
            XCTAssertEqual(try exported(s.info.videoStreams[0].startTime - s.info.startTime + Double(all.count - 1) * length), all.count - 1, "\(name) last frame")
            XCTAssertEqual(try exported(s.info.duration), all.count - 1, "\(name) end")
        }
    }

    func testEncoderLimits() throws {
        let s = try source("sample_silent.mp4"), available = EncoderAvailability.available()
        for codec in [VideoCodec.cineform, .hap, .hapQ] where available.contains(codec.encoderName) {
            for size in [FrameSize(854, 480), FrameSize(1080, 1350)] {
                var e = ExportSettings(kind: .quickTime); e.videoCodec = codec; e.frameSize = size; e.audioFormat = .none
                let v = try run(.export(e), request(s, [0...0.2]), "c.mov", "\(codec) \(size.label)").videoStreams[0]
                XCTAssertLessThanOrEqual(abs(v.width - size.width), 8)
                XCTAssertLessThanOrEqual(abs(v.height - size.height), 8)
            }
        }
        var hap = ExportSettings(kind: .quickTime); hap.videoCodec = .hap; hap.frameSize = FrameSize(854, 480)
        let g = CommandBuilder.videoFilterChain(hap, source: s.info.videoStreams[0], watermarkInput: nil, sourceLabel: "a", outputLabel: "b").geometry
        XCTAssertEqual(g.width % 4, 0)
        let p = try source("sample_pal_ac3.mpg")
        for f in [AudioFormat.aac, .mp3, .mp2, .ac3, .opus] {
            for (channels, rate, bits) in [(2, 22050, 192), (2, 44100, 192), (2, 96000, 192), (2, 48000, 640), (1, 48000, 640), (0, 48000, 640)] {
                var e = ExportSettings(kind: .audio); e.audioFormat = f; e.audioChannels = channels; e.audioSampleRate = rate; e.audioBitrateKbps = bits
                let info = try run(.export(e), request(p, [0...1]), "a.\(e.outputExtension)", "\(channels) ch \(rate) Hz \(bits)k")
                XCTAssertEqual(info.duration, 1, accuracy: 0.2)
            }
        }
    }

    func testSurroundPairOfPlain51() throws {
        let w = out.appendingPathComponent("back.wav")
        try ffmpeg(["-f", "lavfi", "-i", "sine=frequency=440:duration=1", "-filter_complex", "[0]pan=5.1|c0=0*c0|c1=0*c0|c2=0*c0|c3=0*c0|c4=c0|c5=c0", w.path])
        var e = ExportSettings(kind: .audio); e.audioFormat = .wav; e.audioMix = .surroundPair
        _ = try run(.export(e), request(try SourceMedia.open([w])), "ls.wav")
        let text = try ffmpeg(["-i", out.appendingPathComponent("ls.wav").path, "-af", "volumedetect", "-f", "null", "-"])
        let peak = text.split(separator: "\n").first { $0.contains("max_volume") }?.split(separator: " ").dropLast().last.flatMap { Double($0) }
        XCTAssertGreaterThan(try XCTUnwrap(peak), -40)
    }

    func testCenterOffsetAndDeinterlaceAndDVDStandard() throws {
        let s = try source("sample_silent.mp4")
        var e = ExportSettings(kind: .frame); e.frameFormat = .png; e.frameSize = FrameSize(640, 480)
        var r = request(s); r.frameTime = 1
        _ = try run(.export(e), r, "p0.png")
        e.centerX = 100
        _ = try run(.export(e), r, "p1.png")
        // The left 100 pixels are now black.
        let text = try ffmpeg(["-i", out.appendingPathComponent("p1.png").path, "-vf", "crop=96:480:0:0,signalstats,metadata=print:key=lavfi.signalstats.YMAX", "-f", "null", "-"])
        XCTAssertTrue(text.contains("YMAX=0") || text.contains("YMAX=16"), text)
        XCTAssertNotEqual(try frameHashes(out.appendingPathComponent("p0.png").path), try frameHashes(out.appendingPathComponent("p1.png").path))

        var unknown = s.info.videoStreams[0]; unknown.fieldOrder = .unknown
        var d = ExportSettings(kind: .mpeg4); d.deinterlace = true
        XCTAssertTrue(CommandBuilder.videoFilterChain(d, source: unknown, watermarkInput: nil, sourceLabel: "a", outputLabel: "b").graph.contains("bwdif"))

        let pal = try source("sample_pal_ac3.mpg")
        for (standard, size, height, fps) in [(DVStandard.ntsc, FrameSize(720, 576), 480, 29.97), (.automatic, FrameSize(720, 480), 480, 29.97),
                                              (.pal, FrameSize(720, 480), 576, 25), (.automatic, FrameSize(720, 576), 576, 25)] {
            var m = ExportSettings(kind: .mpeg2); m.dvStandard = standard; m.frameSize = size
            let v = try run(.export(m), request(pal, [0...1]), "dvd.mpg").videoStreams[0]
            XCTAssertEqual(v.height, height, "\(standard) \(size.label)")
            XCTAssertEqual(v.frameRate, fps, accuracy: 0.01, "\(standard) \(size.label)")
        }
    }

    // MARK: Files are kept

    func testSourcesAreNeverOverwritten() throws {
        let parts = ["VTS_01_1.VOB", "VTS_01_2.VOB"].map { out.appendingPathComponent($0) }
        for p in parts { try FileManager.default.copyItem(at: media(p.lastPathComponent), to: p) }
        let s = try SourceMedia.open(parts)
        for target in [parts[0], parts[1], out.appendingPathComponent("vts_01_1.vob")] {
            XCTAssertThrowsError(try CommandBuilder.plan(for: JobSpec(kind: .saveAs(.original), request: request(s), output: target)))
        }
        XCTAssertNoThrow(try CommandBuilder.plan(for: JobSpec(kind: .saveAs(.original), request: request(s), output: out.appendingPathComponent("new.vob"))))
    }

    @MainActor func testBatchRenamesInsteadOfReplacing() throws {
        let s = try source("sample_pal_ac3.mpg"), q = BatchQueue()
        try Data("keep".utf8).write(to: out.appendingPathComponent("movie.ac3"))
        let demux = JobSpec(kind: .convert(.demuxM2VAC3), request: request(s), output: out.appendingPathComponent("movie.m2v"))
        XCTAssertEqual(q.add(demux, keepExisting: true).spec.output.lastPathComponent, "movie 2.m2v")
        XCTAssertEqual(q.add(demux, keepExisting: true).spec.output.lastPathComponent, "movie 3.m2v")
        let elsewhere = q.add(JobSpec(kind: .convert(.ts), request: request(s), output: URL(fileURLWithPath: "/nowhere/movie.ts")))
        try Data("keep".utf8).write(to: out.appendingPathComponent("movie.ts"))
        q.redirect([elsewhere.id], to: out)
        XCTAssertEqual(elsewhere.spec.output.lastPathComponent, "movie 2.ts")
    }

    // MARK: Queue, watch folders, downloads

    @MainActor func testCompletionScriptRunsOncePerBatch() async throws {
        let script = out.appendingPathComponent("s.sh"), mark = out.appendingPathComponent("ran")
        try "echo x >> '\(mark.path)'".write(to: script, atomically: true, encoding: .utf8)
        func runs() -> Int { (try? String(contentsOf: mark, encoding: .utf8))?.split(separator: "\n").count ?? 0 }
        let q = BatchQueue(); q.completionScript = script
        q.start(); try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(runs(), 0, "nothing was done")
        let bad = JobSpec(kind: .convert(.ts), request: RenderRequest(sources: [], segments: [], videoStream: nil, audioStreams: []), output: out.appendingPathComponent("x.ts"))
        q.add(bad); q.add(bad); q.start(); try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(runs(), 1)
    }

    @MainActor func testClearStopAndDeleteTasks() async throws {
        let s = try source("sample_h264.ts"), q = BatchQueue()
        q.simultaneousTasks = 1
        var e = ExportSettings(kind: .mpeg4); e.videoCodec = .hevc; e.frameSize = FrameSize(1920, 1080)
        for i in 0..<3 { q.add(JobSpec(kind: .export(e), request: request(s), output: out.appendingPathComponent("j\(i).mp4"))) }
        q.start()
        q.clearFinished()
        XCTAssertEqual(q.tasks.count, 3, "waiting tasks are not finished")
        q.stopEverything()
        XCTAssertEqual(q.tasks.dropFirst().map(\.status), [.cancelled, .cancelled])
        q.repeatTasks([q.tasks[1].id])
        let first = q.tasks[0].id
        q.remove([first])
        for _ in 0..<100 where q.tasks.contains(where: { $0.id == first }) { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(q.tasks.count, 2, "a running task deleted from the list leaves once it has stopped")
    }

    @MainActor func testWatchFolderNameClashesAndSilentClips() async throws {
        let root = out.appendingPathComponent("Hot"), fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let q = BatchQueue(), m = WatchFolderManager(queue: q, storeDirectory: out)
        m.persists = false
        m.addFolder(root)
        var f = m.folders[0]
        let mp4 = WatchOutput.builtIn[0], wav = WatchOutput.builtIn.first { $0.name == "Audio WAV" }!
        f.outputs = [mp4, mp4, wav]
        m.update(f)
        m.autoEncode = true
        q.isProcessing = true
        for name in ["clip.mp4", "clip.m4v"] { try fm.copyItem(at: media("sample_silent.mp4"), to: root.appendingPathComponent(name)) }
        for _ in 0..<150 {
            m.scanNow()
            if ((try? fm.contentsOfDirectory(atPath: f.sourceURL.path)) ?? []).count == 2 { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: f.outputURL.path).count, 4)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: f.sourceURL.path).count, 2, "silent clips skip the sound output and are filed")
        XCTAssertEqual(m.inFlightCount, 0)
    }

    func testDownloadErrorsAndPlaylists() async throws {
        let port = Int.random(in: 20000..<40000), server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-m", "http.server", "\(port)", "--bind", "127.0.0.1", "--directory", out.path]
        server.standardError = FileHandle.nullDevice; server.standardOutput = FileHandle.nullDevice
        try server.run(); defer { server.terminate() }
        try await Task.sleep(for: .seconds(2))
        let target = out.appendingPathComponent("dl.mp4")
        do { _ = try await Downloader().download(URL(string: "http://127.0.0.1:\(port)/missing.mp4")!, to: target); XCTFail("404 accepted") }
        catch { XCTAssertTrue(error.localizedDescription.contains("404"), error.localizedDescription) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))

        try ffmpeg(["-i", media("sample_h264.ts").path, "-c", "copy", "-hls_time", "4", "-hls_list_size", "0", out.appendingPathComponent("live.m3u8").path])
        let info = try run(.download(URL(string: "http://127.0.0.1:\(port)/live.m3u8")!), request(try source("sample_silent.mp4")), "live.mp4")
        XCTAssertEqual(info.duration, 15, accuracy: 0.5)
    }

    func testOddTimecodes() {
        for t in [".", ":", "..", "½", "nan", "inf", "", "-"] { XCTAssertNil(Timecode.parseGoTo(t), t) }
        XCTAssertEqual(Timecode.parse(".5"), 0.5)
        XCTAssertEqual(Timecode.parse("1:02:03.50"), 3723.5)
    }
}

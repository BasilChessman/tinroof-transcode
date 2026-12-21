import XCTest
import AppKit
@testable import AppMain
@testable import MediaCore

/// Drives the real player window, document and engine without putting windows on screen.
@MainActor
final class PlayerTests: XCTestCase {
    static let delegate = AppDelegate()
    static let media = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("TestMedia")
    var temp: URL!

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: Self.media.appendingPathComponent("sample_pal_ac3.mpg").path), "run scripts/make_test_media.sh")
        NSApplication.shared.delegate = Self.delegate
        Pref.register()
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("player-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { if let temp { try? FileManager.default.removeItem(at: temp) } }

    func player(_ name: String) throws -> PlayerWindowController { player(try SourceMedia.open([Self.media.appendingPathComponent(name)])) }
    func player(_ src: SourceMedia) -> PlayerWindowController {
        let p = PlayerWindowController(doc: PlayerDocument(source: src))
        p.engine.volume = 0
        return p
    }
    func wait(_ seconds: Double, until done: @escaping () -> Bool = { false }) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !done() { try await Task.sleep(for: .milliseconds(20)) }
    }

    func testEditsDuringPlaybackHappenAtThePlayhead() async throws {
        let p = try player("sample_pal_ac3.mpg")
        p.doc.inPoint = 10; p.doc.outPoint = 12
        p.copy(nil); p.cancelSelection(nil)
        p.playStop(nil)
        try await wait(1.5)
        p.paste(nil)
        XCTAssertFalse(p.engine.isPlaying)
        XCTAssertGreaterThan(try XCTUnwrap(p.doc.inPoint), 0.8, "pasted at the playhead, not where playback began")
        for action in [p.revertTrimming, p.revertAllChanges, p.undo, p.deleteAudioTrack] {
            p.playStop(nil)
            action(nil)
            XCTAssertFalse(p.engine.isPlaying)
        }
    }

    func testPlaybackRunsToTheEndWithAndWithoutVideo() async throws {
        let wav = temp.appendingPathComponent("a.wav")
        let f = Process(); f.executableURL = FFmpegLocator.find()!; f.standardError = FileHandle.nullDevice
        f.arguments = ["-f", "lavfi", "-i", "sine=duration=1", wav.path]
        try f.run(); f.waitUntilExit()
        for p in [player(try SourceMedia.open([wav])), try player("sample_silent.mp4")] {
            let end = p.doc.window.upperBound
            p.move(to: max(0, end - 1), extend: false)
            p.playStop(nil)
            try await wait(4) { !p.engine.isPlaying }
            XCTAssertFalse(p.engine.isPlaying, p.doc.title)
            XCTAssertEqual(p.doc.position, end, accuracy: 0.01, p.doc.title)
        }
    }

    func testStopAfterAnEarlierLoopReallyStops() async throws {
        let p = try player("sample_silent.mp4")
        p.doc.inPoint = 0; p.doc.outPoint = 0.5
        XCTAssertTrue(p.handleKey(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option, timestamp: 0, windowNumber: 0, context: nil,
                                                   characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40)!))
        try await wait(1.6)
        XCTAssertTrue(p.engine.isPlaying, "the selection loops")
        p.move(to: 1, extend: false)
        p.playStop(nil)
        try await wait(0.6)
        p.playStop(nil)
        XCTAssertFalse(p.engine.isPlaying)
    }

    func testEndOfFileShowsItsLastFrame() async throws {
        let p = try player("sample_h264.ts")
        try await wait(5) { p.currentFrameImage != nil }
        func pixels() -> Data? { p.currentFrameImage?.dataProvider?.data as Data? }
        let first = try XCTUnwrap(pixels())
        p.move(to: p.doc.window.upperBound, extend: false)
        try await wait(5) { pixels() != first }
        XCTAssertNotEqual(pixels(), first, "the picture from before the jump is still showing")
    }

    func testDeletedAudioComesBackWithUndo() throws {
        let p = try player("sample_pal_ac3.mpg"), track = p.doc.audioStream
        XCTAssertNotNil(track)
        p.deleteAudioTrack(nil)
        XCTAssertNil(p.doc.audioStream)
        p.undo(nil)
        XCTAssertEqual(p.doc.audioStream, track)
        p.redo(nil)
        XCTAssertNil(p.doc.audioStream)
        XCTAssertTrue(p.doc.renderRequest(lossless: false, allAudio: false).audioStreams.isEmpty)
    }

    func testKeyframeStepsCrossCuts() async throws {
        let p = try player("sample_pal_ac3.mpg")
        try await wait(10) { p.doc.primaryIndex != nil }
        p.doc.inPoint = 4; p.doc.outPoint = 6
        p.cut(nil)
        p.move(to: 4, extend: false)
        p.stepKeyframe(-1, extend: false)
        XCTAssertLessThan(p.doc.position, 3.99)
        XCTAssertGreaterThan(p.doc.position, 3)
        // From one keyframe, "Go to Keyframe" stays put.
        let k = p.doc.position
        p.goToKeyframe(nil)
        XCTAssertEqual(p.doc.position, k, accuracy: 0.001)
    }

    func testElementaryStreamDecodesAfterSeeking() async throws {
        let m2v = temp.appendingPathComponent("v.m2v")
        let f = Process(); f.executableURL = FFmpegLocator.find()!; f.standardError = FileHandle.nullDevice
        f.arguments = ["-i", Self.media.appendingPathComponent("sample_pal_ac3.mpg").path, "-map", "0:v", "-c", "copy", m2v.path]
        try f.run(); f.waitUntilExit()
        let p = player(try SourceMedia.open([m2v]))
        XCTAssertEqual(p.doc.window.upperBound, 20, accuracy: 0.1)
        try await wait(5) { p.currentFrameImage != nil }
        let first = try XCTUnwrap(p.currentFrameImage?.dataProvider?.data as Data?)
        p.move(to: 10, extend: false)
        try await wait(5) { (p.currentFrameImage?.dataProvider?.data as Data?) != first }
        XCTAssertNotEqual(p.currentFrameImage?.dataProvider?.data as Data?, first)
        p.doc.inPoint = 2; p.doc.outPoint = 5
        XCTAssertFalse(p.doc.renderRequest(lossless: true, allAudio: true).segments.isEmpty)
    }
}

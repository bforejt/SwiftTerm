//
//  HostResizeQueuedSizeTests.swift
//  SwiftTermTests
//
//  FalconTerm fork: the public `resize(cols:rows:)` (a host's resize, a font
//  change) drops a size a live resize queued, as `processSizeChange` does.
//  Without it the next frame put the queued counts back (FalconTerm card M1,
//  kept at the rebase onto v1.99.6: 56d5cb3 and e90b7a3 cover
//  `processSizeChange` but not this path).
//

#if os(macOS)
import AppKit
import Foundation
import Testing
@testable import SwiftTerm

@MainActor
@Suite(.serialized)
struct HostResizeQueuedSizeTests {

    private final class SizeRecordingDelegate: TerminalViewDelegate {
        var sizes: [(cols: Int, rows: Int)] = []

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            sizes.append((cols: newCols, rows: newRows))
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) {}
        func clipboardRead(source: TerminalView) -> Data? { nil }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    /// A clock the tests advance by hand, so the resume tick's 16 ms rate limit
    /// is not a hidden participant in every assertion.
    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var now: UInt64 = 1_000_000_000

        func read() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return now
        }

        func advance(seconds: Double) {
            lock.lock()
            now &+= UInt64(seconds * 1_000_000_000)
            lock.unlock()
        }
    }

    /// A view whose live resize a test starts and ends.
    private final class SwitchableLiveResizeTerminalView: TerminalView {
        var live = true
        override var inLiveResize: Bool { live }
    }

    private func makeSwitchableView(delegate: TerminalViewDelegate)
        -> (SwitchableLiveResizeTerminalView, ManualTickSource)
    {
        let view = SwitchableLiveResizeTerminalView(
            frame: CGRect(x: 0, y: 0, width: 400, height: 200),
            font: nil,
            options: TerminalOptions(cols: 80, rows: 24, scrollback: 100))
        view.frameDriver.invalidate()
        view.processSizeChange(newSize: view.frame.size)

        let source = ManualTickSource()
        let driver = FrameDriver(tickSource: source)
        let clock = TestClock()
        driver.nowUptimeNs = { clock.read() }
        driver.onTick = { [weak view] in view?.frameTick() }
        view.frameDriver = driver
        view.terminalDelegate = delegate
        return (view, source)
    }

    /// A host's `resize(cols:rows:)` after a queued 2-row size keeps its grid.
    @Test func aHostResizeAfterAQueuedSizeKeepsItsGrid() async {
        let delegate = SizeRecordingDelegate()
        let (view, source) = makeSwitchableView(delegate: delegate)
        await drainMainQueue()

        view.setFrameSize(CGSize(width: 640, height: 32))
        view.resize(cols: 50, rows: 20)

        await drainMainQueue()
        source.tick()
        await drainMainQueue()

        let actual = view.withTerminal { ($0.cols, $0.rows) }
        #expect(actual.0 == 50)
        #expect(actual.1 == 20)
    }
}
#endif

//
//  ResizeCoalescingTests.swift
//  SwiftTermTests
//
//  A live window drag calls `setFrameSize` on every step. Each one used to
//  resize the terminal synchronously and notify the delegate, which does the
//  pty ioctl. They now coalesce to one per frame (io-gaps.md G5b).
//

#if os(macOS)
import AppKit
import Foundation
import Testing
@testable import SwiftTerm

@MainActor
@Suite(.serialized)
struct ResizeCoalescingTests {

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

    /// Reports itself as mid-drag, which is the only condition under which
    /// resizes coalesce — see `queueSizeChange`. AppKit sets `inLiveResize`
    /// during a real drag and there is no way to ask for it, so a test has to
    /// say so itself.
    private final class LiveResizingTerminalView: TerminalView {
        override var inLiveResize: Bool { true }
    }

    /// Builds a view driven by a manual tick source, so "one frame" is an
    /// explicit call rather than a wait on a display link.
    ///
    /// The terminal starts at `TerminalOptions`' 80x24 while the frame implies
    /// something smaller, so the first coalesced resize would be that settle
    /// rather than anything a test did. `processSizeChange` — the synchronous
    /// API, which still exists for exactly this — gets it out of the way first.
    private func makeView(delegate: TerminalViewDelegate)
        -> (TerminalView, ManualTickSource, TestClock)
    {
        let view = LiveResizingTerminalView(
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
        return (view, source, clock)
    }

    @Test func tenSizesBetweenTicksProduceOneResize() async {
        let delegate = SizeRecordingDelegate()
        let (view, source, clock) = makeView(delegate: delegate)
        _ = clock
        await drainMainQueue()
        delegate.sizes.removeAll()

        // Ten steps of a drag, no frame in between.
        var lastSize = CGSize.zero
        for step in 1...10 {
            lastSize = CGSize(width: 400 + CGFloat(step) * 17,
                              height: 200 + CGFloat(step) * 11)
            view.setFrameSize(lastSize)
        }
        #expect(delegate.sizes.isEmpty)

        await drainMainQueue()
        source.tick()
        await drainMainQueue()

        // One notification, carrying the last size, not the ten intermediates.
        #expect(delegate.sizes.count == 1)
        let expectedRows = Int(lastSize.height / view.cellDimension.height)
        let expectedCols = Int(view.getEffectiveWidth(size: lastSize) / view.cellDimension.width)
        #expect(delegate.sizes.first?.cols == expectedCols)
        #expect(delegate.sizes.first?.rows == expectedRows)

        // And the terminal agrees with what the host was told.
        let actual = view.withTerminal { ($0.cols, $0.rows) }
        #expect(actual.0 == expectedCols)
        #expect(actual.1 == expectedRows)
    }

    /// A resize with nothing else happening still reaches the host: the queue
    /// is useless if nothing comes to drain it.
    @Test func resizeAloneIsDelivered() async {
        let delegate = SizeRecordingDelegate()
        let (view, source, clock) = makeView(delegate: delegate)
        _ = clock
        await drainMainQueue()
        delegate.sizes.removeAll()

        view.setFrameSize(CGSize(width: 640, height: 480))
        await drainMainQueue()
        source.tick()
        await drainMainQueue()

        #expect(delegate.sizes.count == 1)
        let actual = view.withTerminal { ($0.cols, $0.rows) }
        #expect(delegate.sizes.first?.cols == actual.0)
        #expect(delegate.sizes.first?.rows == actual.1)
    }

    /// Re-applying a size the terminal already has notifies nobody. Written as
    /// "resize, then resize to the same thing" rather than as a sub-cell
    /// wobble: a wobble depends on the cell size and on whether the scroller is
    /// showing, and the first version of this test failed for that reason
    /// rather than for the behaviour it meant to check.
    /// Outside a live resize the old synchronous path is still in force, and
    /// deliberately so: deferring `sizeChanged` breaks host re-entrancy guards
    /// (see `queueSizeChange`). This pins that, because the failure it prevents
    /// showed up only as a stall number in a load case.
    @Test func outsideALiveResizeTheChangeIsSynchronous() async {
        let delegate = SizeRecordingDelegate()
        let view = TerminalView(
            frame: CGRect(x: 0, y: 0, width: 400, height: 200),
            font: nil,
            options: TerminalOptions(cols: 80, rows: 24, scrollback: 100))
        view.frameDriver.invalidate()
        view.processSizeChange(newSize: view.frame.size)
        view.terminalDelegate = delegate
        delegate.sizes.removeAll()

        // No frame tick anywhere in here.
        view.setFrameSize(CGSize(width: 640, height: 480))

        #expect(delegate.sizes.count == 1)
        let actual = view.withTerminal { ($0.cols, $0.rows) }
        #expect(delegate.sizes.first?.cols == actual.0)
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

    private func grid(_ view: TerminalView, for size: CGSize) -> (cols: Int, rows: Int) {
        (Int(view.getEffectiveWidth(size: size) / view.cellDimension.width),
         Int(size.height / view.cellDimension.height))
    }

    /// A full-screen exit: a short layout mid-transition is queued during the
    /// live resize, the live resize ends, and the final layout lands after it,
    /// synchronously. The queued short size must not overwrite the final grid
    /// on the next frame (it left a terminal at 2 rows).
    @Test func aSizeQueuedDuringALiveResizeDoesNotOverwriteALaterSynchronousOne() async {
        let delegate = SizeRecordingDelegate()
        let (view, source) = makeSwitchableView(delegate: delegate)
        await drainMainQueue()
        delegate.sizes.removeAll()

        let short = CGSize(width: 640, height: 32)
        view.setFrameSize(short)
        #expect(delegate.sizes.isEmpty, "queued, not applied")

        view.live = false
        let final = CGSize(width: 640, height: 480)
        view.setFrameSize(final)
        let expected = grid(view, for: final)
        #expect(delegate.sizes.count == 1)

        await drainMainQueue()
        source.tick()
        await drainMainQueue()

        let actual = view.withTerminal { ($0.cols, $0.rows) }
        #expect(actual.0 == expected.cols)
        #expect(actual.1 == expected.rows, "the queued \(grid(view, for: short).rows) rows came back")
        #expect(delegate.sizes.count == 1, "\(delegate.sizes)")
        #expect(delegate.sizes.last?.rows == expected.rows)
    }

    /// A size queued after a synchronous resize (the next drag) is applied as
    /// before: only the sizes queued before it are superseded.
    @Test func aSizeQueuedAfterASynchronousResizeIsApplied() async {
        let delegate = SizeRecordingDelegate()
        let (view, source) = makeSwitchableView(delegate: delegate)
        await drainMainQueue()

        view.setFrameSize(CGSize(width: 640, height: 32))
        view.live = false
        view.setFrameSize(CGSize(width: 640, height: 480))
        view.live = true
        let next = CGSize(width: 500, height: 300)
        view.setFrameSize(next)
        delegate.sizes.removeAll()

        await drainMainQueue()
        source.tick()
        await drainMainQueue()

        let expected = grid(view, for: next)
        let actual = view.withTerminal { ($0.cols, $0.rows) }
        #expect(actual.0 == expected.cols)
        #expect(actual.1 == expected.rows)
        #expect(delegate.sizes.count == 1, "\(delegate.sizes)")
    }

    /// The end of a live resize: the next frame applies the size the drag
    /// queued last, once.
    @Test func theEndOfALiveResizeAppliesTheFinalFrame() async {
        let delegate = SizeRecordingDelegate()
        let (view, source) = makeSwitchableView(delegate: delegate)
        await drainMainQueue()
        delegate.sizes.removeAll()

        let final = CGSize(width: 640, height: 480)
        view.setFrameSize(final)
        #expect(delegate.sizes.isEmpty)

        view.live = false
        view.viewDidEndLiveResize()
        await drainMainQueue()
        source.tick()
        await drainMainQueue()

        let expected = grid(view, for: final)
        let actual = view.withTerminal { ($0.cols, $0.rows) }
        #expect(actual.0 == expected.cols)
        #expect(actual.1 == expected.rows)
        #expect(delegate.sizes.count == 1, "\(delegate.sizes)")

        source.tick()
        await drainMainQueue()
        #expect(delegate.sizes.count == 1, "the frame after it changes nothing: \(delegate.sizes)")
    }

    /// A live resize that ends while the frame is still a transient short one
    /// (a full-screen exit) does not resize the terminal to it: an alternate
    /// screen keeps its lines and its cursor once the final layout lands.
    @Test func endingALiveResizeOnAShortFrameKeepsTheScreen() async {
        let delegate = SizeRecordingDelegate()
        let (view, source) = makeSwitchableView(delegate: delegate)
        view.live = false
        let final = CGSize(width: 640, height: 480)
        view.setFrameSize(final)
        await drainMainQueue()
        source.tick()
        await drainMainQueue()
        let rows = view.withTerminal { $0.rows }
        #expect(rows > 20)
        var text = "\u{1b}[?1049h\u{1b}[H"
        for line in 0..<rows { text += "\u{1b}[\(line + 1);1Hline \(line)" }
        text += "\u{1b}[\(rows - 1);5H"
        view.feed(text: text)
        let cursor = view.withTerminal { $0.getCursorLocation() }
        delegate.sizes.removeAll()

        view.live = true
        view.setFrameSize(CGSize(width: 640, height: 32))
        view.live = false
        view.viewDidEndLiveResize()
        #expect(view.withTerminal { $0.rows } == rows, "not resized to the short frame")
        #expect(delegate.sizes.isEmpty)
        view.setFrameSize(final)
        await drainMainQueue()
        source.tick()
        await drainMainQueue()

        let after = view.withTerminal { terminal in
            (terminal.rows, terminal.getCursorLocation(),
             terminal.getLine(row: rows - 1)?.translateToString(trimRight: true))
        }
        #expect(after.0 == rows)
        #expect(after.1.x == cursor.x && after.1.y == cursor.y)
        #expect(after.2 == "line \(rows - 1)")
        #expect(delegate.sizes.isEmpty, "the grid never changed: \(delegate.sizes)")
    }

    /// A font change during a live resize: the queued size, measured with the
    /// old font, does not replace the new font's grid on the next frame.
    @Test func aFontChangeDuringALiveResizeKeepsItsGrid() async {
        let delegate = SizeRecordingDelegate()
        let (view, source) = makeSwitchableView(delegate: delegate)
        await drainMainQueue()

        view.setFrameSize(CGSize(width: 640, height: 480))
        view.font = NSFont.monospacedSystemFont(ofSize: view.font.pointSize * 2, weight: .regular)
        let afterFont = view.withTerminal { ($0.cols, $0.rows) }
        let expected = grid(view, for: view.frame.size)
        #expect(afterFont.0 == expected.cols && afterFont.1 == expected.rows)

        await drainMainQueue()
        source.tick()
        await drainMainQueue()

        let actual = view.withTerminal { ($0.cols, $0.rows) }
        #expect(actual.0 == afterFont.0)
        #expect(actual.1 == afterFont.1)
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

    /// A frame on the render loop that has already taken a queued size from
    /// the mailbox, then waits for the terminal lock while a synchronous
    /// resize runs, does not apply it. The test holds the terminal lock and
    /// does, under it, what `processSizeChange` does there; the frame can
    /// only run after.
    @Test func aFrameThatTookAQueuedSizeBeforeASynchronousResizeDoesNotApplyIt() throws {
        let delegate = SizeRecordingDelegate()
        let (view, _) = makeSwitchableView(delegate: delegate)

        view.setFrameSize(CGSize(width: 640, height: 32))
        let state = try #require(view.captureFrameViewState())
        view.publishFrameViewState(state)
        #expect(view.renderOwner.mailbox.hasPendingSize)

        let terminal: Terminal = view.terminal
        let owner = view.renderOwner
        terminal.terminalLock.lock()
        let frameDone = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            _ = owner.renderPublishedFrame()
            frameDone.signal()
        }
        // Until the frame has taken the size; it then waits for the lock.
        let deadline = Date().addingTimeInterval(5)
        while owner.mailbox.hasPendingSize, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.001)
        }
        let taken = !owner.mailbox.hasPendingSize
        owner.mailbox.supersedeQueuedSizes()
        terminal.resize(cols: 60, rows: 30)
        terminal.terminalLock.unlock()
        #expect(taken, "the frame took the queued size")
        #expect(frameDone.wait(timeout: .now() + 5) == .success)

        let actual = view.withTerminal { ($0.cols, $0.rows) }
        #expect(actual.0 == 60)
        #expect(actual.1 == 30, "the frame applied the 2 rows it had taken")
    }

    @Test func repeatingTheSameSizeReportsOnce() async {
        let delegate = SizeRecordingDelegate()
        let (view, source, clock) = makeView(delegate: delegate)
        _ = clock
        await drainMainQueue()
        delegate.sizes.removeAll()

        let target = CGSize(width: 640, height: 480)
        view.setFrameSize(target)
        await drainMainQueue()
        source.tick()
        await drainMainQueue()
        #expect(delegate.sizes.count == 1)

        view.setFrameSize(target)
        await drainMainQueue()
        source.tick()
        await drainMainQueue()

        #expect(delegate.sizes.count == 1)
    }
}
#endif

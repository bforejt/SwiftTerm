//
//  FalconTermHardeningTests.swift
//
//  FalconTerm fork hardening (beta.5 security sweep, 2026-12-06): the title
//  stack cap, the DECRQCRA option and its checksum overflow, and the switch
//  that turns inline images (OSC 1337 File= and Sixel) off. This file is not
//  restricted to macOS, so the tests also run on Linux.
//
import Foundation
import Testing

@testable import SwiftTerm

/// Records image requests and replies.
final class ImageRecordingDelegate: TerminalDelegate {
    private(set) var sentData: [[UInt8]] = []
    private(set) var images = 0
    private(set) var bitmaps = 0
    var trusted = true

    func send(source: Terminal, data: ArraySlice<UInt8>) { sentData.append(Array(data)) }
    func isProcessTrusted(source: Terminal) -> Bool { trusted }
    func createImage(source: Terminal, data: TerminalData, width: ImageSizeRequest, height: ImageSizeRequest, preserveAspectRatio: Bool) {
        images += 1
    }
    func createImageFromBitmap(source: Terminal, bytes: inout [UInt8], width: Int, height: Int) {
        bitmaps += 1
    }
    var replies: String { String(decoding: sentData.joined(), as: UTF8.self) }
}

struct FalconTermHardeningTests {
    private let esc = "\u{1b}"

    private func make(_ configure: (inout TerminalOptions) -> Void = { _ in })
        -> (Terminal, ImageRecordingDelegate) {
        let delegate = ImageRecordingDelegate()
        var options = TerminalOptions(cols: 20, rows: 5)
        configure(&options)
        return (Terminal(delegate: delegate, options: options), delegate)
    }

    // MARK: - Title stack

    @Test func theTitleStackStopsAtItsDepth() {
        // The terminal holds its delegate weakly; keep it alive for the test.
        let (terminal, delegate) = make()
        withExtendedLifetime(delegate) {
            for _ in 0..<10_000 {
                terminal.feed(text: "\(esc)[22;0t")
            }
            #expect(terminal.terminalTitleStack.count == Terminal.maximumTitleStackDepth)
            #expect(terminal.terminalIconStack.count == Terminal.maximumTitleStackDepth)
        }
    }

    @Test func aFullStackDropsTheOldestTitle() {
        let (terminal, delegate) = make()
        defer { withExtendedLifetime(delegate) {} }
        for n in 0..<(Terminal.maximumTitleStackDepth + 3) {
            terminal.feed(text: "\(esc)]2;t\(n)\u{7}\(esc)[22;2t")
        }
        #expect(terminal.terminalTitleStack.first == "t3")
        #expect(terminal.terminalTitleStack.last == "t\(Terminal.maximumTitleStackDepth + 2)")
        // Pops still restore the newest first.
        terminal.feed(text: "\(esc)]2;other\u{7}\(esc)[23;2t")
        #expect(terminal.terminalTitle == "t\(Terminal.maximumTitleStackDepth + 2)")
    }

    // MARK: - DECRQCRA

    private func checksumRequest(_ terminal: Terminal, rows: Int, cols: Int) {
        terminal.feed(text: "\(esc)[7;1;1;1;\(rows);\(cols)*y")
    }

    @Test func aDisabledChecksumAnswersZero() {
        let (terminal, delegate) = make { $0.enableRectangularAreaChecksum = false }
        terminal.feed(text: "secret")
        checksumRequest(terminal, rows: 1, cols: 6)
        #expect(delegate.replies == "\(esc)P7!~0000\(esc)\\")
    }

    @Test func anEnabledChecksumAnswersTheContents() {
        let (terminal, delegate) = make { $0.enableRectangularAreaChecksum = true }
        terminal.feed(text: "A")
        checksumRequest(terminal, rows: 1, cols: 1)
        #expect(delegate.replies == "\(esc)P7!~0041\(esc)\\")
    }

    @Test func aScreenOfHighCodePointsDoesNotOverflowTheChecksum() {
        // 4,000 cells of U+10FFFD sum to more than UInt32.max; before the
        // fix this trapped.
        let delegate = ImageRecordingDelegate()
        var options = TerminalOptions(cols: 80, rows: 50)
        options.enableRectangularAreaChecksum = true
        let terminal = Terminal(delegate: delegate, options: options)
        terminal.feed(text: String(repeating: "\u{10FFFD}", count: 80 * 50 - 1))
        checksumRequest(terminal, rows: 50, cols: 80)
        #expect(delegate.replies.hasPrefix("\(esc)P7!~"))
    }

    @Test func theChecksumIsOffInReleaseBuildsByDefault() {
        #if DEBUG
        #expect(TerminalOptions.default.enableRectangularAreaChecksum)
        #else
        #expect(!TerminalOptions.default.enableRectangularAreaChecksum)
        #endif
    }

    // MARK: - Inline images

    // A 1x1 PNG; its bytes don't matter, the delegate only counts calls.
    private let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg=="
    private var sixel: String { "\(esc)P0;0;0q#0;2;100;0;0#0~~~\(esc)\\" }

    @Test func inlineImagesAreShownByDefault() {
        let (terminal, delegate) = make()
        terminal.feed(text: "\(esc)]1337;File=inline=1:\(pngBase64)\u{7}")
        terminal.feed(text: sixel)
        #expect(delegate.images == 1)
        #expect(delegate.bitmaps == 1)
    }

    @Test func turnedOffInlineImagesAreDroppedUndecoded() {
        let (terminal, delegate) = make { $0.enableInlineImages = false }
        terminal.feed(text: "\(esc)]1337;File=inline=1:\(pngBase64)\u{7}")
        terminal.feed(text: sixel)
        #expect(delegate.images == 0)
        #expect(delegate.bitmaps == 0)
        // The terminal keeps working after the dropped sequences.
        terminal.feed(text: "ok")
        #expect(TerminalTestHarness.lineText(buffer: terminal.buffer, row: 0)?.hasPrefix("ok") == true)
    }

    @Test func theSwitchCanChangeAtRunTime() {
        let (terminal, delegate) = make { $0.enableInlineImages = false }
        terminal.feed(text: sixel)
        terminal.options.enableInlineImages = true
        terminal.feed(text: sixel)
        #expect(delegate.bitmaps == 1)
    }
}

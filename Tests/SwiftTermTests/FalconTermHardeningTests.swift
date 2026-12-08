//
//  FalconTermHardeningTests.swift
//
//  FalconTerm fork: the DECRQCRA checksum wraps instead of trapping. The
//  option that turns DECRQCRA off and the title-stack cap are upstream's
//  (63621ed, 3763650). This file is not restricted to macOS.
//
import Foundation
import Testing

@testable import SwiftTerm

/// Records replies.
final class ChecksumRecordingDelegate: TerminalDelegate {
    private(set) var sentData: [[UInt8]] = []
    func send(source: Terminal, data: ArraySlice<UInt8>) { sentData.append(Array(data)) }
    func isProcessTrusted(source: Terminal) -> Bool { true }
    var replies: String { String(decoding: sentData.joined(), as: UTF8.self) }
}

struct FalconTermHardeningTests {
    private let esc = "\u{1b}"

    @Test func aScreenOfHighCodePointsDoesNotOverflowTheChecksum() {
        // 4,000 cells of U+10FFFD sum to more than UInt32.max; with `+=` this
        // trapped.
        let delegate = ChecksumRecordingDelegate()
        var options = TerminalOptions(cols: 80, rows: 50)
        options.enableRectangularAreaChecksum = true
        let terminal = Terminal(delegate: delegate, options: options)
        terminal.feed(text: String(repeating: "\u{10FFFD}", count: 80 * 50 - 1))
        terminal.feed(text: "\(esc)[7;1;1;1;50;80*y")
        #expect(delegate.replies.hasPrefix("\(esc)P7!~"))
        withExtendedLifetime(delegate) {}
    }
}

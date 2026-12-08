//
//  HyperlinkPayloadLimitTests.swift
//
//  FalconTerm fork: `TerminalOptions.maximumHyperlinkPayloads` keeps one
//  terminal from spending every process-wide payload code. This file is not
//  restricted to macOS.
//
import Foundation
import Testing

@testable import SwiftTerm

private final class LinkTestDelegate: TerminalDelegate {
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}

@Suite(.serialized)
struct HyperlinkPayloadLimitTests {
    private static func link(_ url: String, _ text: String = "x") -> String {
        "\u{1b}]8;;\(url)\u{1b}\\\(text)\u{1b}]8;;\u{1b}\\"
    }

    private static func payload(_ terminal: Terminal, row: Int) -> String? {
        terminal.buffer.lines[row][0].getPayload().map { "\($0)" }
    }

    /// Feeds `count` distinct links, one per line, in chunks.
    private static func feedLinks(_ terminal: Terminal, prefix: String, count: Int) {
        var chunk = ""
        for i in 0..<count {
            chunk += link("https://\(prefix).example/\(i)") + "\r\n"
            if i % 1000 == 999 {
                terminal.feed(text: chunk)
                chunk = ""
            }
        }
        terminal.feed(text: chunk)
    }

    @Test func aTerminalAtItsLimitPrintsANewLinkAsTextOnly() {
        let delegate = LinkTestDelegate()
        var options = TerminalOptions(cols: 30, rows: 5, scrollback: 1_000)
        options.maximumHyperlinkPayloads = 100
        let terminal = Terminal(delegate: delegate, options: options)
        Self.feedLinks(terminal, prefix: "a", count: 100)
        // All 100 are still in the scrollback.
        terminal.feed(text: Self.link("https://a.example/new", "n"))
        let row = terminal.buffer.y + terminal.buffer.yBase
        #expect(Self.payload(terminal, row: row) == nil)
        #expect(terminal.buffer.lines[row][0].getCharacter() == "n")
        // A link the terminal already holds still resolves.
        terminal.feed(text: "\r\n" + Self.link("https://a.example/7", "s"))
        let again = terminal.buffer.y + terminal.buffer.yBase
        #expect(Self.payload(terminal, row: again) == ";https://a.example/7")
        withExtendedLifetime(delegate) {}
    }

    @Test func aTerminalBelowItsLimitAfterTrimmingResolvesNewLinks() {
        let delegate = LinkTestDelegate()
        var options = TerminalOptions(cols: 30, rows: 5, scrollback: 50)
        options.maximumHyperlinkPayloads = 100
        let terminal = Terminal(delegate: delegate, options: options)
        // 400 links through a 55-line buffer: older ones leave the scrollback,
        // so collections keep the terminal under its limit.
        Self.feedLinks(terminal, prefix: "b", count: 400)
        terminal.feed(text: Self.link("https://b.example/last", "l"))
        let row = terminal.buffer.y + terminal.buffer.yBase
        #expect(Self.payload(terminal, row: row) == ";https://b.example/last")
        withExtendedLifetime(delegate) {}
    }

    /// One terminal keeps more links live than there are codes; another still
    /// gets one. Without the limit the second link is plain text (OBSERVED on
    /// v1.99.6 with 66,000 links).
    @Test func oneTerminalCannotTakeEveryCode() {
        let delegate = LinkTestDelegate()
        var options = TerminalOptions(cols: 30, rows: 5, scrollback: 70_000)
        options.maximumHyperlinkPayloads = 8_192
        let hog = Terminal(delegate: delegate, options: options)
        Self.feedLinks(hog, prefix: "hog", count: 66_000)
        let other = Terminal(delegate: delegate, options: TerminalOptions(cols: 30, rows: 5, scrollback: 10))
        other.feed(text: Self.link("https://other.example/open", "o"))
        #expect(Self.payload(other, row: 0) == ";https://other.example/open")
        withExtendedLifetime((hog, delegate)) {}
    }

    @Test func theDefaultIsNoLimit() {
        #expect(TerminalOptions.default.maximumHyperlinkPayloads == nil)
    }
}

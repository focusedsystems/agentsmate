import Foundation
import XCTest
import AgentsMateStatus
@testable import AgentsMate

/// Quoted text reaches a shell as one argument, unchanged.
final class ShellQuoteTests: XCTestCase {
    private let samples = [
        "", "plain", "two words", "it's", "'", "''", "'a'",
        "a'\u{301}b", "a'\u{338}b", "a'\u{FE0F}b", "a'\u{200D}b", "'\u{301}", "\u{301}'\u{301}'",
        "a'\u{301}\u{338} b 'c", "café", "cafe\u{301}", "$HOME", "$(printf x)", "`printf x`",
        "back\\slash", "\"double\"", "line\nbreak", "tab\there", "-n", "*", "a;b|c&d", "é'ü",
    ]

    /// The script goes in on standard input: `Process` decomposes accented
    /// text in its arguments, which would change the bytes before any shell.
    private func output(of script: String) throws -> Data {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-s"]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        input.fileHandleForWriting.write(Data((script + "\n").utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return data
    }

    /// What `/bin/sh` passes on as arguments for `words`.
    private func arguments(_ words: [String]) throws -> [Data] {
        let data = try output(of: "/usr/bin/printf '%s\\0' " + words.joined(separator: " "))
        XCTAssertEqual(data.last, 0)
        return data.dropLast().split(separator: 0, omittingEmptySubsequences: false).map { Data($0) }
    }

    private func check(_ quote: (String) -> String, file: StaticString = #filePath, line: UInt = #line) throws {
        for sample in samples {
            XCTAssertEqual(try arguments([quote(sample)]), [Data(sample.utf8)],
                           "\(sample.unicodeScalars.map { String($0.value, radix: 16) })", file: file, line: line)
        }
        XCTAssertEqual(try arguments(samples.map(quote)), samples.map { Data($0.utf8) }, file: file, line: line)
    }

    func testShellQuotePassesTextThroughUnchanged() throws { try check(ShellQuote.quote) }

    func testShellWordsPassesTextThroughUnchanged() throws { try check(ShellWords.quote) }

    /// The text passes through a second shell as it does over ssh.
    func testQuotingTwiceSurvivesTwoShells() throws {
        for sample in samples {
            let inner = "/usr/bin/printf '%s\\0' " + ShellQuote.quote(sample)
            let outer = "/bin/sh -c " + ShellQuote.quote(inner)
            let data = try output(of: outer)
            XCTAssertEqual(data, Data(sample.utf8) + Data([0]))
        }
    }

    func testPlainTextIsQuotedAsBefore() {
        XCTAssertEqual(ShellQuote.quote("two words"), "'two words'")
        XCTAssertEqual(ShellQuote.quote("it's"), "'it'\\''s'")
        XCTAssertEqual(ShellWords.quote("it's"), "'it'\\''s'")
    }

    func testTmuxNameCheckSeesMarksOnForbiddenCharacters() {
        for name in ["a'\u{301}b", "a:\u{301}b", "a.\u{301}b", "-\u{301}a", "a\r\nb", "a'b", "-a", ""] {
            XCTAssertFalse(AgentSessionStop.isValidTmuxName(name), name)
        }
        for name in ["work", "my-lane_2", "café"] {
            XCTAssertTrue(AgentSessionStop.isValidTmuxName(name), name)
        }
    }
}

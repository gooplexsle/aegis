import Foundation
import XCTest
@testable import PetCore

final class EventReceiverParserTests: XCTestCase {
    func testFragmentedHeaderAtEveryBoundaryProducesTheSameRequest() {
        let body = Data(#"{"event":"含中文的 hook body"}"#.utf8)
        let head = Data("POST /event HTTP/1.1\r\nX-PeT-AgEnT: codex\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        let expectedHeaders = ["x-pet-agent": "codex", "content-length": "\(body.count)"]

        for split in 0...head.count {
            let parser = EventReceiver.RequestParser()
            XCTAssertEqual(parser.append(Data(head.prefix(split))), .incomplete, "split=\(split)")
            XCTAssertEqual(parser.append(Data(head.dropFirst(split))), .incomplete, "split=\(split)")
            XCTAssertEqual(parser.append(body), .done(expectedHeaders, body), "split=\(split)")
        }
    }

    func testOneByteHeaderChunksAndFragmentedBodyPreserveBinaryBytes() {
        // Body delimiters must remain payload rather than restarting header parsing.
        let pattern = Data([0, 13, 10, 13, 10, 255, 58, 32, 123, 125])
        var body = Data()
        for _ in 0..<10_000 { body.append(pattern) }
        let head = Data("POST /event HTTP/1.1\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        let parser = EventReceiver.RequestParser()

        for byte in head {
            XCTAssertEqual(parser.append(Data([byte])), .incomplete)
        }
        var offset = 0
        while offset < body.count {
            let end = min(offset + 257, body.count)
            let parsed = parser.append(Data(body[offset..<end]))
            if end < body.count {
                XCTAssertEqual(parsed, .incomplete)
            } else {
                XCTAssertEqual(parsed, .done(["content-length": "\(body.count)"], body))
            }
            offset = end
        }
    }

    func testBodyCompletesOnlyAtDeclaredLengthAndIgnoresTrailingBytes() {
        let parser = EventReceiver.RequestParser()
        XCTAssertEqual(parser.append(Data("POST /event HTTP/1.1\r\nContent-Length: 4\r\n\r\nab".utf8)),
                       .incomplete)
        XCTAssertEqual(parser.append(Data("c".utf8)), .incomplete)
        XCTAssertEqual(parser.append(Data("dextra".utf8)),
                       .done(["content-length": "4"], Data("abcd".utf8)))

        let empty = Data("POST /event HTTP/1.1\r\nContent-Length: 0\r\n\r\n".utf8)
        XCTAssertEqual(EventReceiver.parse(empty), .done(["content-length": "0"], Data()))
    }

    func testOversizedBodyIsRejectedAsSoonAsItsHeaderIsComplete() {
        let parser = EventReceiver.RequestParser()
        let head = Data("POST /event HTTP/1.1\r\nContent-Length: \(EventReceiver.maxBody + 1)\r\n\r\n".utf8)
        XCTAssertEqual(parser.append(Data(head.dropLast())), .incomplete)
        XCTAssertEqual(parser.append(Data(head.suffix(1))), .tooLarge)
    }

    func testMaximumBodyLengthIsAcceptedAcrossChunks() {
        let parser = EventReceiver.RequestParser()
        let length = EventReceiver.maxBody
        let head = Data("POST /event HTTP/1.1\r\nContent-Length: \(length)\r\n\r\n".utf8)
        XCTAssertEqual(parser.append(head), .incomplete)
        let chunk = Data(repeating: 0x41, count: 64 << 10)
        for _ in 0..<(length / chunk.count - 1) {
            XCTAssertEqual(parser.append(chunk), .incomplete)
        }
        guard case .done(let headers, let body) = parser.append(chunk) else {
            return XCTFail("The inclusive body size limit should be accepted")
        }
        XCTAssertEqual(headers["content-length"], "\(length)")
        XCTAssertEqual(body.count, length)
        XCTAssertTrue(body.allSatisfy { $0 == 0x41 })
    }

    func testMalformedFramingStillRejectsAfterFragmentedHeaders() {
        for head in [
            "GET /event HTTP/1.1\r\nContent-Length: 0\r\n\r\n",
            "POST /other HTTP/1.1\r\nContent-Length: 0\r\n\r\n",
            "POST /event HTTP/1.1\r\n\r\n",
            "POST /event HTTP/1.1\r\nContent-Length: -1\r\n\r\n",
            "POST /event HTTP/1.1\r\nContent-Length: invalid\r\n\r\n",
            "POST /event HTTP/1.1\r\nContent-Length: 0\r\nTransfer-Encoding: chunked\r\n\r\n"
        ] {
            let bytes = Data(head.utf8)
            let parser = EventReceiver.RequestParser()
            XCTAssertEqual(parser.append(Data(bytes.dropLast(2))), .incomplete)
            XCTAssertEqual(parser.append(Data(bytes.suffix(2))), .bad)
        }
    }

    func testHeaderLimitPreservesIncompleteAndCompleteRejections() {
        let parser = EventReceiver.RequestParser()
        XCTAssertEqual(parser.append(Data(repeating: 0x41, count: EventReceiver.maxHeader)), .incomplete)
        XCTAssertEqual(parser.append(Data([0x41])), .tooLarge)

        // A terminated header beyond the limit retains the existing bad-request result.
        let oversized = Data("POST /event HTTP/1.1\r\nX-Long: \(String(repeating: "a", count: EventReceiver.maxHeader))\r\nContent-Length: 0\r\n\r\n".utf8)
        XCTAssertEqual(EventReceiver.parse(oversized), .bad)
    }

    func testMaximumLengthHeaderAcceptsFragmentedSeparator() {
        let headerPrefix = "POST /event HTTP/1.1\r\nContent-Length: 0\r\nX-Padding: "
        let paddingCount = EventReceiver.maxHeader - headerPrefix.utf8.count
        let head = Data((headerPrefix + String(repeating: "a", count: paddingCount)).utf8)
        let separator = Data("\r\n\r\n".utf8)

        XCTAssertEqual(head.count, EventReceiver.maxHeader)
        for split in 1..<separator.count {
            let parser = EventReceiver.RequestParser()
            var firstChunk = head
            firstChunk.append(separator.prefix(split))
            XCTAssertEqual(parser.append(firstChunk), .incomplete, "split=\(split)")
            XCTAssertEqual(parser.append(Data(separator.dropFirst(split))),
                           .done(["content-length": "0", "x-padding": String(repeating: "a", count: paddingCount)], Data()),
                           "split=\(split)")
        }
    }

    func testWholeBufferParserAcceptsADataSliceWithNonzeroStartIndex() {
        let head = Data("POST /event HTTP/1.1\r\nContent-Length: 4\r\n\r\nbody".utf8)
        var storage = Data(repeating: 0xFF, count: 11)
        storage.append(head)
        let slice = storage.dropFirst(11)
        XCTAssertEqual(EventReceiver.parse(slice),
                       .done(["content-length": "4"], Data("body".utf8)))
    }
}

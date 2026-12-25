import XCTest
@testable import SONORA

/// 本地 URLProtocol 桩：不联网，按需返回正常分块响应 / 超大响应 / 延迟响应，用来驱动 LimitedHTTPLoader 的三条分支
private final class MockURLProtocol: URLProtocol {
    struct Stub {
        var statusCode = 200
        var headers: [String: String] = [:]
        var chunks: [Data] = []
        /// 延迟多久后开始回包，用来制造「请求进行中」的窗口测试取消
        var delay: TimeInterval = 0
        /// 回包结束前抛出的错误（用来验证非取消错误原样透传）
        var error: Error?
        var onStart: (() -> Void)?
        var onStop: (() -> Void)?
    }

    private static let lock = NSLock()
    private static var stub: Stub?

    private let stateLock = NSLock()
    private var stopped = false

    static func install(_ stub: Stub) {
        lock.lock()
        self.stub = stub
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        stub = nil
        lock.unlock()
    }

    private static func currentStub() -> Stub? {
        lock.lock()
        defer { lock.unlock() }
        return stub
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let stub = Self.currentStub() else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        stub.onStart?()
        let work: () -> Void = { [weak self] in
            guard let self, !self.isStopped else { return }
            guard let url = self.request.url,
                  let response = HTTPURLResponse(
                    url: url,
                    statusCode: stub.statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: stub.headers
                  ) else {
                self.client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in stub.chunks {
                if self.isStopped { return }
                self.client?.urlProtocol(self, didLoad: chunk)
            }
            if let error = stub.error {
                self.client?.urlProtocol(self, didFailWithError: error)
            } else {
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
        if stub.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + stub.delay, execute: work)
        } else {
            DispatchQueue.global().async(execute: work)
        }
    }

    override func stopLoading() {
        stateLock.lock()
        let wasStopped = stopped
        stopped = true
        stateLock.unlock()
        if !wasStopped {
            Self.currentStub()?.onStop?()
        }
    }

    private var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }
}

final class LimitedHTTPLoaderTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        return URLSession(configuration: configuration)
    }

    private func makeRequest(_ path: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://example.com/\(path)")!)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }

    private func assertTooLarge(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        guard case AppError.message(let text) = error else {
            XCTFail("应抛出 AppError.message，实际为 \(error)", file: file, line: line)
            return
        }
        XCTAssertEqual(text, "响应内容过大", file: file, line: line)
    }

    /// 正常读取：分块数据完整拼接，且刚好等于 maxBytes 时允许通过
    func testNormalReadReturnsCompleteBodyAtExactLimit() async throws {
        let body = Data((0..<100_000).map { UInt8($0 % 251) })
        let chunkSize = 16_384
        let chunks = stride(from: 0, to: body.count, by: chunkSize).map { offset in
            body.subdata(in: offset..<min(offset + chunkSize, body.count))
        }
        MockURLProtocol.install(.init(headers: ["Content-Length": "\(body.count)"], chunks: chunks))

        let session = makeSession()
        defer { session.invalidateAndCancel() }

        let (data, response) = try await LimitedHTTP.data(makeRequest("normal"), maxBytes: body.count, session: session)

        XCTAssertEqual(data, body)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertEqual(http.url?.path, "/normal")
    }

    /// 多块大数据：2MB 响应分 128 块返回，验证跨块累积不丢数据（也覆盖数组扩容路径）
    func testLargeBodyAcrossManyChunks() async throws {
        let total = 2 * 1024 * 1024
        var bytes = [UInt8](repeating: 0, count: total)
        for index in 0..<total {
            bytes[index] = UInt8((index &* 31) % 251)
        }
        let body = Data(bytes)
        let chunkSize = 16 * 1024
        let chunks = stride(from: 0, to: body.count, by: chunkSize).map { offset in
            body.subdata(in: offset..<min(offset + chunkSize, body.count))
        }
        XCTAssertEqual(chunks.count, 128)
        MockURLProtocol.install(.init(headers: ["Content-Length": "\(body.count)"], chunks: chunks))

        let session = makeSession()
        defer { session.invalidateAndCancel() }

        let (data, _) = try await LimitedHTTP.data(makeRequest("large"), maxBytes: body.count + 1, session: session)

        XCTAssertEqual(data.count, body.count)
        XCTAssertEqual(data, body)
    }

    /// 大响应拒绝（一）：Content-Length 声明的长度超过上限，不读响应体直接取消任务
    func testRejectsOversizedExpectedContentLength() async {
        let stopped = expectation(description: "超限后底层任务被取消")
        MockURLProtocol.install(.init(
            headers: ["Content-Length": "\(2 * 1024 * 1024)"],
            chunks: [Data(repeating: 0x41, count: 2048)],
            onStop: { stopped.fulfill() }
        ))

        let session = makeSession()
        defer { session.invalidateAndCancel() }

        do {
            _ = try await LimitedHTTP.data(makeRequest("oversized-header"), maxBytes: 64 * 1024, session: session)
            XCTFail("应拒绝超过 maxBytes 的响应")
        } catch {
            assertTooLarge(error)
        }
        await fulfillment(of: [stopped], timeout: 3)
    }

    /// 大响应拒绝（二）：没有 Content-Length，靠流式累计字节数触发上限并取消任务
    func testRejectsOversizedStreamingBody() async {
        let stopped = expectation(description: "超限后底层任务被取消")
        MockURLProtocol.install(.init(
            headers: [:],
            chunks: [
                Data(repeating: 0x41, count: 400),
                Data(repeating: 0x42, count: 400),
                Data(repeating: 0x43, count: 400)
            ],
            onStop: { stopped.fulfill() }
        ))

        let session = makeSession()
        defer { session.invalidateAndCancel() }

        do {
            _ = try await LimitedHTTP.data(makeRequest("oversized-stream"), maxBytes: 1000, session: session)
            XCTFail("应拒绝流式累计超过 maxBytes 的响应")
        } catch {
            assertTooLarge(error)
        }
        await fulfillment(of: [stopped], timeout: 3)
    }

    /// 取消映射：请求进行中被取消时，抛出的必须是 CancellationError（调用方据此静默忽略）
    func testCancellationMapsToCancellationError() async {
        let started = expectation(description: "请求已开始")
        MockURLProtocol.install(.init(
            headers: ["Content-Length": "4"],
            chunks: [Data("late".utf8)],
            delay: 5,
            onStart: { started.fulfill() }
        ))

        let session = makeSession()
        defer { session.invalidateAndCancel() }

        let task = Task {
            try await LimitedHTTP.data(makeRequest("cancelled"), maxBytes: 1024, session: session)
        }
        await fulfillment(of: [started], timeout: 3)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("取消后应抛出 CancellationError")
        } catch is CancellationError {
            // 预期：URLError.cancelled 被映射为 CancellationError
        } catch {
            XCTFail("应映射为 CancellationError，实际为 \(error)")
        }
    }

    /// 非取消类网络错误原样透传，不被误判成取消或超限
    func testNetworkErrorPassesThrough() async {
        MockURLProtocol.install(.init(
            headers: [:],
            chunks: [],
            error: URLError(.notConnectedToInternet)
        ))

        let session = makeSession()
        defer { session.invalidateAndCancel() }

        do {
            _ = try await LimitedHTTP.data(makeRequest("network-error"), maxBytes: 1024, session: session)
            XCTFail("应抛出网络错误")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .notConnectedToInternet)
        } catch {
            XCTFail("应透传 URLError，实际为 \(error)")
        }
    }
}

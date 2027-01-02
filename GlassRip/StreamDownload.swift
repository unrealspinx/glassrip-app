import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Plays a prepared track from the computer while saving the same bytes to disk.
///
/// One sequential HTTP download (`GET /stream/<key>`) writes into `partURL`. AVPlayer reads the
/// track through an AVAssetResourceLoader delegate that answers each request from the bytes already
/// written and waits for the rest, so playback starts after the first few hundred kilobytes and
/// nothing is downloaded twice. A dropped connection resumes at once with a Range request. Only when
/// every byte has arrived, and the file on disk has the expected size, is it handed over to be saved.
///
/// Skipping ahead past what has arrived starts a second, ranged request at that point ("jump"), so
/// playback resumes without waiting for the main download to get there. Its bytes go into the same
/// file at their offset; the main download carries on, writes the same bytes again when it gets there,
/// and alone decides that the file is complete.
///
/// All state lives on one serial queue, which is also the URLSession and resource loader queue.
final class StreamDownload: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
    let key: String
    let partURL: URL
    /// Called on the main thread with (received, total) bytes.
    var onProgress: ((Int64, Int64) -> Void)?
    /// Called once on the main thread: the complete file, or why the transfer failed. Not called after cancel().
    var onFinish: ((Result<URL, Error>) -> Void)?

    private enum State { case idle, running, finished, failed, cancelled }

    private let remote: URL
    private let token: String
    private let etag: String?
    private let duration: Double?
    private let uti: String
    private let queue: DispatchQueue
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var writer: FileHandle?
    private var reader: FileHandle?
    private var state = State.idle
    private var received: Int64 = 0
    private var total: Int64
    private var pending: [AVAssetResourceLoadingRequest] = []
    private var attempts = 0
    private var checkedResponse = false
    private var errorBody: Data?
    private var failure: Error?
    private var lastReported: Int64 = 0
    private var jumpTask: URLSessionDataTask?
    private var jumpWriter: FileHandle?
    private var jumpStart: Int64 = 0      // bytes jumpStart..<jumpStart+jumpReceived are on disk too
    private var jumpReceived: Int64 = 0
    private var jumpChecked = false
    private var jumpPlanned = false
    private var nextBox: Int64 = 0        // where the next part of the MP4 file begins, until the audio is found
    private var audioStart: Int64?        // where the audio itself begins, after the index and artwork

    init(key: String, remote: URL, token: String, partURL: URL, expectedSize: Int64, etag: String?, contentType: String?,
         duration: Double? = nil) {
        self.key = key
        self.remote = remote
        self.token = token
        self.partURL = partURL
        self.total = expectedSize
        self.etag = etag
        self.duration = duration
        self.uti = contentType.flatMap { UTType(mimeType: $0)?.identifier } ?? UTType.mpeg4Audio.identifier
        self.queue = DispatchQueue(label: "glassrip.stream")
        super.init()
    }

    deinit {
        try? reader?.close()
        try? writer?.close()
        try? jumpWriter?.close()
    }

    /// Bytes received so far and the size of the whole track.
    var progress: (received: Int64, total: Int64) {
        queue.sync { (received, total) }
    }

    /// Whether enough audio has arrived to start playing: about 4 seconds, not counting the index and
    /// artwork in front of it, which can be larger than that. Lossless copies need more bytes for that than
    /// AAC. Without a length, a sixtieth of the file is about 4 seconds of a typical song.
    var canStart: Bool {
        queue.sync {
            var needed = total / 60
            if let duration, duration > 8 { needed = Int64(Double(total) * 4 / duration) }
            return received >= min(total, (audioStart ?? 128 * 1024) + max(64 * 1024, needed))
        }
    }

    /// A new asset for AVPlayer that reads through this download.
    func makeAsset() -> AVURLAsset {
        // A custom scheme makes AVFoundation ask this delegate for every byte instead of using HTTP itself.
        let asset = AVURLAsset(url: URL(string: "glassrip-stream://track/\(key)")!)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    func start() {
        queue.async { [self] in
            guard state == .idle else { return }
            do {
                guard FileManager.default.createFile(atPath: partURL.path(percentEncoded: false), contents: nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                writer = try FileHandle(forWritingTo: partURL)
                reader = try FileHandle(forReadingFrom: partURL)
                jumpWriter = try FileHandle(forWritingTo: partURL)
            } catch {
                return fail(error)
            }
            let operations = OperationQueue()
            operations.underlyingQueue = queue
            operations.maxConcurrentOperationCount = 1
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 8  // no data for 8 s: reconnect (the audio is ready before streaming starts)
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            session = URLSession(configuration: config, delegate: self, delegateQueue: operations)
            state = .running
            Diagnostics.log("stream \(key): start, \(total) bytes expected")
            request()
        }
    }

    /// Stops the transfer. The partial file is left for the caller to delete.
    func cancel() {
        queue.async { [self] in
            guard state == .idle || state == .running else { return }
            state = .cancelled
            failure = URLError(.cancelled)
            task?.cancel()
            session?.invalidateAndCancel()
            try? writer?.close()
            writer = nil
            finishPending(with: URLError(.cancelled))
            Diagnostics.log("stream \(key): cancelled at \(received) of \(total)")
        }
    }

    // MARK: Download

    private func request() {
        var request = URLRequest(url: remote)
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "X-GlassRip-Token") }
        if received > 0 {
            request.setValue("bytes=\(received)-", forHTTPHeaderField: "Range")
            if let etag { request.setValue(etag, forHTTPHeaderField: "If-Range") }
        }
        checkedResponse = false
        errorBody = nil
        task = session?.dataTask(with: request)
        task?.resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if dataTask === jumpTask { return receivedJump(data, from: dataTask) }
        guard state == .running, dataTask === task else { return }
        if !checkedResponse {
            checkedResponse = true
            let status = (dataTask.response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 {
                if received > 0 {  // the computer sent the whole file again instead of the rest
                    stopJump(keepingBytes: false)
                    try? writer?.truncate(atOffset: 0)
                    try? writer?.seek(toOffset: 0)
                    received = 0
                }
                let length = dataTask.response?.expectedContentLength ?? -1
                if length > 0 { total = length }
            } else if status != 206 {
                errorBody = Data()
            }
        }
        if errorBody != nil {
            errorBody?.append(data.prefix(8192))
            return
        }
        do {
            try writer?.write(contentsOf: data)
        } catch {
            task?.cancel()
            return fail(error)
        }
        received += Int64(data.count)
        attempts = 0
        findAudio()
        if jumpTask != nil, received >= jumpStart { stopJump(keepingBytes: true) }  // caught up with the jump
        serve()
        report()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if task === jumpTask {
            jumpTask = nil
            return
        }
        guard state == .running, task === self.task else { return }
        self.task = nil
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        if let body = errorBody {
            return fail(ServerClient.serverError(status: status, data: body))
        }
        if error == nil, !checkedResponse, status != 200, status != 206 {
            return fail(ServerClient.serverError(status: status, data: Data()))
        }
        if total > 0, received == total {
            return complete()
        }
        if total > 0, received > total {
            return fail(ServerError(message: "The computer sent more data than expected, so the track wasn't saved.",
                                    detail: "\(received) of \(total) bytes.", code: "too_long"))
        }
        attempts += 1
        guard attempts <= 5 else {
            return fail(error ?? ServerError(message: "The stream ended early, so the track wasn't saved.",
                                             detail: "Received \(received) of \(total) bytes.", code: "incomplete"))
        }
        let delay = attempts == 1 ? 0 : Double(1 << (attempts - 2))  // at once, then 1, 2, 4, 8 seconds
        Diagnostics.log("stream \(key): interrupted at \(received) of \(total) (\(error?.localizedDescription ?? "ended early")), retry \(attempts) in \(Int(delay)) s")
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.state == .running else { return }
            self.request()
        }
    }

    private func complete() {
        stopJump(keepingBytes: true)
        do {
            try writer?.synchronize()  // on disk before anyone calls it saved
            try writer?.close()
        } catch {
            return fail(error)
        }
        writer = nil
        let size = (try? FileManager.default.attributesOfItem(atPath: partURL.path(percentEncoded: false)))?[.size] as? Int64 ?? -1
        guard size == total else {
            return fail(ServerError(message: "The copy on this iPhone is incomplete, so it wasn't kept.",
                                    detail: "\(size) of \(total) bytes on disk.", code: "incomplete"))
        }
        state = .finished
        session?.finishTasksAndInvalidate()
        serve()
        Diagnostics.log("stream \(key): complete, \(total) bytes")
        let (url, bytes) = (partURL, total)
        DispatchQueue.main.async { [self] in
            onProgress?(bytes, bytes)
            onFinish?(.success(url))
            onFinish = nil
        }
    }

    private func fail(_ error: Error) {
        guard state == .idle || state == .running else { return }
        state = .failed
        failure = error
        task?.cancel()
        task = nil
        jumpTask?.cancel()
        jumpTask = nil
        session?.invalidateAndCancel()
        try? writer?.close()
        writer = nil
        finishPending(with: error)
        Diagnostics.log("stream \(key): failed at \(received) of \(total): \(error.localizedDescription)")
        DispatchQueue.main.async { [self] in
            onFinish?(.failure(error))
            onFinish = nil
        }
    }

    private func report() {
        guard received - lastReported >= (received < 1024 * 1024 ? 32 : 128) * 1024 else { return }  // closer together until it plays
        lastReported = received
        let (done, size) = (received, total)
        DispatchQueue.main.async { [self] in onProgress?(done, size) }
    }

    // MARK: AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        if state == .failed || state == .cancelled {
            loadingRequest.finishLoading(with: failure ?? URLError(.cancelled))
            return true
        }
        pending.append(loadingRequest)
        serve()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        pending.removeAll { $0 === loadingRequest }
    }

    /// Answers waiting requests with whatever bytes are on disk; requests past that point keep waiting.
    private func serve() {
        guard total > 0 else { return }
        pending.removeAll { request in
            if request.isCancelled || request.isFinished { return true }
            if let info = request.contentInformationRequest {
                info.contentType = uti
                info.contentLength = total
                info.isByteRangeAccessSupported = true
            }
            guard let dataRequest = request.dataRequest else {
                request.finishLoading()
                return true
            }
            let end = dataRequest.requestsAllDataToEndOfResource
                ? total
                : min(total, dataRequest.requestedOffset + Int64(dataRequest.requestedLength))
            while dataRequest.currentOffset < end {
                let offset = dataRequest.currentOffset
                let available = min(end, covered(from: offset))
                guard available > offset,
                      let chunk = read(at: offset, count: Int(min(available - offset, 512 * 1024))), !chunk.isEmpty else { break }
                dataRequest.respond(with: chunk)
            }
            if dataRequest.currentOffset >= end {
                request.finishLoading()
                return true
            }
            return false
        }
        planJump()  // outside removeAll, which must not see `pending` read while it changes it
    }

    /// Walks the MP4 file's parts (4 bytes size, 4 bytes name) until the one that holds the audio.
    private func findAudio() {
        while audioStart == nil, nextBox + 8 <= received, let header = read(at: nextBox, count: 8), header.count == 8 {
            let bytes = [UInt8](header)
            if bytes[4...] == [0x6D, 0x64, 0x61, 0x74] {  // "mdat"
                audioStart = nextBox
                return
            }
            let size = bytes[..<4].reduce(Int64(0)) { $0 << 8 | Int64($1) }
            guard size >= 8 else {  // not a layout this understands: canStart uses its default
                nextBox = Int64.max / 2
                return
            }
            nextBox += size
        }
    }

    /// The end of the bytes on disk that start at `offset`, or `offset` if none have arrived there yet.
    private func covered(from offset: Int64) -> Int64 {
        if offset < received { return received }
        if offset >= jumpStart, offset < jumpStart + jumpReceived { return jumpStart + jumpReceived }
        return offset
    }

    // MARK: Skipping ahead

    /// A waiting request far beyond the main download: after a moment, fetch from there separately.
    private func planJump() {
        guard state == .running, !jumpPlanned else { return }
        guard let wanted = waitingOffset(), wanted - received > 512 * 1024 else { return }
        jumpPlanned = true
        queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in  // a scrub drag settles first
            guard let self else { return }
            self.jumpPlanned = false
            guard self.state == .running, let offset = self.waitingOffset(), offset - self.received > 512 * 1024,
                  self.covered(from: offset) == offset else { return }
            self.startJump(at: offset)
        }
    }

    private func waitingOffset() -> Int64? {
        pending.lazy.compactMap { request -> Int64? in
            guard !request.isCancelled, !request.isFinished, let data = request.dataRequest else { return nil }
            return data.currentOffset
        }.first
    }

    private func startJump(at offset: Int64) {
        stopJump(keepingBytes: false)
        var request = URLRequest(url: remote)
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "X-GlassRip-Token") }
        request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-Range") }
        jumpStart = offset
        jumpReceived = 0
        jumpChecked = false
        jumpTask = session?.dataTask(with: request)
        jumpTask?.resume()
        Diagnostics.log("stream \(key): skip ahead to \(offset) while \(received) of \(total) have arrived")
    }

    private func receivedJump(_ data: Data, from task: URLSessionDataTask) {
        guard state == .running else { return }
        if !jumpChecked {
            jumpChecked = true
            guard (task.response as? HTTPURLResponse)?.statusCode == 206 else {  // only exactly the asked-for range
                return stopJump(keepingBytes: false)
            }
        }
        let offset = jumpStart + jumpReceived
        guard offset + Int64(data.count) <= total else { return stopJump(keepingBytes: true) }
        do {
            try jumpWriter?.seek(toOffset: UInt64(offset))
            try jumpWriter?.write(contentsOf: data)
        } catch {
            return stopJump(keepingBytes: true)
        }
        jumpReceived += Int64(data.count)
        serve()
    }

    /// Ends the jump request. Its bytes stay usable unless the file was restarted from the beginning.
    private func stopJump(keepingBytes: Bool) {
        jumpTask?.cancel()
        jumpTask = nil
        if !keepingBytes {
            jumpStart = 0
            jumpReceived = 0
        }
    }

    private func read(at offset: Int64, count: Int) -> Data? {
        guard let reader else { return nil }
        do {
            try reader.seek(toOffset: UInt64(offset))
            return try reader.read(upToCount: count)
        } catch {
            return nil
        }
    }

    private func finishPending(with error: Error) {
        for request in pending where !request.isFinished && !request.isCancelled {
            request.finishLoading(with: error)
        }
        pending.removeAll()
    }
}

/// Optional event log for checking streaming behaviour (Caches/diagnostics.log). Off unless the
/// `diagnostics` setting is on, as the screenshot workflow does; it never records the token.
enum Diagnostics {
    static let isEnabled = UserDefaults.standard.bool(forKey: "diagnostics")
    private static let queue = DispatchQueue(label: "glassrip.diagnostics")

    static var fileURL: URL { URL.cachesDirectory.appending(path: "diagnostics.log") }

    static func log(_ message: String) {
        guard isEnabled else { return }
        let line = String(format: "%.3f ", Date().timeIntervalSince1970) + message + "\n"
        queue.async {
            let url = fileURL
            let data = Data(line.utf8)
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            } else {
                try? data.write(to: url)
            }
        }
    }
}

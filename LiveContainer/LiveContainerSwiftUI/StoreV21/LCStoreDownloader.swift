//
//  LCStoreDownloader.swift
//  LiveContainer V21 — IPA 下载（带进度、可取消）
//
//  只负责把 IPA 下到临时目录并回报进度；下完之后干什么（安装到容器 /
//  保存到本地 / 以后 p12）由详情页按 LCStoreDownloadAction 分发。
//  注意：上游已有下载逻辑（AppList 那边）。合并时如果主号想复用上游下载器，
//  把这个类换成适配器即可，详情页只依赖 progress/state/download(...) 接口。
//

import Foundation
import Combine

@MainActor
final class LCStoreDownloader: NSObject, ObservableObject {

    enum State: Equatable {
        case idle
        case downloading
        case finished(URL)
        case failed(String)
        case cancelled
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var progress: Double = 0   // 0...1，未知总长时保持 0
    // V88: 源下载进度条——已下载/总大小/当前文件名，界面就地显示。
    // 服务器不给总长时用源里标的大小兜底算百分比；都没有就只显示已下载量。
    @Published private(set) var bytesWritten: Int64 = 0
    @Published private(set) var totalBytesExpected: Int64 = -1  // -1 = 未知
    @Published private(set) var currentFileName: String = ""
    private var expectedBytesHint: Int64?

    private var task: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<URL, Error>?
    private var destinationFileName: String = "app.ipa"

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    var isDownloading: Bool { state == .downloading }

    /// 下载到临时目录，返回文件 URL。调用方用完负责清理/移动。
    func download(from url: URL, fileName: String,
                  expectedBytes: Int64? = nil) async throws -> URL {
        guard !isDownloading else {
            throw LCStoreError.downloadFailed(
                LCStoreL10n("lc.store.error.alreadyDownloading", "已有下载进行中"))
        }
        state = .downloading
        progress = 0
        bytesWritten = 0
        expectedBytesHint = (expectedBytes ?? 0) > 0 ? expectedBytes : nil
        totalBytesExpected = expectedBytesHint ?? -1
        currentFileName = fileName
        destinationFileName = fileName

        var request = URLRequest(url: url)
        request.setValue("LiveContainer-V21Store", forHTTPHeaderField: "User-Agent")

        return try await withCheckedThrowingContinuation { cont in
            continuation = cont
            let task = session.downloadTask(with: request)
            self.task = task
            task.resume()
        }
    }

    func cancel() {
        task?.cancel()
        // didCompleteWithError 会以 NSURLErrorCancelled 回来并收尾 continuation
    }

    func reset() {
        guard !isDownloading else { return }
        state = .idle
        progress = 0
        bytesWritten = 0
        totalBytesExpected = -1
        currentFileName = ""
        expectedBytesHint = nil
    }

    // MARK: - 收尾（统一在 MainActor 上）

    private func finish(with result: Result<URL, Error>) {
        let cont = continuation
        continuation = nil
        task = nil
        switch result {
        case .success(let url):
            progress = 1
            if totalBytesExpected > 0 { bytesWritten = totalBytesExpected }
            state = .finished(url)
            cont?.resume(returning: url)
        case .failure(let error):
            if (error as NSError).code == NSURLErrorCancelled {
                state = .cancelled
            } else {
                state = .failed(error.localizedDescription)
            }
            cont?.resume(throwing: error)
        }
    }
}

extension LCStoreDownloader: URLSessionDownloadDelegate {

    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        // V88: 不管服务器给不给总长都回报已下载量；总长优先服务器的，
        // 没有就用源里标的大小兜底。节流：涨 128KB 才刷一次界面。
        Task { @MainActor in
            guard self.isDownloading else { return }
            let total = totalBytesExpectedToWrite > 0
                ? totalBytesExpectedToWrite
                : (self.expectedBytesHint ?? -1)
            if totalBytesWritten - self.bytesWritten < 128 * 1024,
               total == self.totalBytesExpected,
               total <= 0 || totalBytesWritten < total {
                return
            }
            self.bytesWritten = totalBytesWritten
            self.totalBytesExpected = total
            if total > 0 {
                self.progress = min(max(Double(totalBytesWritten)
                                        / Double(total), 0), 1)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // location 在回调返回后会被系统删掉，必须在这里同步搬走。
        // 先搬到一个不依赖 MainActor 状态的临时名，再回主线程改成目标文件名。
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("LCStoreV21-\(UUID().uuidString).ipa")
        do {
            if let http = downloadTask.response as? HTTPURLResponse,
               !(200...299).contains(http.statusCode) {
                throw LCStoreError.httpStatus(http.statusCode, "")
            }
            try FileManager.default.moveItem(at: location, to: staging)
        } catch {
            Task { @MainActor in self.finish(with: .failure(error)) }
            return
        }
        Task { @MainActor in
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent(self.destinationFileName)
            do {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: staging, to: dest)
                self.finish(with: .success(dest))
            } catch {
                self.finish(with: .failure(error))
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession,
                                task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        guard let error else { return } // 成功路径已在 didFinishDownloadingTo 收尾
        Task { @MainActor in
            // 若已成功收尾（continuation 为 nil），不要二次 resume
            guard self.continuation != nil else { return }
            self.finish(with: .failure(error))
        }
    }
}

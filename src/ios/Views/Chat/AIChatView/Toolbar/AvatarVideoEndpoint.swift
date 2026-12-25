//
//  AvatarVideoEndpoint.swift
//  Minis - chat page (AIChatView)
//
//  [T-avatar-video-endpoint] 头像视频（动态形象）的端点。
//
//  Minis 没有内置视频请求（`video_output` 只是模态位），所以本文件按 nanoMuse 的
//  开源实现直接走 DashScope（阿里云百炼 Model Studio）异步视频协议：
//
//    GET  {host}/api/v1/uploads?action=getPolicy&model=…   → OSS 临时上传签名
//    POST {upload_host}（multipart，key=upload_dir/first-frame.png）→ oss://key
//    POST {host}/api/v1/services/aigc/video-generation/video-synthesis
//         headers: Authorization Bearer, X-DashScope-Async: enable,
//                  X-DashScope-OssResourceResolve: enable（带 oss:// 输入时）
//         body:    { model, input{img_url|media[], prompt}, parameters{resolution,duration,watermark} }
//    GET  {host}/api/v1/tasks/{task_id}（每 10s，最多 12 分钟）→ SUCCEEDED → output.video_url
//    GET  video_url → MP4 bytes
//
//  端点发现：agent loop 里第一个 `video_output` 模型（`AvatarVideoEndpoint.current`），
//  其 provider 实例的 customBaseURL 必须在 aliyuncs.com / dashscope 上、API key 在
//  Keychain 里；否则抛 unsupported/noKey（上层静默忽略，等于不生成视频）。
//

import Foundation
import UIKit

@MainActor
enum AvatarVideoEndpoint {
    struct Endpoint: Equatable {
        /// ModelEntry.id（compositeKey = providerInstanceId/modelId）
        let entryId: String
        let modelId: String
        let providerLabel: String?
    }

    enum Failure: LocalizedError {
        case notConfigured
        case noKey
        case unsupportedProvider(String)
        case badURL
        case http(String, Int)
        case api(String)
        case timeout

        var errorDescription: String? {
            switch self {
            case .notConfigured:
                return AppLocalized("No video model in Agent Loop")
            case .noKey:
                return AppLocalized("The provider's key is not available")
            case .unsupportedProvider(let host):
                return "Video endpoint for '\(host)' is not supported (needs DashScope)"
            case .badURL:
                return AppLocalized("The provider's address is not valid.")
            case .http(let msg, let code):
                return msg.isEmpty ? "HTTP \(code)" : "\(msg) (HTTP \(code))"
            case .api(let msg):
                return msg
            case .timeout:
                return AppLocalized("The video took too long")
            }
        }
    }

    /// agent loop 里第一个 video_output 模型；没有就返回 nil（= 不生成视频）。
    static var current: Endpoint? {
        let store = ProviderConfigStore.shared
        guard let entry = store.resolvedAgentLoopEntries.first(where: {
            $0.model.capabilities.supportedModalities.contains(.videoOutput)
        }) else { return nil }
        return Endpoint(entryId: entry.id,
                        modelId: entry.model.id,
                        providerLabel: store.instance(for: entry.providerInstanceId)?.label)
    }

    static var isConfigured: Bool { current != nil }

    // MARK: - 协议参数（nanoMuse 的纯函数照搬）

    private static let pollSeconds: Double = 10
    private static let maxWaitSeconds: Double = 12 * 60

    static func speaksDashScope(_ base: String) -> Bool {
        let b = base.lowercased()
        return b.contains("aliyuncs.com") || b.contains("dashscope")
    }

    /// base URL → host 根（去 /compatible-mode、/api/v1、末尾 /、/v1）。
    static func host(of base: String) -> String {
        var h = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = h.range(of: "/compatible-mode") { h = String(h[..<r.lowerBound]) }
        if let r = h.range(of: "/api/v1") { h = String(h[..<r.lowerBound]) }
        while h.hasSuffix("/") { h.removeLast() }
        if h.hasSuffix("/v1") { h.removeLast(3) }
        while h.hasSuffix("/") { h.removeLast() }
        return h
    }

    private static func isWan(_ model: String) -> Bool { model.lowercased().hasPrefix("wan") }
    private static func isWan27(_ model: String) -> Bool { model.lowercased().hasPrefix("wan2.7") }

    /// 生成模型的同族「图生视频」兄弟（wan2.6-i2v 等）。
    static func modelForImage(_ model: String) -> String {
        if !isWan(model) { return model }
        if isWan27(model) {
            return model.lowercased().contains("i2v") ? model : "wan2.7-i2v"
        }
        if model.lowercased().contains("t2v") {
            return model.replacingOccurrences(of: "t2v", with: "i2v")
        }
        return model
    }

    static func resolution(_ model: String) -> String {
        model.hasPrefix("wan2.2") ? "480P" : "720P"
    }

    static func duration(_ model: String, seconds: Int) -> Int? {
        if model.hasPrefix("wan2.2") { return nil }
        if model.hasPrefix("wan2.5") { return seconds <= 7 ? 5 : 10 }
        if isWan(model) { return min(max(seconds, 2), 15) }
        return min(max(seconds, 4), 15)
    }

    static func imageToVideoBody(model: String, ossURL: String, prompt: String, seconds: Int) -> [String: Any] {
        var input: [String: Any] = ["prompt": prompt]
        var parameters: [String: Any] = ["watermark": false]
        if isWan27(model) {
            input["media"] = [["type": "first_frame", "url": ossURL]]
            parameters["resolution"] = "720P"
        } else if isWan(model) {
            input["img_url"] = ossURL
            parameters["resolution"] = resolution(model)
        } else {
            input["media"] = [["type": "first_frame", "url": ossURL]]
            parameters["resolution"] = "768P"
        }
        if let d = duration(model, seconds: seconds) { parameters["duration"] = d }
        return ["model": model, "input": input, "parameters": parameters]
    }

    // MARK: - 图 → 视频

    /// 首帧 + 动作 prompt → MP4 字节。DashScope 异步任务：上传 → 建任务 → 轮询 → 下载。
    static func imageToVideo(endpoint: Endpoint,
                             firstFrame: Data,
                             prompt: String,
                             seconds: Int) async throws -> Data {
        let store = ProviderConfigStore.shared
        guard let entry = store.resolvedAgentLoopEntries.first(where: { $0.id == endpoint.entryId }) else {
            throw Failure.notConfigured
        }
        guard let inst = store.instance(for: entry.providerInstanceId),
              let base = inst.customBaseURL, !base.isEmpty else {
            throw Failure.unsupportedProvider("default (no custom base URL)")
        }
        guard speaksDashScope(base) else {
            throw Failure.unsupportedProvider(host(of: base))
        }
        guard let key = ProviderKeychainHelper.loadAPIKey(instanceId: entry.providerInstanceId),
              !key.isEmpty else { throw Failure.noKey }

        let host = Self.host(of: base)
        let model = modelForImage(entry.model.id)
        let ossURL = try await uploadTemp(host: host, key: key, model: model,
                                          bytes: firstFrame, name: "first-frame.png")
        let taskId = try await createTask(host: host, key: key,
                                          body: imageToVideoBody(model: model, ossURL: ossURL,
                                                                 prompt: prompt, seconds: seconds))
        let videoURL = try await poll(host: host, key: key, taskId: taskId)
        return try await download(videoURL)
    }

    // MARK: - HTTP

    private static func request(_ method: String, _ url: URL, key: String?) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 120
        if let key { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        return req
    }

    private static func send(_ req: URLRequest) async throws -> (Data, Int) {
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private static func apiMessage(_ data: Data) -> String {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return "" }
        var msg = json["message"] as? String ?? ""
        if msg.isEmpty { msg = (json["error"] as? [String: Any])?["message"] as? String ?? "" }
        return msg
    }

    /// 临时存储：getPolicy → OSS 直传 → oss://key。
    private static func uploadTemp(host: String, key: String, model: String,
                                   bytes: Data, name: String) async throws -> String {
        let mq = model.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? model
        guard let policyURL = URL(string: host + "/api/v1/uploads?action=getPolicy&model=" + mq) else {
            throw Failure.badURL
        }
        let (policyData, policyStatus) = try await send(request("GET", policyURL, key: key))
        guard (200..<300).contains(policyStatus) else {
            throw Failure.http(apiMessage(policyData), policyStatus)
        }
        guard let json = (try? JSONSerialization.jsonObject(with: policyData)) as? [String: Any],
              let p = json["data"] as? [String: Any],
              let uploadDir = p["upload_dir"] as? String,
              let uploadHost = p["upload_host"] as? String,
              let accessKey = p["oss_access_key_id"] as? String,
              let signature = p["signature"] as? String,
              let policyText = p["policy"] as? String,
              let formURL = URL(string: uploadHost) else {
            throw Failure.api(AppLocalized("The provider's reply could not be read."))
        }
        let objectKey = uploadDir + "/" + name
        let boundary = "minis-" + UUID().uuidString
        var form = Data()
        func field(_ name: String, _ value: String) {
            form.append(Data("--\(boundary)\r\n".utf8))
            form.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            form.append(Data(value.utf8))
            form.append(Data("\r\n".utf8))
        }
        field("OSSAccessKeyId", accessKey)
        field("Signature", signature)
        field("policy", policyText)
        field("x-oss-object-acl", p["x_oss_object_acl"] as? String ?? "private")
        field("x-oss-forbid-overwrite", p["x_oss_forbid_overwrite"] as? String ?? "true")
        field("key", objectKey)
        form.append(Data("--\(boundary)\r\n".utf8))
        form.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(name)\"\r\n".utf8))
        form.append(Data("Content-Type: image/png\r\n\r\n".utf8))
        form.append(bytes)
        form.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var upload = request("POST", formURL, key: nil)
        upload.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        upload.httpBody = form
        let (data, status) = try await send(upload)
        guard (200..<300).contains(status) else {
            throw Failure.http(apiMessage(data), status)
        }
        return "oss://" + objectKey
    }

    private static func createTask(host: String, key: String, body: [String: Any]) async throws -> String {
        guard let url = URL(string: host + "/api/v1/services/aigc/video-generation/video-synthesis") else {
            throw Failure.badURL
        }
        var req = request("POST", url, key: key)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("enable", forHTTPHeaderField: "X-DashScope-Async")
        req.setValue("enable", forHTTPHeaderField: "X-DashScope-OssResourceResolve")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, status) = try await send(req)
        guard (200..<300).contains(status) else {
            throw Failure.http(apiMessage(data), status)
        }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Failure.api(AppLocalized("The provider's reply could not be read."))
        }
        if let taskId = (json["output"] as? [String: Any])?["task_id"] as? String, !taskId.isEmpty {
            return taskId
        }
        let message = json["message"] as? String ?? ""
        throw Failure.api(message.isEmpty ? AppLocalized("The provider did not start the video task.") : message)
    }

    private static func poll(host: String, key: String, taskId: String) async throws -> String {
        guard let url = URL(string: host + "/api/v1/tasks/" + taskId) else { throw Failure.badURL }
        let started = Date()
        while true {
            try await Task.sleep(nanoseconds: UInt64(pollSeconds * 1_000_000_000))
            try Task.checkCancellation()
            let (data, status) = try await send(request("GET", url, key: key))
            guard (200..<300).contains(status) else {
                throw Failure.http(apiMessage(data), status)
            }
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw Failure.api(AppLocalized("The provider's reply could not be read."))
            }
            let out = json["output"] as? [String: Any] ?? [:]
            let state = out["task_status"] as? String ?? ""
            switch state {
            case "SUCCEEDED":
                if let videoURL = out["video_url"] as? String, !videoURL.isEmpty { return videoURL }
                throw Failure.api(AppLocalized("The provider sent no video."))
            case "FAILED", "CANCELED", "UNKNOWN":
                let msg = out["message"] as? String ?? ""
                let code = out["code"] as? String ?? ""
                throw Failure.api(msg.isEmpty ? (code.isEmpty ? "video task \(state)" : code) : msg)
            default:
                break
            }
            if Date().timeIntervalSince(started) > maxWaitSeconds { throw Failure.timeout }
        }
    }

    private static func download(_ urlString: String) async throws -> Data {
        guard let url = URL(string: urlString) else {
            throw Failure.api(AppLocalized("The provider sent no video."))
        }
        let (data, status) = try await send(request("GET", url, key: nil))
        guard (200..<300).contains(status) else {
            throw Failure.http("", status)
        }
        guard !data.isEmpty else {
            throw Failure.api(AppLocalized("The provider sent no video."))
        }
        return data
    }
}

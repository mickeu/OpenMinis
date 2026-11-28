//
//  WopanClient.swift
//  联通云盘（沃盘）Swift 客户端 —— 供 0点输入法 个人数据云同步后端接入
//
//  协议来源：github.com/xhofe/wopan-sdk-go（AList 同款驱动），2026-10-24 整理为 Swift 实现
//  用途：登录 / 建目录 / 列表 / 上传下载 JSON（用户词 lexicon.json、常用语 frequent.json、自定义符号 custom_symbols.json）
//
//  依赖：Foundation + CommonCrypto（Xcode 工程可直接 import，无需第三方库）
//  要求：iOS 13+ / macOS 10.15+（async/await）
//
//  安全注意：ClientID/ClientSecret 为联通云盘 Web 接口公开常量（开源 SDK 同款）。
//  生产分发时建议走后端代理签名，避免将常量硬编码进分发给用户的二进制。
//  token 务必只存 Keychain；JSON 可再套一层用户口令派生 key 的自加密。

import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#endif

// MARK: - 常量

public enum WopanConstant {
    public static let clientID = "1001000021"
    public static let clientSecret = "XFmi9GS2hzk98jGX"
    public static let appID = "10000001"
    public static let baseURL = "https://panservice.mail.wo.cn"
    public static let zoneURL = "https://tjupload.pan.wo.cn"
    public static let defaultUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36"

    /// AES-CBC 固定 iv（16 字节）
    public static let iv = Data("wNSOYIB1k1DjY5lA".utf8)

    /// 空间类型
    public static let spacePersonal = "0"
    public static let spaceFamily = "1"
    public static let spacePrivate = "4"
}

// MARK: - 通道

public enum WopanChannel: String {
    case apiUser = "api-user"
    case woHome = "wohome"
    case woCloud = "wocloud"
}

// MARK: - 错误

public enum WopanError: LocalizedError {
    case invalidAccessToken
    case cryptoError
    case invalidBase64
    case httpStatus(Int)
    case serverStatus(String, String)   // STATUS, MSG
    case rspCode(String, String)       // RSP_CODE, RSP_DESC
    case invalidResponse
    case network(Error)

    public var errorDescription: String? {
        switch self {
        case .invalidAccessToken: return "access token 无效（<16 字符）"
        case .cryptoError: return "加解密失败"
        case .invalidBase64: return "base64 数据无效"
        case .httpStatus(let c): return "HTTP 状态码 \(c)"
        case .serverStatus(let s, let m): return "服务异常 \(s): \(m)"
        case .rspCode(let c, let d): return "业务错误 \(c): \(d)"
        case .invalidResponse: return "响应格式无效"
        case .network(let e): return "网络错误: \(e.localizedDescription)"
        }
    }
}

// MARK: - 加密工具（MD5 + AES-128-CBC/PKCS7）

public enum WopanCrypto {

    /// MD5 hex（sign 签名用）
    public static func md5Hex(_ string: String) -> String {
        let data = Data(string.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        _ = data.withUnsafeBytes { buf in
            CC_MD5(buf.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// AES-CBC 加密（key 支持 16/24/32 字节）
    public static func aesEncrypt(_ data: Data, key: Data, iv: Data = WopanConstant.iv) -> Data? {
        let keyLength = key.count
        guard keyLength == kCCKeySizeAES128 || keyLength == kCCKeySizeAES192 || keyLength == kCCKeySizeAES256 else {
            return nil
        }
        var out = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var outLen = 0
        let status = key.withUnsafeBytes { keyBuf in
            iv.withUnsafeBytes { ivBuf in
                data.withUnsafeBytes { dataBuf in
                    CCCrypt(CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress, keyLength,
                            ivBuf.baseAddress,
                            dataBuf.baseAddress, data.count,
                            &out, out.count, &outLen)
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return Data(out.prefix(outLen))
    }

    /// AES-CBC 解密
    public static func aesDecrypt(_ data: Data, key: Data, iv: Data = WopanConstant.iv) -> Data? {
        let keyLength = key.count
        guard keyLength == kCCKeySizeAES128 || keyLength == kCCKeySizeAES192 || keyLength == kCCKeySizeAES256 else {
            return nil
        }
        var out = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var outLen = 0
        let status = key.withUnsafeBytes { keyBuf in
            iv.withUnsafeBytes { ivBuf in
                data.withUnsafeBytes { dataBuf in
                    CCCrypt(CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress, keyLength,
                            ivBuf.baseAddress,
                            dataBuf.baseAddress, data.count,
                            &out, out.count, &outLen)
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return Data(out.prefix(outLen))
    }

    /// 通道加密：api-user 用 ClientSecret 作 key；wohome 用 accessToken 前 16 字节
    public static func encrypt(_ content: String, channel: WopanChannel, accessToken: String?) throws -> String {
        let key = try channelKey(channel, accessToken: accessToken)
        guard let encrypted = aesEncrypt(Data(content.utf8), key: key) else {
            throw WopanError.cryptoError
        }
        return encrypted.base64EncodedString()
    }

    /// 通道解密
    public static func decrypt(_ content: String, channel: WopanChannel, accessToken: String?) throws -> String {
        guard let bs = Data(base64Encoded: content) else {
            throw WopanError.invalidBase64
        }
        let key = try channelKey(channel, accessToken: accessToken)
        guard let decrypted = aesDecrypt(bs, key: key) else {
            throw WopanError.cryptoError
        }
        return String(decoding: decrypted, as: UTF8.self)
    }

    private static func channelKey(_ channel: WopanChannel, accessToken: String?) throws -> Data {
        switch channel {
        case .apiUser:
            return Data(WopanConstant.clientSecret.utf8)
        case .woHome, .woCloud:
            guard let token = accessToken, token.utf8.count >= 16 else {
                throw WopanError.invalidAccessToken
            }
            return Data(token.prefix(16).utf8)
        }
    }
}

// MARK: - 数据模型

public struct WopanFile: Codable {
    public var familyId: Int?
    public var fid: String?
    public var creator: String?
    public var size: Int64?
    public var createTime: String?
    public var name: String?
    public var shootingTime: String?
    public var id: String?
    public var type: Int?
    public var thumbUrl: String?
    public var fileType: String?

    public init(fid: String? = nil, id: String? = nil, name: String? = nil, size: Int64? = nil, type: Int? = nil) {
        self.fid = fid
        self.id = id
        self.name = name
        self.size = size
        self.type = type
    }
}

public struct WopanToken {
    public var accessToken: String
    public var refreshToken: String
    public var expiresIn: Int
}

// MARK: - 客户端

public final class WopanClient {

    public private(set) var accessToken: String?
    public private(set) var refreshToken: String?
    public var onTokenRefreshed: ((_ accessToken: String, _ refreshToken: String) -> Void)?

    private let session: URLSession
    private let ua: String

    public init(accessToken: String? = nil,
                refreshToken: String? = nil,
                session: URLSession = .shared,
                userAgent: String = WopanConstant.defaultUA) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.session = session
        self.ua = userAgent
    }

    // MARK: - 响应模型（私有）

    private struct TokenResponse: Codable {
        let access_token: String?
        let refresh_token: String?
        let expires_in: Int?
    }
    private struct LoginCheckResponse: Codable {
        let needSmsCode: String?
    }
    private struct AppUserResponse: Codable {
        let userId: String?
        let userName: String?
        let headUrl: String?
    }
    private struct ZoneInfoResponse: Codable {
        let url: String?
    }
    private struct FileListResponse: Codable {
        let files: [WopanFile]?
    }
    private struct DownloadItemResponse: Codable {
        let fid: String?
        let downloadUrl: String?
    }
    private struct CreateDirResponse: Codable {
        let id: String?
    }
    /// 空响应体（void 操作）
    private struct VoidValue: Codable {}

    // MARK: - 核心请求

    /// 统一 POST dispatcher 请求
    /// - 请求体：header(sign...) + body(param=AES加密, 附加字段)
    /// - 响应：DATA 为字符串则解密后 JSONDecoder 解码 T；为对象则直接解码 T
    private func request<T: Decodable>(channel: WopanChannel,
                                       key: String,
                                       param: [String: Any]?,
                                       other: [String: Any] = ["secret": true],
                                       respType: T.Type) async throws -> T {

        // 1. header 与 sign
        let resTime = Int(Date().timeIntervalSince1970 * 1000)
        let reqSeq = Int.random(in: 100000...108998)
        let version = ""
        let sign = WopanCrypto.md5Hex("\(key)\(resTime)\(reqSeq)\(channel.rawValue)\(version)")

        let header: [String: Any] = [
            "key": key,
            "resTime": resTime,
            "reqSeq": reqSeq,
            "channel": channel.rawValue,
            "sign": sign,
            "version": version
        ]

        // 2. body
        var body = other
        if let param = param {
            let encrypted = try WopanCrypto.encrypt(
                Self.jsonString(from: param),
                channel: channel,
                accessToken: accessToken
            )
            body["param"] = encrypted
        }
        let payload: [String: Any] = ["header": header, "body": body]

        // 3. 发送
        let url = URL(string: "\(WopanConstant.baseURL)/\(channel.rawValue)/dispatcher")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://pan.wo.cn", forHTTPHeaderField: "Origin")
        req.setValue("https://pan.wo.cn/", forHTTPHeaderField: "Referer")
        if let token = accessToken {
            req.setValue(token, forHTTPHeaderField: "Accesstoken")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data: Data
        let httpStatus: Int
        do {
            let (d, r) = try await session.data(for: req)
            data = d
            guard let h = r as? HTTPURLResponse else { throw WopanError.invalidResponse }
            httpStatus = h.statusCode
        } catch let err as WopanError {
            throw err
        } catch {
            throw WopanError.network(error)
        }

        // 4. 状态码
        guard httpStatus == 200 else { throw WopanError.httpStatus(httpStatus) }

        // 5. 解析
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WopanError.invalidResponse
        }
        let status = json["STATUS"] as? String ?? ""
        let msg = json["MSG"] as? String ?? ""
        guard status == "200" else { throw WopanError.serverStatus(status, msg) }
        guard let rsp = json["RSP"] as? [String: Any],
              let rspCode = rsp["RSP_CODE"] as? String, rspCode == "0000" else {
            let code = (json["RSP"] as? [String: Any])?["RSP_CODE"] as? String ?? ""
            let desc = (json["RSP"] as? [String: Any])?["RSP_DESC"] as? String ?? ""
            throw WopanError.rspCode(code, desc)
        }

        // 6. DATA
        guard let rawData = rsp["DATA"], !(rawData is NSNull) else {
            if T.self == VoidValue.self { return VoidValue() as! T }
            throw WopanError.invalidResponse
        }

        var decodedData: Data
        if let str = rawData as? String {
            // 字符串型 DATA：解密
            guard !str.isEmpty, str != "null" else {
                if T.self == VoidValue.self { return VoidValue() as! T }
                throw WopanError.invalidResponse
            }
            let decrypted = try WopanCrypto.decrypt(str, channel: channel, accessToken: accessToken)
            decodedData = Data(decrypted.utf8)
        } else {
            // 对象/数组型 DATA：直接编码后解码
            decodedData = try JSONSerialization.data(withJSONObject: rawData)
        }
        return try JSONDecoder().decode(T.self, from: decodedData)
    }

    // MARK: - 登录（api-user）

    /// 第一步：手机号+密码登录，返回是否需要短信验证码（"1" 需要）
    public func pcWebLogin(phone: String, password: String) async throws -> Bool {
        let param: [String: Any] = [
            "phone": phone,
            "password": password,
            "uuid": "",
            "verifyCode": "",
            "clientSecret": WopanConstant.clientSecret
        ]
        let resp: LoginCheckResponse = try await request(
            channel: .apiUser,
            key: "PcWebLogin",
            param: param,
            other: ["clientId": WopanConstant.clientID, "secret": true],
            respType: LoginCheckResponse.self
        )
        return resp.needSmsCode == "1"
    }

    /// 第二步：短信验证码登录，返回 token 并保存
    public func login(phone: String, password: String, messageCode: String) async throws -> WopanToken {
        let param: [String: Any] = [
            "phone": phone,
            "password": password,
            "messageCode": messageCode,
            "verifyCode": "",
            "uuid": "",
            "clientSecret": WopanConstant.clientSecret
        ]
        let resp: TokenResponse = try await request(
            channel: .apiUser,
            key: "PcLoginVerifyCode",
            param: param,
            other: ["clientId": WopanConstant.clientID, "secret": true],
            respType: TokenResponse.self
        )
        guard let access = resp.access_token, let refresh = resp.refresh_token else {
            throw WopanError.invalidResponse
        }
        self.accessToken = access
        self.refreshToken = refresh
        return WopanToken(accessToken: access, refreshToken: refresh, expiresIn: resp.expires_in ?? 0)
    }

    /// 刷新 token
    @discardableResult
    public func refreshToken() async throws -> WopanToken {
        guard let refresh = refreshToken else { throw WopanError.invalidAccessToken }
        let param: [String: Any] = [
            "refreshToken": refresh,
            "clientSecret": WopanConstant.clientSecret
        ]
        let resp: TokenResponse = try await request(
            channel: .apiUser,
            key: "AppRefreshToken",
            param: param,
            other: ["clientId": WopanConstant.clientID, "secret": true],
            respType: TokenResponse.self
        )
        guard let access = resp.access_token, let newRefresh = resp.refresh_token else {
            throw WopanError.invalidResponse
        }
        self.accessToken = access
        self.refreshToken = newRefresh
        onTokenRefreshed?(access, newRefresh)
        return WopanToken(accessToken: access, refreshToken: newRefresh, expiresIn: resp.expires_in ?? 0)
    }

    /// 当前用户信息（userId 即手机号）
    public func appQueryUser() async throws -> (userId: String, userName: String) {
        guard let token = accessToken else { throw WopanError.invalidAccessToken }
        let param: [String: Any] = ["accessToken": token]
        let resp: AppUserResponse = try await request(
            channel: .apiUser,
            key: "AppQueryUser",
            param: param,
            other: ["clientId": WopanConstant.clientID, "secret": true],
            respType: AppUserResponse.self
        )
        return (resp.userId ?? "", resp.userName ?? "")
    }

    // MARK: - Zone

    /// 获取上传 Zone 地址（响应为加密串）
    public func getZoneURL() async throws -> String {
        let param: [String: Any] = ["appId": WopanConstant.appID]
        let resp: ZoneInfoResponse = try await request(
            channel: .woHome,
            key: "GetZoneInfo",
            param: param,
            other: ["key": true],
            respType: ZoneInfoResponse.self
        )
        return resp.url ?? WopanConstant.zoneURL
    }

    // MARK: - 文件操作（wohome）

    /// 列出目录下文件
    public func queryAllFiles(parentDirectoryId: String,
                              pageNum: Int = 1,
                              pageSize: Int = 100,
                              sortRule: Int = 6,
                              spaceType: String = WopanConstant.spacePersonal) async throws -> [WopanFile] {
        let param: [String: Any] = [
            "spaceType": spaceType,
            "parentDirectoryId": parentDirectoryId,
            "pageNum": pageNum,
            "pageSize": pageSize,
            "sortRule": sortRule,
            "clientId": WopanConstant.clientID
        ]
        let resp: FileListResponse = try await request(
            channel: .woHome,
            key: "QueryAllFiles",
            param: param,
            other: ["secret": true],
            respType: FileListResponse.self
        )
        return resp.files ?? []
    }

    /// 建目录，返回目录 id
    public func createDirectory(name: String,
                                parentDirectoryId: String,
                                spaceType: String = WopanConstant.spacePersonal) async throws -> String {
        let param: [String: Any] = [
            "spaceType": spaceType,
            "familyId": "",
            "parentDirectoryId": parentDirectoryId,
            "directoryName": name,
            "clientId": WopanConstant.clientID
        ]
        let resp: CreateDirResponse = try await request(
            channel: .woHome,
            key: "CreateDirectory",
            param: param,
            other: ["secret": true],
            respType: CreateDirResponse.self
        )
        guard let id = resp.id else { throw WopanError.invalidResponse }
        return id
    }

    /// 获取下载 URL（fid -> url）
    public func getDownloadUrls(fids: [String],
                                spaceType: String = WopanConstant.spacePersonal) async throws -> [String: String] {
        let param: [String: Any] = [
            "fidList": fids,
            "clientId": WopanConstant.clientID,
            "spaceType": spaceType
        ]
        let list: [DownloadItemResponse] = try await request(
            channel: .woHome,
            key: "GetDownloadUrl",
            param: param,
            other: ["secret": true],
            respType: [DownloadItemResponse].self
        )
        var map: [String: String] = [:]
        for item in list {
            if let f = item.fid, let u = item.downloadUrl { map[f] = u }
        }
        return map
    }

    /// 删除文件/目录
    public func delete(fids: [String] = [], dirIds: [String] = [],
                       spaceType: String = WopanConstant.spacePersonal) async throws {
        let param: [String: Any] = [
            "spaceType": spaceType,
            "vipLevel": "0",
            "dirList": dirIds,
            "fileList": fids,
            "clientId": WopanConstant.clientID
        ]
        _ = try await request(channel: .woHome,
                             key: "DeleteFile",
                             param: param,
                             other: ["secret": true],
                             respType: VoidValue.self)
    }

    /// 重命名（type: 1=文件, 0=目录）
    public func rename(id: String, name: String, type: Int,
                       spaceType: String = WopanConstant.spacePersonal) async throws {
        let param: [String: Any] = [
            "spaceType": spaceType,
            "type": type,
            "fileType": type == 0 ? "0" : "5",
            "id": id,
            "name": name,
            "clientId": WopanConstant.clientID
        ]
        _ = try await request(channel: .woHome,
                              key: "RenameFileOrDirectory",
                              param: param,
                              other: ["secret": true],
                              respType: VoidValue.self)
    }

    // MARK: - 上传

    /// 上传 Data（JSON 等小文件，单分片 totalPart=1）
    /// - Returns: 上传后的 fid
    public func uploadFile(data: Data,
                           fileName: String,
                           contentType: String = "application/json",
                           targetDirId: String,
                           spaceType: String = WopanConstant.spacePersonal) async throws -> String {
        guard let token = accessToken else { throw WopanError.invalidAccessToken }

        let zoneURL = WopanConstant.zoneURL
        let batchNo = Self.dateString(Date())

        let fileInfo: [String: Any] = [
            "spaceType": spaceType,
            "directoryId": targetDirId,
            "batchNo": batchNo,
            "fileName": fileName,
            "fileSize": data.count,
            "fileType": "5"
        ]
        let fileInfoEncrypted = try WopanCrypto.encrypt(
            Self.jsonString(from: fileInfo),
            channel: .woHome,
            accessToken: token
        )

        let boundary = "Boundary-\(UUID().uuidString)"
        let uniqueId = "\(Int(Date().timeIntervalSince1970 * 1000))_\(Self.randomChars(6))"

        let form: [String: String] = [
            "uniqueId": uniqueId,
            "accessToken": token,
            "fileName": fileName,
            "psToken": "undefined",
            "fileSize": String(data.count),
            "totalPart": "1",
            "channel": WopanChannel.woCloud.rawValue,
            "directoryId": targetDirId,
            "fileInfo": fileInfoEncrypted,
            "partSize": String(data.count),
            "partIndex": "1"
        ]

        var body = Data()
        for (key, value) in form {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(key)\"\r\n\r\n".utf8))
            body.append(Data(value.utf8))
            body.append(Data("\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".utf8))
        body.append(Data("Content-Type: \(contentType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: URL(string: "\(zoneURL)/openapi/client/upload2C")!)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://pan.wo.cn", forHTTPHeaderField: "Origin")
        req.setValue("https://pan.wo.cn/", forHTTPHeaderField: "Referer")
        req.httpBody = body

        let respData: Data
        do {
            (respData, _) = try await session.data(for: req)
        } catch {
            throw WopanError.network(error)
        }
        guard let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
            throw WopanError.invalidResponse
        }
        let code = json["code"] as? String ?? ""
        guard code == "0000" else {
            throw WopanError.rspCode(code, json["msg"] as? String ?? "")
        }
        return (json["data"] as? [String: Any])?["fid"] as? String ?? ""
    }

    // MARK: - 下载

    /// 下载文件 Data
    public func downloadFile(fid: String,
                             spaceType: String = WopanConstant.spacePersonal) async throws -> Data {
        let urls = try await getDownloadUrls(fids: [fid], spaceType: spaceType)
        guard let urlStr = urls[fid], let url = URL(string: urlStr) else {
            throw WopanError.invalidResponse
        }
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        let (data, _) = try await session.data(for: req)
        return data
    }

    // MARK: - 0point 云同步封装

    /// 上传 JSON 到云盘 `0point/`（目录不存在自动创建）
    /// - Parameters:
    ///   - object: 可编码对象
    ///   - filename: 云端文件名（lexicon.json / frequent.json / custom_symbols.json）
    ///   - rootDirId: 云盘根目录 id（通常 "0"）
    ///   - extraKey: 可选的自加密口令（本地再套一层 AES）
    /// - Returns: fid
    public func syncJSON<T: Encodable>(_ object: T,
                                       filename: String,
                                       rootDirId: String = "0",
                                       extraKey: String? = nil) async throws -> String {
        var data = try JSONEncoder().encode(object)
        if let key = extraKey {
            guard let encrypted = WopanCrypto.aesEncrypt(data, key: Data(key.utf8)) else {
                throw WopanError.cryptoError
            }
            data = encrypted
        }
        let dirId = try await ensure0PointDir(rootDirId: rootDirId)
        return try await uploadFile(data: data, fileName: filename, targetDirId: dirId)
    }

    /// 从云盘 `0point/` 下载并解码 JSON
    public func fetchJSON<T: Decodable>(_ type: T.Type,
                                        filename: String,
                                        rootDirId: String = "0",
                                        extraKey: String? = nil) async throws -> T? {
        let dirId = try await ensure0PointDir(rootDirId: rootDirId)
        let files = try await queryAllFiles(parentDirectoryId: dirId)
        guard let target = files.first(where: { $0.name == filename }), let fid = target.fid else {
            return nil
        }
        var data = try await downloadFile(fid: fid)
        if let key = extraKey {
            guard let decrypted = WopanCrypto.aesDecrypt(data, key: Data(key.utf8)) else {
                throw WopanError.cryptoError
            }
            data = decrypted
        }
        return try JSONDecoder().decode(type, from: data)
    }

    /// 确保 `0point/` 目录存在，返回其目录 id
    private func ensure0PointDir(rootDirId: String) async throws -> String {
        let files = try await queryAllFiles(parentDirectoryId: rootDirId)
        if let existing = files.first(where: { $0.name == "0point" }), let id = existing.id {
            return id
        }
        return try await createDirectory(name: "0point", parentDirectoryId: rootDirId)
    }

    // MARK: - 工具

    private static func jsonString(from dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    private static func dateString(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMddHHmmss"
        return fmt.string(from: date)
    }

    private static func randomChars(_ length: Int) -> String {
        let charset = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        return String((0..<length).map { _ in charset.randomElement()! })
    }
}
import Foundation
import Darwin

typealias TDObject = [String: Any]

extension Dictionary where Key == String, Value == Any {
    var type: String { self["@type"] as? String ?? "" }

    func number(_ key: String) -> Int64 {
        if let number = self[key] as? NSNumber { return number.int64Value }
        return (self[key] as? String).flatMap(Int64.init) ?? 0
    }

    func text(_ key: String) -> String { self[key] as? String ?? "" }
    func object(_ key: String) -> TDObject { self[key] as? TDObject ?? [:] }
    func objects(_ key: String) -> [TDObject] { self[key] as? [TDObject] ?? [] }
    func flag(_ key: String) -> Bool { self[key] as? Bool ?? false }
}

func td(_ type: String, _ fields: TDObject = [:]) -> TDObject {
    fields.merging(["@type": type]) { _, type in type }
}

protocol TDTransport: AnyObject {
    func create() -> Int32
    func send(_ request: TDObject, to client: Int32)
    func listen(_ deliver: @escaping @MainActor ([TDObject]) -> Void)
}

final class TDLibrary: TDTransport {
    private typealias Create = @convention(c) () -> Int32
    private typealias Send = @convention(c) (Int32, UnsafePointer<CChar>?) -> Void
    private typealias Receive = @convention(c) (Double) -> UnsafePointer<CChar>?
    private typealias Execute = @convention(c) (UnsafePointer<CChar>?) -> UnsafePointer<CChar>?

    private let createClient: Create
    private let sendRequest: Send
    private let receive: Receive
    let version: String

    enum LoadError: LocalizedError {
        case missing, incompatible(String)

        var errorDescription: String? {
            switch self {
            case .missing: "没有找到 TDLib 运行库。可安装 Homebrew 的 tdlib 后重新打开应用。"
            case .incompatible(let details): "无法加载 TDLib。\(details)"
            }
        }
    }

    init(url: URL? = nil) throws {
        let bundled = Bundle.main.privateFrameworksURL?.appending(path: "libtdjson.dylib")
        let candidates = [url, bundled, URL(fileURLWithPath: "/opt/homebrew/opt/tdlib/lib/libtdjson.dylib"),
                          URL(fileURLWithPath: "/usr/local/opt/tdlib/lib/libtdjson.dylib")].compactMap { $0 }
        var lastError: String?
        var library: UnsafeMutableRawPointer?
        for file in candidates where FileManager.default.fileExists(atPath: file.path) {
            if let handle = dlopen(file.path, RTLD_NOW | RTLD_LOCAL) {
                library = handle
                break
            }
            lastError = dlerror().map { String(cString: $0) }
        }
        guard let library else {
            if let lastError { throw LoadError.incompatible(lastError) }
            throw LoadError.missing
        }
        guard let create = dlsym(library, "td_create_client_id"),
              let send = dlsym(library, "td_send"),
              let receive = dlsym(library, "td_receive"),
              let execute = dlsym(library, "td_execute")
        else {
            dlclose(library)
            throw LoadError.incompatible("运行库缺少 TDLib JSON 接口。")
        }
        createClient = unsafeBitCast(create, to: Create.self)
        sendRequest = unsafeBitCast(send, to: Send.self)
        self.receive = unsafeBitCast(receive, to: Receive.self)
        let executeRequest = unsafeBitCast(execute, to: Execute.self)
        _ = #"{"@type":"setLogVerbosityLevel","new_verbosity_level":1}"#.withCString(executeRequest)
        version = #"{"@type":"getOption","name":"version"}"#.withCString { request in
            executeRequest(request).flatMap(Self.decode)?.text("value") ?? "未知"
        }
        // Keep the native library loaded throughout the lifetime of the process.
    }

    func create() -> Int32 { createClient() }

    func send(_ request: TDObject, to client: Int32) {
        guard let data = try? JSONSerialization.data(withJSONObject: request),
              let json = String(data: data, encoding: .utf8) else { return }
        json.withCString { sendRequest(client, $0) }
    }

    func listen(_ deliver: @escaping @MainActor ([TDObject]) -> Void) {
        DispatchQueue(label: "telegram.native.receive", qos: .utility).async { [weak self] in
            while let receive = self?.receive {
                autoreleasepool {
                    guard let first = receive(1).flatMap(Self.decode) else { return }
                    var batch = [first]
                    while batch.count < 100, let next = receive(0).flatMap(Self.decode) {
                        batch.append(next)
                    }
                    DispatchQueue.main.async { [batch] in deliver(batch) }
                }
            }
        }
    }

    private static func decode(_ pointer: UnsafePointer<CChar>) -> TDObject? {
        let data = Data(bytes: pointer, count: strlen(pointer))
        return (try? JSONSerialization.jsonObject(with: data)) as? TDObject
    }
}

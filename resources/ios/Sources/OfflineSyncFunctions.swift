#if os(iOS)
import Foundation

enum OfflineSyncFunctions {
    class Function: BridgeFunction {
        fileprivate var engine: OfflineSyncEngine { .shared }
        fileprivate var store: OfflineSyncStore { engine.store }
        fileprivate static let done: [String: Any] = ["done": true]

        final func execute(parameters: [String: Any]) throws -> [String: Any] {
            do {
                return ["ok": true, "data": try run(parameters)]
            } catch let error as OfflineSyncError {
                NativeLog.error("OfflineSync \(type(of: self)) failed: \(error.code)")
                return BridgeResponse.error(code: error.code, message: error.message)
            }
        }

        fileprivate func run(_ parameters: [String: Any]) throws -> [String: Any] { Self.done }

        fileprivate func string(_ parameters: [String: Any], _ key: String) throws -> String {
            guard let value = parameters[key] as? String else {
                throw OfflineSyncError("INVALID_PARAMETERS", "The parameters have the wrong shape.")
            }
            return value
        }
    }

    class Configure: Function {
        override fileprivate func run(_ parameters: [String: Any]) throws -> [String: Any] {
            guard let data = try? JSONSerialization.data(withJSONObject: parameters) else {
                throw OfflineSyncError("INVALID_PARAMETERS", "The parameters have the wrong shape.")
            }
            try store.setMeta("config", String(decoding: data, as: UTF8.self))
            return Self.done
        }
    }

    class SetAccount: Function {
        override fileprivate func run(_ parameters: [String: Any]) throws -> [String: Any] {
            let authorization = parameters["authorization"] as? String
            try store.setAccount(
                string(parameters, "account"), authorization: authorization,
                origin: authorization == nil ? nil : string(parameters, "origin")
            )
            engine.operationAdded()
            return Self.done
        }
    }

    class ClearAccount: Function {
        override fileprivate func run(_ parameters: [String: Any]) throws -> [String: Any] {
            try engine.runner.clearAccount(string(parameters, "account"), deleteOperations: parameters["delete_operations"] as? Bool ?? false)
            return Self.done
        }
    }

    class Enqueue: Function {
        override fileprivate func run(_ parameters: [String: Any]) throws -> [String: Any] {
            let operation = try store.enqueue(parameters, config: engine.runner.config())
            engine.operationAdded()
            return operation
        }
    }

    class Sync: Function {
        override fileprivate func run(_ parameters: [String: Any]) throws -> [String: Any] {
            engine.requestSync("manual")
            return Self.done
        }
    }

    class Pause: Function {
        override fileprivate func run(_ parameters: [String: Any]) throws -> [String: Any] {
            try store.setMeta("paused", "1")
            return Self.done
        }
    }

    class Resume: Function {
        override fileprivate func run(_ parameters: [String: Any]) throws -> [String: Any] {
            try store.setMeta("paused", "0")
            engine.operationAdded()
            return Self.done
        }
    }

    class Cancel: Function {
        override fileprivate func run(_ parameters: [String: Any]) throws -> [String: Any] { try store.cancel(string(parameters, "id")) }
    }

    class Retry: Function {
        override fileprivate func run(_ parameters: [String: Any]) throws -> [String: Any] {
            let id = parameters["id"] as? String
            var result: [String: Any] = ["count": try store.retry(id)]
            if let id { result["operation"] = try store.find(id) }
            engine.operationAdded()
            return result
        }
    }

    class Resolve: Function {
        override fileprivate func run(_ parameters: [String: Any]) throws -> [String: Any] {
            let operation = try store.resolve(
                string(parameters, "id"), action: string(parameters, "action"),
                body: parameters["body"] as? String, headers: parameters["headers"] as? [String: Any]
            )
            engine.operationAdded()
            return operation
        }
    }

    class List: Function {
        override fileprivate func run(_ parameters: [String: Any]) throws -> [String: Any] {
            ["operations": try store.list(
                parameters["statuses"] as? [String] ?? [],
                limit: (parameters["limit"] as? NSNumber)?.intValue ?? 100,
                after: (parameters["after"] as? NSNumber)?.int64Value ?? 0
            )]
        }
    }

    class Find: Function {
        override fileprivate func run(_ parameters: [String: Any]) throws -> [String: Any] { try store.find(string(parameters, "id")) }
    }

    class Status: Function {
        override fileprivate func run(_ parameters: [String: Any]) throws -> [String: Any] { try engine.status() }
    }

    class Purge: Function {
        override fileprivate func run(_ parameters: [String: Any]) throws -> [String: Any] { ["count": try store.purge()] }
    }
}
#endif

import Foundation
import LilasIPC

/// A request that passed envelope and params validation.
struct ParsedRequest {
    let id: Any  // String or Int, echoed back verbatim
    let method: String
    let params: [String: Any]
}

enum RequestFailure: Error {
    case invalid(id: Any?, code: Int, message: String)
}

enum RequestParsing {
    /// Validates one NDJSON line against protocol 1.0: envelope first (-32700,
    /// -32600), then the method (-32601), then its params (-32602). Unknown
    /// params fields are ignored (the token travels in `params.auth`).
    static func parse(_ line: Data) throws -> ParsedRequest {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: line)
        } catch {
            throw RequestFailure.invalid(id: nil, code: IPCErrorCode.parseError, message: "Parse error")
        }
        guard let envelope = object as? [String: Any] else {
            throw RequestFailure.invalid(id: nil, code: IPCErrorCode.invalidRequest, message: "Invalid Request")
        }
        let id = identifier(envelope["id"])
        guard envelope["jsonrpc"] as? String == "2.0", let id, let method = envelope["method"] as? String else {
            throw RequestFailure.invalid(id: id, code: IPCErrorCode.invalidRequest, message: "Invalid Request")
        }
        guard IPCProtocol.Method.all.contains(method) else {
            throw RequestFailure.invalid(id: id, code: IPCErrorCode.methodNotFound, message: "Method not found: \(method)")
        }
        let rawParams = envelope["params"]
        let params: [String: Any]
        if rawParams == nil || rawParams is NSNull {
            params = [:]
        } else if let dictionary = rawParams as? [String: Any] {
            params = dictionary
        } else {
            throw RequestFailure.invalid(id: id, code: IPCErrorCode.invalidParams, message: "Invalid params")
        }
        guard validParams(method: method, params: params) else {
            throw RequestFailure.invalid(id: id, code: IPCErrorCode.invalidParams, message: "Invalid params")
        }
        return ParsedRequest(id: id, method: method, params: params)
    }

    private static func identifier(_ raw: Any?) -> Any? {
        guard let raw, !(raw is NSNull) else { return nil }
        if isBoolean(raw) { return nil }
        if let text = raw as? String { return text }
        if let number = raw as? NSNumber, number.doubleValue == number.doubleValue.rounded(), abs(number.doubleValue) < 1e15 {
            return number.intValue
        }
        return nil
    }

    static func isBoolean(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return text
    }

    /// string, number, boolean or null
    static func scalar(_ value: Any) -> IPCScalar? {
        if value is NSNull { return IPCScalar.null }
        if isBoolean(value), let flag = value as? Bool { return .bool(flag) }
        if let text = value as? String { return .string(text) }
        if let number = value as? NSNumber { return .number(number.doubleValue) }
        return nil
    }

    static func scalars(_ value: Any?) -> [String: IPCScalar]? {
        guard let dictionary = value as? [String: Any] else { return nil }
        var result: [String: IPCScalar] = [:]
        for (key, raw) in dictionary {
            guard let converted = scalar(raw) else { return nil }
            result[key] = converted
        }
        return result
    }

    private static func validParams(method: String, params: [String: Any]) -> Bool {
        switch method {
        case IPCProtocol.Method.hello:
            if let client = params["client"] {
                guard let object = client as? [String: Any], nonEmptyString(object["name"]) != nil else { return false }
                if let version = object["version"], !(version is String) { return false }
            }
            if let version = params["protocol"] {
                guard let text = version as? String, ProtocolVersion(text) != nil else { return false }
            }
            return true
        case IPCProtocol.Method.capabilities, IPCProtocol.Method.status:
            return true
        case IPCProtocol.Method.subscribe:
            if let types = params["types"] {
                guard let list = types as? [Any], list.allSatisfy({ nonEmptyString($0) != nil }) else { return false }
            }
            if let severity = params["minSeverity"] {
                guard let text = severity as? String, Severity(rawValue: text) != nil else { return false }
            }
            return true
        case IPCProtocol.Method.invoke:
            guard nonEmptyString(params["action"]) != nil else { return false }
            if let args = params["args"], scalars(args) == nil { return false }
            if let confirm = params["confirm"], !isBoolean(confirm) { return false }
            return true
        case IPCProtocol.Method.configGet:
            if let keys = params["keys"] {
                guard let list = keys as? [Any], list.allSatisfy({ nonEmptyString($0) != nil }) else { return false }
            }
            return true
        case IPCProtocol.Method.configSet:
            return scalars(params["values"]) != nil
        default:
            return false
        }
    }

    /// The pairing token a request carries as `params.auth.token`.
    static func presentedToken(_ params: [String: Any]) -> String? {
        guard let token = (params["auth"] as? [String: Any])?["token"] else { return nil }
        // A token field of the wrong type is a presented-but-invalid token,
        // never "no token": it must not fall through to another credential.
        return token as? String ?? ""
    }
}

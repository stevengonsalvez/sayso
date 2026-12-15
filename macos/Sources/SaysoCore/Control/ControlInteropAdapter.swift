import Foundation

/// App-owned adapter. Dispatch closures must use the app's normal Control run and review path.
@MainActor
public final class ControlInteropAdapter {
    public typealias Capture = () throws -> DesktopSnapshot
    public typealias Act = (DesktopElement, ControlInteropRequest.Action, DesktopSnapshot) throws -> Void
    public typealias RunTask = (String) throws -> Void
    public typealias RequestAuthorization = (ControlInteropRequest, @escaping @MainActor (Bool) -> Void) -> Void

    private enum AuthorizationState { case pending, approved, denied }
    private struct PendingAuthorization {
        let id: String
        let request: ControlInteropRequest
        let createdAt: Date
        let context: String
        var state: AuthorizationState
    }

    private let isAllowed: () -> Bool
    private let now: () -> Date
    private let requestAuthorization: RequestAuthorization
    private let authorizationContext: () -> String?
    private let capture: Capture
    private let act: Act
    private let runTask: RunTask
    // shortcut: one outstanding snapshot, use a bounded per-client store if concurrent clients are needed.
    private var snapshot: (id: String, value: DesktopSnapshot, createdAt: Date, elementIDs: [String: String])?
    private var authorization: PendingAuthorization?

    public init(isAllowed: @escaping () -> Bool, authorizationContext: @escaping () -> String?,
                requestAuthorization: @escaping RequestAuthorization, capture: @escaping Capture, act: @escaping Act, runTask: @escaping RunTask,
                now: @escaping () -> Date = { Date() }) {
        self.isAllowed = isAllowed
        self.now = now
        self.requestAuthorization = requestAuthorization
        self.authorizationContext = authorizationContext
        self.capture = capture
        self.act = act
        self.runTask = runTask
    }

    public func revoke() {
        snapshot = nil
        authorization = nil
    }

    public func handle(_ data: Data) -> Data {
        func reply(_ object: [String: Any]) -> Data {
            (try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys)) ?? Data(#"{"error":"internal"}"#.utf8)
        }
        let request: ControlInteropRequest
        let approval: String?
        do {
            guard data.count <= SaysoModuleSocketServer.defaultMaxFrameBytes,
                  var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return reply(["error": "invalid"])
            }
            if let value = object.removeValue(forKey: "approval") {
                guard let token = value as? String, UUID(uuidString: token) != nil else { return reply(["error": "invalid"]) }
                approval = token
            } else {
                approval = nil
            }
            request = try ControlInteropRequest.decode(JSONSerialization.data(withJSONObject: object))
        } catch {
            return reply(["error": "invalid"])
        }
        guard isAllowed(), let context = authorizationContext() else {
            snapshot = nil; authorization = nil; return reply(["error": "unavailable"])
        }
        if let approval {
            guard let pending = authorization, pending.id == approval, pending.request == request else {
                return reply(["error": "invalid_approval"])
            }
            guard pending.context == context else {
                authorization = nil; snapshot = nil; return reply(["error": "stale_target"])
            }
            guard (0...60).contains(now().timeIntervalSince(pending.createdAt)) else {
                if case .pending = pending.state { return reply(["error": "approval_expired"]) }
                authorization = nil
                return reply(["error": "approval_expired"])
            }
            switch pending.state {
            case .pending: return reply(["v": 1, "status": "approval_pending", "approval": pending.id])
            case .denied: authorization = nil; return reply(["error": "denied"])
            case .approved: authorization = nil
            }
        } else {
            if let pending = authorization, now().timeIntervalSince(pending.createdAt) > 60 {
                switch pending.state {
                case .pending: break
                case .approved, .denied: authorization = nil
                }
            }
            guard authorization == nil else { return reply(["error": "busy"]) }
            let id = UUID().uuidString
            authorization = PendingAuthorization(id: id, request: request, createdAt: now(), context: context, state: .pending)
            requestAuthorization(request) { [weak self] allowed in
                guard let self, let pending = self.authorization, pending.id == id,
                      case .pending = pending.state else { return }
                self.authorization?.state = allowed ? .approved : .denied
            }
            return reply(["v": 1, "status": "approval_pending", "approval": id])
        }
        guard isAllowed() else { snapshot = nil; return reply(["error": "unavailable"]) }
        do {
            switch request {
            case .observe:
                let value = try capture()
                guard !value.isProtected, isAllowed() else { snapshot = nil; return reply(["error": "unavailable"]) }
                let id = UUID().uuidString
                var elementIDs: [String: String] = [:]
                let elements = value.elements.map { element in
                    let opaqueID = UUID().uuidString
                    elementIDs[opaqueID] = element.id
                    return ["id": opaqueID, "role": element.role, "title": element.title,
                            "press": element.supportsPress, "focus": element.supportsFocus] as [String: Any]
                }
                snapshot = (id, value, now(), elementIDs)
                return reply(["v": 1, "snapshot": id, "elements": elements])
            case let .act(id, elementID, action):
                guard let prior = snapshot, prior.id == id,
                      (0...30).contains(now().timeIntervalSince(prior.createdAt)) else {
                    snapshot = nil
                    return reply(["error": "stale_target"])
                }
                snapshot = nil
                let current = try capture()
                guard isAllowed(), !current.isProtected, prior.value.fingerprint == current.fingerprint,
                      let internalID = prior.elementIDs[elementID],
                      let element = current.elements.first(where: { $0.id == internalID }),
                      (action == .press && element.supportsPress) || (action == .focus && element.supportsFocus) else {
                    return reply(["error": "stale_target"])
                }
                try act(element, action, current)
                return reply(["v": 1, "status": "accepted"])
            case let .runTask(goal):
                snapshot = nil
                try runTask(goal)
                return reply(["v": 1, "status": "accepted"])
            }
        } catch {
            return reply(["error": "unavailable"])
        }
    }
}

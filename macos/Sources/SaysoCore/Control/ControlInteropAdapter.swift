import Foundation

/// App-owned adapter. Dispatch closures must use the app's normal Control run and review path.
@MainActor
public final class ControlInteropAdapter {
    public typealias Capture = () throws -> DesktopSnapshot
    public typealias Act = (DesktopElement, ControlInteropRequest.Action, DesktopSnapshot) throws -> Void
    public typealias RunTask = (String) throws -> Void

    private let isAllowed: () -> Bool
    private let capture: Capture
    private let act: Act
    private let runTask: RunTask
    private var snapshot: (id: String, value: DesktopSnapshot, createdAt: Date, elementIDs: [String: String])?

    public init(isAllowed: @escaping () -> Bool, capture: @escaping Capture, act: @escaping Act, runTask: @escaping RunTask) {
        self.isAllowed = isAllowed
        self.capture = capture
        self.act = act
        self.runTask = runTask
    }

    public func handle(_ data: Data) -> Data {
        func reply(_ object: [String: Any]) -> Data {
            (try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys)) ?? Data(#"{"error":"internal"}"#.utf8)
        }
        do {
            let request = try ControlInteropRequest.decode(data)
            guard isAllowed() else { snapshot = nil; return reply(["error": "unavailable"]) }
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
                snapshot = (id, value, Date(), elementIDs)
                return reply(["v": 1, "snapshot": id, "elements": elements])
            case let .act(id, elementID, action):
                guard let prior = snapshot, prior.id == id,
                      (0...30).contains(Date().timeIntervalSince(prior.createdAt)) else {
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

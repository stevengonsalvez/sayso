import CoreFoundation
import Foundation

/// Strict wire contract for the local Control endpoint. Approval and mode are never wire inputs.
public enum ControlInteropRequest: Equatable, Sendable {
    case observe
    case act(snapshot: String, element: String, action: Action)
    case runTask(goal: String)

    public enum Action: String, Sendable {
        case press, focus
    }

    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= SaysoModuleSocketServer.defaultMaxFrameBytes,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["v"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
              version.doubleValue == 1, let operation = object["op"] as? String else {
            throw SaysoError.invalidAction("Invalid Control request")
        }
        func valid(_ value: String?, max: Int) -> String? {
            guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  value.utf8.count <= max else { return nil }
            return value
        }
        switch operation {
        case "observe":
            guard Set(object.keys) == ["v", "op"] else { break }
            return .observe
        case "act":
            guard Set(object.keys) == ["v", "op", "snapshot", "element", "action"],
                  let snapshot = valid(object["snapshot"] as? String, max: 128),
                  let element = valid(object["element"] as? String, max: 128),
                  let name = object["action"] as? String, let action = Action(rawValue: name) else { break }
            return .act(snapshot: snapshot, element: element, action: action)
        case "run_task":
            guard Set(object.keys) == ["v", "op", "goal"],
                  let goal = valid(object["goal"] as? String, max: 4096) else { break }
            return .runTask(goal: goal)
        default:
            break
        }
        throw SaysoError.invalidAction("Invalid Control request")
    }
}

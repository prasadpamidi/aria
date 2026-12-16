import Foundation

// MARK: - BuiltInTools

/// Tools the harness itself understands (H5, OW10). They are off unless
/// the app adds them to `AgentConfig.tools`, so a run without them sends
/// the same tool list, and pays the same tokens, as before.
///
/// - `ask_user`: the model asks the user one question and the turn ends
///   there. The question is the turn's reply, saved in history like any
///   other, so it survives backgrounding and relaunch with nothing held
///   in memory. The user's next message is the answer, and the run that
///   follows reads the question and the answer in order. Nothing waits,
///   nothing is replayed, and the call is not repeated.
/// - `update_plan`: the model writes down a short plan of steps with
///   their status. The latest plan is the last result of the tool in
///   history; the app can show it from the tool's events.
///
/// Both are read-only for `ToolGate`: they touch nothing outside the
/// conversation.
public enum BuiltInTools {
    // MARK: Plan

    public struct PlanStep: Sendable, Equatable, Codable {
        // MARK: Lifecycle

        public init(title: String, status: Status) {
            self.title = title
            self.status = status
        }

        // MARK: Public

        public enum Status: String, Sendable, Equatable, Codable, CaseIterable {
            case pending
            case inProgress = "in_progress"
            case done
        }

        public let title: String
        public let status: Status
    }

    // MARK: Ask

    public struct Question: Sendable, Equatable {
        public let text: String
        public let options: [String]
    }

    /// `ask_user`.
    public static let askUserName = "ask_user"
    /// `update_plan`.
    public static let updatePlanName = "update_plan"

    /// Metadata on the assistant message that holds an `ask_user`
    /// question; its value is the list of suggested answers (possibly
    /// empty), for an app that shows them as buttons.
    public static let askedQuestionKey = "aria.askedQuestion"

    /// The `ask_user` tool.
    public static var askUser: AnyTool {
        AnyTool(
            definition: ToolDefinition(
                name: askUserName,
                description: "Ask the user one short question when the request is ambiguous or a choice is "
                    + "theirs to make. The turn ends with the question; the user's next message is the answer.",
                inputSchema: .object(
                    properties: [
                        "question": .string(description: "The question, in one sentence."),
                        "options": .array(
                            items: .string(description: "A suggested answer."),
                            description: "Up to four suggested answers. Optional."
                        ),
                    ],
                    required: ["question"]
                ),
                effect: .readOnly
            ),
            invoke: { arguments, _ in
                let question = try Self.question(from: arguments)
                return .object(["asked": .string(question.text)])
            }
        )
    }

    /// The `update_plan` tool.
    public static var updatePlan: AnyTool {
        AnyTool(
            definition: ToolDefinition(
                name: updatePlanName,
                description: "Write or update the plan for a task of several steps. Send the whole plan each "
                    + "time, with each step's status: pending, in_progress or done.",
                inputSchema: .object(
                    properties: [
                        "steps": .array(
                            items: .object(
                                properties: [
                                    "title": .string(description: "The step, in a few words."),
                                    "status": .string(
                                        description: "Where the step stands.",
                                        enumValues: PlanStep.Status.allCases.map(\.rawValue)
                                    ),
                                ],
                                required: ["title", "status"]
                            ),
                            description: "The steps in order."
                        ),
                    ],
                    required: ["steps"]
                ),
                effect: .readOnly
            ),
            invoke: { arguments, _ in
                let steps = try Self.plan(from: arguments)
                return .object(["plan": .string(Self.render(steps))])
            }
        )
    }

    /// Both built-ins.
    public static var all: [AnyTool] {
        [askUser, updatePlan]
    }

    /// The plan in an `update_plan` call's arguments.
    public static func plan(from arguments: JSONValue) throws -> [PlanStep] {
        struct Input: Decodable {
            let steps: [PlanStep]
        }
        do {
            return try arguments.decode(Input.self).steps
        } catch {
            throw AgentError.invalidToolArguments(toolName: self.updatePlanName, reason: String(describing: error))
        }
    }

    /// A plan as the tool's result shows it to the model.
    public static func render(_ steps: [PlanStep]) -> String {
        steps.enumerated().map { index, step in
            let mark =
                switch step.status {
                case .pending: "[ ]"
                case .inProgress: "[~]"
                case .done: "[x]"
                }
            return "\(index + 1). \(mark) \(step.title)"
        }
        .joined(separator: "\n")
    }

    /// The question in an `ask_user` call's arguments.
    public static func question(from arguments: JSONValue) throws -> Question {
        struct Input: Decodable {
            let question: String
            let options: [String]?
        }
        let input: Input
        do {
            input = try arguments.decode(Input.self)
        } catch {
            throw AgentError.invalidToolArguments(toolName: Self.askUserName, reason: String(describing: error))
        }
        let text = input.question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw AgentError.invalidToolArguments(toolName: Self.askUserName, reason: "The question is empty.")
        }
        return Question(text: text, options: Array((input.options ?? []).prefix(4)))
    }
}

import Foundation

// MARK: - DeviceEvalRecord

/// One judged case from a device eval: which suite, which arm (prompt
/// or stack under test), which round, and whether the answer passed.
///
/// The device suites print Markdown for people; these records are for
/// the gate. `bundle exec fastlane device_evals` points
/// `HALYARD_EVAL_RECORDS` at a JSONL file, runs the suites, then
/// `scripts/eval_gate.rb` reads every record, checks each gated arm
/// against `evals/device-gates.json`, reports cases whose verdict flips
/// between rounds, and fails the lane when a gate is missed. Without the
/// variable nothing is written, so `harness_stress` runs are unchanged.
struct DeviceEvalRecord: Codable, Equatable {
    var suite: String
    var arm: String
    var condition: String = ""
    var caseName: String
    var round: Int
    var passed: Bool
    /// Why it failed, in a few words; empty when it passed.
    var reason: String = ""
    var toolCalls: Int = 0
    /// The answer, cut to 1,200 characters, so a reviewer can judge the
    /// scorer as well as the model.
    var answer: String = ""
    var calls: [String] = []
    var seconds: Double = 0

    enum CodingKeys: String, CodingKey {
        case suite, arm, condition, round, passed, reason, answer, calls, seconds
        case caseName = "case"
        case toolCalls = "tool_calls"
    }
}

// MARK: - DeviceEvalRecorder

enum DeviceEvalRecorder {
    // MARK: Internal

    /// Where records go: `HALYARD_EVAL_RECORDS`, or nowhere.
    static var path: String? {
        ProcessInfo.processInfo.environment["HALYARD_EVAL_RECORDS"].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Appends one record as a JSON line. Device suites run one case at
    /// a time, so appends never interleave.
    static func record(_ record: DeviceEvalRecord) {
        guard let path else {
            return
        }
        var trimmed = record
        trimmed.answer = String(record.answer.prefix(1200))
        trimmed.calls = record.calls.map { String($0.prefix(200)) }
        guard var line = try? encoder.encode(trimmed) else {
            return
        }
        line.append(0x0A)
        if !FileManager.default.fileExists(atPath: path) {
            _ = FileManager.default.createFile(atPath: path, contents: nil)
        }
        guard let handle = FileHandle(forWritingAtPath: path) else {
            return
        }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: line)
    }

    // MARK: Private

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
}

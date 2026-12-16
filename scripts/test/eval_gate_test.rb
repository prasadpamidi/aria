# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "tmpdir"
require_relative "../eval_gate"

class EvalGateTest < Minitest::Test
  GATE = { "suite" => "E1", "title" => "t", "arm" => "a", "max_wrong_rate" => 0.1, "min_rounds" => 3 }.freeze

  def rec(case_name, round, passed, arm: "a", condition: "clean")
    { "suite" => "E1", "arm" => arm, "condition" => condition, "case" => case_name, "round" => round,
      "passed" => passed, "tool_calls" => 1, "seconds" => 2.0, "answer" => "x", "calls" => [], "reason" => passed ? "" : "r" }
  end

  def test_passes_under_the_threshold
    rows = (0..2).flat_map { |r| (1..10).map { |c| rec("c#{c}", r, !(c == 1 && r.zero?)) } }
    outcome = EvalGate.judge(GATE, rows, 0.25)
    assert_equal "pass", outcome.status
    assert_equal 1, outcome.unstable
  end

  def test_fails_over_the_threshold
    rows = (0..2).flat_map { |r| (1..10).map { |c| rec("c#{c}", r, c > 2) } }
    assert_equal "fail", EvalGate.judge(GATE, rows, 0.25).status
  end

  def test_too_few_rounds_is_not_a_pass
    rows = (0..1).flat_map { |r| (1..10).map { |c| rec("c#{c}", r, true) } }
    assert_equal "insufficient evidence", EvalGate.judge(GATE, rows, 0.25).status
  end

  def test_missing_arm_is_not_a_pass
    assert_equal "not run", EvalGate.judge(GATE, [rec("c1", 0, true, arm: "other")], 0.25).status
  end

  def test_flipping_cases_fail_even_under_the_threshold
    gate = GATE.merge("max_wrong_rate" => 0.5)
    rows = (0..2).flat_map { |r| (1..4).map { |c| rec("c#{c}", r, c > 2 || r != 1) } }
    assert_equal "unstable", EvalGate.judge(gate, rows, 0.25).status
  end

  def test_condition_scopes_the_gate
    gate = GATE.merge("condition" => "clean")
    rows = (0..2).flat_map { |r| [rec("c1", r, true), rec("c1", r, false, condition: "summary")] }
    assert_equal "pass", EvalGate.judge(gate, rows, 0.25).status
  end

  def test_regression_against_the_baseline
    stats = { "E1 | a | clean" => { "wrong" => 5, "total" => 10 } }
    baseline = { "arms" => { "E1 | a | clean" => { "wrong" => 1, "total" => 10 } } }
    assert_equal ["E1 | a | clean"], EvalGate.regressions(stats, baseline, 0.05).map { |r| r["key"] }
    assert_empty EvalGate.regressions(stats, { "arms" => { "E1 | a | clean" => { "wrong" => 5, "total" => 10 } } }, 0.05)
  end

  def test_run_writes_report_and_baseline_and_fails_a_missed_gate
    Dir.mktmpdir do |dir|
      records = File.join(dir, "r.jsonl")
      File.write(records, (0..2).flat_map { |r| [rec("c1", r, false)] }.map(&:to_json).join("\n"))
      gates = File.join(dir, "g.json")
      File.write(gates, JSON.generate("gates" => [GATE]))
      report = File.join(dir, "report.md")
      baseline = File.join(dir, "b.json")
      passed = nil
      capture_io do
        passed = EvalGate.run(["--records", records, "--gates", gates, "--report", report, "--baseline", baseline, "--write-baseline"])
      end
      refute passed
      assert_includes File.read(report), "**FAIL**"
      assert_includes File.read(report), "Wrong answers on gated arms"
      refute File.exist?(baseline), "a failed run must not become the baseline"
    end
  end

  def test_a_passing_run_writes_the_baseline
    Dir.mktmpdir do |dir|
      records = File.join(dir, "r.jsonl")
      File.write(records, (0..2).map { |r| rec("c1", r, true).to_json }.join("\n"))
      gates = File.join(dir, "g.json")
      File.write(gates, JSON.generate("gates" => [GATE]))
      baseline = File.join(dir, "b.json")
      capture_io { EvalGate.run(["--records", records, "--gates", gates, "--baseline", baseline, "--write-baseline"]) }
      assert_equal 3, JSON.parse(File.read(baseline))["arms"]["E1 | a | clean"]["total"]
    end
  end

  def test_suites_skips_gates_on_suites_not_asked_for
    Dir.mktmpdir do |dir|
      records = File.join(dir, "r.jsonl")
      File.write(records, (0..2).map { |r| rec("c1", r, true).to_json }.join("\n"))
      gates = File.join(dir, "g.json")
      File.write(gates, { "gates" => [GATE, GATE.merge("suite" => "S17")], "max_unstable_share" => 0.25 }.to_json)
      refute EvalGate.run(["--records", records, "--gates", gates])
      assert EvalGate.run(["--records", records, "--gates", gates, "--suites", "E1"])
    end
  end
end

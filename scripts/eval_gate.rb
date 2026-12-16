#!/usr/bin/env ruby
# frozen_string_literal: true

# Judges a device eval run against its pass gates.
#
# The device suites (S17, F4, E1 in Tests/HalyardAppleTests) append one
# JSON line per judged case to the records file. This script reads them,
# checks every gate in evals/device-gates.json, lists cases whose verdict
# flips between rounds, compares each arm with the stored baseline, and
# writes a Markdown report. It exits 1 when a gate is missed, so
# `bundle exec fastlane device_evals` fails.
#
#   ruby scripts/eval_gate.rb --records out/device-evals/x/records.jsonl \
#     --gates evals/device-gates.json --baseline evals/device-baseline.json \
#     --report out/device-evals/x/report.md [--write-baseline]

require "json"
require "optparse"
require "time"

module EvalGate
  Outcome = Struct.new(:gate, :status, :wrong, :total, :rounds, :unstable, :cases, :detail, keyword_init: true) do
    def passed?
      status == "pass"
    end
  end

  module_function

  def load_records(path)
    File.readlines(path, chomp: true).reject { |line| line.strip.empty? }.map { |line| JSON.parse(line) }
  end

  def group_key(record)
    [record["suite"], record["arm"], record["condition"].to_s].join(" | ")
  end

  # Cases (condition + case name) whose verdict differs between rounds.
  def unstable_cases(records)
    records.group_by { |r| [r["condition"].to_s, r["case"]] }
           .select { |_, rows| rows.map { |r| r["passed"] }.uniq.size > 1 }
           .keys
  end

  def judge(gate, records, max_unstable_share)
    rows = records.select do |r|
      r["suite"] == gate["suite"] && r["arm"] == gate["arm"] &&
        (gate["condition"].nil? || r["condition"].to_s == gate["condition"])
    end
    rounds = rows.map { |r| r["round"] }.uniq.size
    wrong = rows.count { |r| !r["passed"] }
    cases = rows.map { |r| [r["condition"].to_s, r["case"]] }.uniq.size
    unstable = unstable_cases(rows).size
    base = { gate: gate, wrong: wrong, total: rows.size, rounds: rounds, unstable: unstable, cases: cases }
    if rows.empty?
      return Outcome.new(**base, status: "not run", detail: "no records for this arm")
    end
    if rounds < gate.fetch("min_rounds", 1)
      return Outcome.new(**base, status: "insufficient evidence",
                                 detail: "#{rounds} round(s), needs #{gate['min_rounds']}")
    end

    rate = wrong.to_f / rows.size
    if rate > gate.fetch("max_wrong_rate", 0.0) + 1e-9
      return Outcome.new(**base, status: "fail",
                                 detail: "#{percent(rate)} wrong, gate #{percent(gate['max_wrong_rate'])}")
    end
    if max_unstable_share && cases.positive? && unstable.to_f / cases > max_unstable_share + 1e-9
      return Outcome.new(**base, status: "unstable",
                                 detail: "#{unstable} of #{cases} cases flip between rounds")
    end
    Outcome.new(**base, status: "pass", detail: "#{percent(rate)} wrong")
  end

  def arm_stats(records)
    records.group_by { |r| group_key(r) }.transform_values do |rows|
      {
        "wrong" => rows.count { |r| !r["passed"] },
        "total" => rows.size,
        "rounds" => rows.map { |r| r["round"] }.uniq.size,
        "tool_calls" => rows.sum { |r| r["tool_calls"].to_i },
        "seconds" => rows.sum { |r| r["seconds"].to_f },
        "unstable" => unstable_cases(rows).size
      }
    end
  end

  # Arms whose wrong rate rose past the baseline by more than the tolerance.
  def regressions(stats, baseline, tolerance)
    return [] unless baseline

    stats.filter_map do |key, stat|
      old = baseline.dig("arms", key)
      next unless old && old["total"].to_i.positive?

      now_rate = stat["wrong"].to_f / stat["total"]
      old_rate = old["wrong"].to_f / old["total"]
      next unless now_rate > old_rate + tolerance + 1e-9

      { "key" => key, "was" => old_rate, "now" => now_rate }
    end
  end

  def percent(rate)
    format("%.0f%%", rate.to_f * 100)
  end

  def report(outcomes, stats, regressed, records, gated_keys)
    lines = ["# Device eval gate", "", "Run judged #{Time.now.utc.iso8601}: #{records.size} judged answers.", ""]
    verdict = outcomes.all?(&:passed?) && (regressed.map { |r| r["key"] } & gated_keys).empty?
    lines << (verdict ? "**PASS**: every gate holds." : "**FAIL**: see the gates below.")
    lines += ["", "## Gates", "", "| Gate | Arm | Result | Wrong | Rounds | Unstable cases |",
              "| --- | --- | --- | --- | --- | --- |"]
    outcomes.each do |o|
      arm = [o.gate["arm"], o.gate["condition"]].compact.join(" · ")
      lines << "| #{o.gate['suite']}: #{o.gate['title']} | #{arm} | #{o.status} (#{o.detail}) | " \
               "#{o.wrong} of #{o.total} | #{o.rounds} | #{o.unstable} of #{o.cases} |"
    end
    unless regressed.empty?
      lines += ["", "## Worse than the baseline", ""]
      regressed.each do |r|
        gated = gated_keys.include?(r["key"]) ? " (gated arm: fails the run)" : ""
        lines << "- #{r['key']}: #{percent(r['was'])} -> #{percent(r['now'])} wrong#{gated}"
      end
    end
    lines += ["", "## Every arm", "", "| Suite · arm · condition | Wrong | Rounds | Calls per answer | Seconds per answer | Unstable |",
              "| --- | --- | --- | --- | --- | --- |"]
    stats.sort.each do |key, s|
      lines << "| #{key} | #{s['wrong']} of #{s['total']} | #{s['rounds']} | " \
               "#{format('%.2f', s['tool_calls'].to_f / s['total'])} | #{format('%.1f', s['seconds'] / s['total'])} | #{s['unstable']} |"
    end
    failures = records.select { |r| !r["passed"] && gated_keys.include?(group_key(r)) }
    unless failures.empty?
      lines += ["", "## Wrong answers on gated arms", ""]
      failures.first(40).each do |r|
        where = [r["suite"], r["condition"], r["case"], "round #{r['round']}"].reject { |x| x.to_s.empty? }.join(" · ")
        lines << "- #{where}: #{r['reason']}. \"#{r['answer'].to_s[0, 140]}\" [calls: #{Array(r['calls']).join(', ')[0, 160]}]"
      end
    end
    [lines.join("\n") + "\n", verdict]
  end

  def gated_keys(gates, stats)
    stats.keys.select do |key|
      suite, arm, condition = key.split(" | ", -1)
      gates.any? do |g|
        g["suite"] == suite && g["arm"] == arm && (g["condition"].nil? || g["condition"] == condition)
      end
    end
  end

  def run(argv)
    options = {}
    OptionParser.new do |o|
      o.on("--records PATH") { |v| options[:records] = v }
      o.on("--gates PATH") { |v| options[:gates] = v }
      o.on("--baseline PATH") { |v| options[:baseline] = v }
      o.on("--report PATH") { |v| options[:report] = v }
      o.on("--write-baseline") { options[:write_baseline] = true }
      # Judge only these suites (comma-separated), for a run that asked
      # for some of them. Gates on other suites are skipped, not "not run".
      o.on("--suites LIST") { |v| options[:suites] = v.split(",").map(&:strip).reject(&:empty?) }
    end.parse!(argv)
    abort("--records and --gates are required") unless options[:records] && options[:gates]

    config = JSON.parse(File.read(options[:gates]))
    if options[:suites]
      config["gates"] = config.fetch("gates").select { |g| options[:suites].include?(g["suite"]) }
    end
    records = File.exist?(options[:records]) ? load_records(options[:records]) : []
    baseline = options[:baseline] && File.exist?(options[:baseline]) ? JSON.parse(File.read(options[:baseline])) : nil
    outcomes = config.fetch("gates").map { |g| judge(g, records, config["max_unstable_share"]) }
    stats = arm_stats(records)
    regressed = regressions(stats, baseline, config.fetch("regression_tolerance", 0.05))
    keys = gated_keys(config["gates"], stats)
    text, passed = report(outcomes, stats, regressed, records, keys)
    File.write(options[:report], text) if options[:report]
    puts text

    if options[:write_baseline] && options[:baseline] && options[:suites]
      puts "Baseline not written: a run of some suites can't replace the bar for all of them"
      passed = false
    elsif options[:write_baseline] && options[:baseline] && !passed
      puts "Baseline not written: a run that misses a gate can't become the bar"
    elsif options[:write_baseline] && options[:baseline]
      File.write(options[:baseline], JSON.pretty_generate("recorded" => Time.now.utc.iso8601, "arms" => stats) + "\n")
      puts "Baseline written to #{options[:baseline]}"
    end
    passed
  end
end

exit(EvalGate.run(ARGV) ? 0 : 1) if $PROGRAM_NAME == __FILE__

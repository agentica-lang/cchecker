import {Finding, UnresolvedCallback} from "../src/findings"
import Report from "../src/report"

private

def a_finding(code: String) -> Finding
  Finding(code: code, tool: "rules", file: "a.c", line: 1, column: 1, message: "blocks")
end

def test_the_first_unresolved_callback_shown_is_one_inside_the_working_directory() -> Result[Void]
  outside = UnresolvedCallback(call: "uv_timer_start", argument: 1, file: "/usr/include/x.inc", line: 1)
  inside = UnresolvedCallback(call: "uv_close", argument: 1, file: "src/a.c", line: 9)
  report = Report.Report(
    findings: [],
    baselined: 0,
    fixed: 0,
    errors: [],
    skipped: 0,
    unresolved_callbacks: [outside, inside],
  )

  line = Report.unresolved_line(report).unwrap_or("")
  Test.assert(line.include?("first: uv_close at src/a.c:9"), line)
end

def test_the_first_unresolved_callback_falls_back_to_one_outside_when_none_is_inside() -> Result[Void]
  outside = UnresolvedCallback(call: "uv_timer_start", argument: 1, file: "/usr/include/x.inc", line: 1)
  report = Report.Report(findings: [], baselined: 0, fixed: 0, errors: [], skipped: 0, unresolved_callbacks: [outside])

  line = Report.unresolved_line(report).unwrap_or("")
  Test.assert(line.include?("first: uv_timer_start at /usr/include/x.inc:1"), line)
end

def test_the_text_names_the_root_of_a_finding_without_a_path() -> Result[Void]
  finding = Finding(
    code: "CC-EFFECT-SHORT-BLOCKS",
    tool: "rules",
    file: "a.c",
    line: 1,
    column: 2,
    message: "blocks",
    root: "callback of f at a.c:3",
  )

  report = Report.Report(findings: [finding], baselined: 0, fixed: 0, errors: [], skipped: 0)

  text = Report.text(report)
  Test.assert(text.include?("a.c:1:2 CC-EFFECT-SHORT-BLOCKS blocks: (root: callback of f at a.c:3)"), text)
end

def test_the_text_names_the_source_of_a_finding() -> Result[Void]
  only = Finding(
    code: "CC-EFFECT-SHORT-BLOCKS",
    tool: "rules",
    file: "a.c",
    line: 1,
    column: 2,
    message: "blocks",
    source: "libc_blocking",
  )

  with_path = only.with(path: ["tick", "sleep"], root: "callback of f at a.c:3")
  bare = Report.Report(findings: [only], baselined: 0, fixed: 0, errors: [], skipped: 0)
  full = Report.Report(findings: [with_path], baselined: 0, fixed: 0, errors: [], skipped: 0)

  try Test.assert(
    Report.text(bare).include?("a.c:1:2 CC-EFFECT-SHORT-BLOCKS blocks: (source: libc_blocking)"),
    Report.text(bare),
  )

  Test.assert(
    Report.text(full).include?(
      "a.c:1:2 CC-EFFECT-SHORT-BLOCKS blocks: tick -> sleep (root: callback of f at a.c:3) (source: libc_blocking)",
    ),
    Report.text(full),
  )
end

def test_the_text_of_a_finding_with_a_path_and_no_source_is_unchanged() -> Result[Void]
  finding = Finding(
    code: "CC-EFFECT-SHORT-BLOCKS",
    tool: "rules",
    file: "a.c",
    line: 1,
    column: 2,
    message: "blocks",
    path: ["tick", "sleep"],
    root: "callback of f at a.c:3",
  )

  report = Report.Report(findings: [finding], baselined: 0, fixed: 0, errors: [], skipped: 0)

  line = Report.text(report).split("\n").first
  Test.assert(line == "a.c:1:2 CC-EFFECT-SHORT-BLOCKS blocks: tick -> sleep (root: callback of f at a.c:3)", line)
end

def test_the_text_summary_counts_the_findings_by_code() -> Result[Void]
  report = Report.Report(
    findings: [a_finding("CC-B"), a_finding("CC-A"), a_finding("CC-B")],
    baselined: 0,
    fixed: 0,
    errors: [],
    skipped: 0,
  )

  text = Report.text(report)
  try Test.assert(text.include?("cchecker: 3 new findings in 1 file\ncchecker: by code: CC-A 1, CC-B 2"), text)
  clean = Report.Report(findings: [], baselined: 0, fixed: 0, errors: [], skipped: 0)
  Test.assert(not Report.text(clean).include?("by code"), Report.text(clean))
end

def test_the_json_lists_the_targets_the_flags_of_which_are_not_known() -> Result[Void]
  report = Report.Report(
    findings: [],
    baselined: 0,
    fixed: 0,
    errors: [],
    skipped: 0,
    unknown_targets: ["x86_64-unknown-freebsd"],
  )

  Test.assert(
    Report.json(report).include?("\"folded\":0,\"unknown_targets\":[\"x86_64-unknown-freebsd\"]}"),
    Report.json(report),
  )
end

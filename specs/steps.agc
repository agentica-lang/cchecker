## The steps of the features. A scenario runs cchecker, more than once when it needs to, then checks the exit code
## and the output.

import BDD from "std/bdd"
import Paths from "../src/paths"
import LockProps from "lock_props"
import Props from "props"
import SuppressionProps from "suppression_props"

private

# The steps run from the folder where `agentica test` runs, the root of the repository.
# cchecker runs in specs/, as a user would run it in a project.
# A scenario that writes C files does it in a folder of its own, specs/scratch/NAME, removed at the end of
# the scenario.
# the end.
# The folder is under specs/ because cchecker shows only the files under its working directory.
SPECS = "specs"
SCRATCH = "scratch"
PROGRAM = "../cchecker.agc"
RUN_MS = 120_000
# The wait of the step `the process written in ... has ended`: the limit, and the pause between two checks.
PROCESS_END_MS = 500
PROCESS_POLL_MS = 20
# The seed of the property steps: CCHECKER_PROP_SEED replays the cases of a failure, whose message gives its seed.
PROP_SEED = "CCHECKER_PROP_SEED"

def main() -> Void
  BDD.run([
    BDD.step("the C file {string} holds:", &write_file),
    BDD.step("the file {string} holds:", &write_file),
    BDD.step("the C file {string} holds, with ITEMS as {int} times {string}:", &write_generated),
    BDD.step("there is a private folder {string} holding {string}", &make_private_folder),
    BDD.step("there is a folder {string} holding {string}", &make_open_folder),
    BDD.step("I run cchecker with {string}", &run_cchecker),
    BDD.step("I run cchecker with {string} and TMPDIR {string}", &run_with_tmpdir),
    BDD.step("I run cchecker with {string} in at most {int} MiB and {int} seconds", &run_bounded),
    BDD.step("I run cchecker in its folder with {string}", &run_in_folder),
    BDD.step("I run cchecker in its folder with {string} in at most {int} MiB and {int} seconds", &run_in_bounded),
    BDD.step("I run cchecker in its folder {string} with {string}", &run_in_subfolder),
    BDD.step("the folder {string} is empty", &folder_empty),
    BDD.step("clang dumps the AST of {string} with CCHECKER_AST", &dump_ast),
    BDD.step("clang preprocesses {string}", &preprocess),
    BDD.step("clang dumps the JSON AST of {string}", &dump_json_ast),
    BDD.step("the dump is larger than 1 MiB", &dump_is_large),
    BDD.step("the exit code is {int}", &exit_code_is),
    BDD.step("the output includes:", &output_includes),
    BDD.step("the output does not include:", &output_excludes),
    BDD.step("the output includes once:", &output_includes_once),
    BDD.step("the errors include:", &errors_include),
    BDD.step("the errors do not include:", &errors_exclude),
    BDD.step("the errors are not empty", &errors_not_empty),
    BDD.step("the errors include once:", &errors_include_once),
    BDD.step("the file {string} is removed", &remove_file),
    BDD.step("the file {string} includes:", &file_includes),
    BDD.step("the file {string} does not include:", &file_excludes),
    BDD.step("the file {string} exists", &file_exists),
    BDD.step("the file {string} does not exist", &file_missing),
    BDD.step("the process written in {string} has ended", &process_ended),
    BDD.step("cchecker finds the blocking function of {int} generated tables", &tables_hold),
    BDD.step("cchecker finds the blocking function of {int} generated tables, batch {int}", &tables_hold),
    BDD.step("cchecker finds nothing in {int} generated tables of a function that does not block", &tables_clean),
    BDD.step(
      "cchecker finds nothing in {int} generated tables of a function that does not block, batch {int}",
      &tables_clean,
    ),
    BDD.step("the lock walk agrees with the oracle on {int} generated functions", &walks_agree),
    BDD.step("the lock walk agrees with the oracle on {int} generated functions, batch {int}", &walks_agree),
    BDD.step("suppressions agree with the rule on {int} generated files", &suppressions_agree),
    BDD.step("suppressions agree with the rule on {int} generated files, batch {int}", &suppressions_agree),
    BDD.step("every suppression is unused in {int} generated files with nothing to suppress", &nothing_suppressed),
    BDD.step(
      "every suppression is unused in {int} generated files with nothing to suppress, batch {int}",
      &nothing_suppressed,
    ),
    BDD.step(
      "the seeds derived for batches {int} to {int} from {int} are distinct and replay by their printed seed",
      &batch_seeds_hold,
    ),
  ])
end

def write_file(ctx: BDD.Context, args: List[String]) -> BDD.Context = write_text(ctx, args[0], BDD.doc_string(ctx))

# A large file, which a doc string would not hold: ITEMS in the doc string is the text repeated. One write takes
# at most 1 MiB of text, so the items are appended in parts.
def write_generated(ctx: BDD.Context, args: List[String]) -> BDD.Context
  parts = BDD.doc_string(ctx).split("ITEMS")
  return BDD.assert(ctx, false, "the doc string holds ITEMS #{parts.size - 1} times, not once") if parts.size != 2

  written = write_text(ctx, args[0], parts[0])
  path = Path.join([SPECS, folder_of(written), args[0]]).unwrap!
  left = args[1].to_i!
  per_write = 500_000 / (args[2].size + 1)
  while left > 0
    count = per_write
    if left < count
      count = left
    end

    written = check(written, File.append_text(path, args[2] * count))
    left -= count
  end

  check(written, File.append_text(path, parts[1]))
end

# The file is in the folder of the scenario, in a subfolder of it when the name has one.
def write_text(ctx: BDD.Context, name: String, text: String) -> BDD.Context
  started = ensure_folder(ctx)
  path = Path.join([SPECS, folder_of(started), name]).unwrap!
  made = check(started, Dir.mkdir(Paths.parent(path)))
  check(made, File.write_text(path, text))
end

# A folder made as cchecker makes its folder of dumps (mode 0700), or with the usual mode, with one empty file in it.
def make_private_folder(ctx: BDD.Context, args: List[String]) -> BDD.Context = make_folder_with(ctx, args, true)

def make_open_folder(ctx: BDD.Context, args: List[String]) -> BDD.Context = make_folder_with(ctx, args, false)

def make_folder_with(ctx: BDD.Context, args: List[String], private: Bool) -> BDD.Context
  started = ensure_folder(ctx)
  path = host_path(started, args[0])
  made = check(started, Dir.mkdir(Paths.parent(path)))
  if private
    made = check(made, Dir.mkdir_private(path))
  else
    made = check(made, Dir.mkdir(path))
  end

  check(made, File.write_text("#{path}/#{args[1]}", ""))
end

# $DIR in the words is the folder of the scenario. The words are split at spaces: no argument here has one.
def run_cchecker(ctx: BDD.Context, args: List[String]) -> BDD.Context
  words = args[0].replace("$DIR", folder_of(ctx)).split(" ").select do |word| word != "" end
  run_program(ctx, "agentica", [PROGRAM].concat(words))
end

# The run under `ulimit -v`, which its compilers inherit: a run that needs more memory fails (its exit code is not the
# one the scenario expects) instead of taking the machine's. A run that takes longer than its seconds fails the step.
# `ulimit -v` bounds the virtual size, not the peak RSS, and works as meant on Linux only.
def run_bounded(ctx: BDD.Context, args: List[String]) -> BDD.Context
  words = args[0].replace("$DIR", folder_of(ctx)).split(" ").select do |word| word != "" end
  limit = args[1].to_i! * 1024
  script = "ulimit -v #{limit} && exec agentica \"$@\""
  started = Time.monotonic_ms()
  ran = run_program(ctx, "sh", ["-c", script, "sh", PROGRAM].concat(words))
  elapsed = Time.monotonic_ms() - started
  BDD.assert(ran, elapsed <= args[2].to_i! * 1000, "the run took #{elapsed} ms")
end

# `run_bounded` in the folder of the scenario, for a run of its compile database.
def run_in_bounded(ctx: BDD.Context, args: List[String]) -> BDD.Context
  started = ensure_folder(ctx)
  program = Path.resolve(Path.join([SPECS, PROGRAM]).unwrap!).unwrap!
  words = args[0].split(" ").select do |word| word != "" end
  script = "ulimit -v #{args[1].to_i! * 1024} && exec agentica \"$@\""
  at = Time.monotonic_ms()
  folder = "#{SPECS}/#{folder_of(started)}"
  ran = run_program(started, "sh", ["-c", script, "sh", program].concat(words), {}, folder)
  elapsed = Time.monotonic_ms() - at
  BDD.assert(ran, elapsed <= args[2].to_i! * 1000, "the run took #{elapsed} ms")
end

# A run whose project folder is the folder of the scenario, for the settings files that cchecker looks for there.
def run_in_folder(ctx: BDD.Context, args: List[String]) -> BDD.Context = run_in(ctx, ".", args[0])

# The same in a subfolder of the folder of the scenario, for a file outside the project folder.
def run_in_subfolder(ctx: BDD.Context, args: List[String]) -> BDD.Context = run_in(ctx, args[0], args[1])

def run_in(ctx: BDD.Context, sub: String, line: String) -> BDD.Context
  started = ensure_folder(ctx)
  program = Path.resolve(Path.join([SPECS, PROGRAM]).unwrap!).unwrap!
  words = line.split(" ").select do |word| word != "" end
  run_program(started, "agentica", [program].concat(words), {}, "#{SPECS}/#{folder_of(started)}/#{sub}")
end

# TMPDIR is the folder, made empty first, where the run writes its AST dumps.
def run_with_tmpdir(ctx: BDD.Context, args: List[String]) -> BDD.Context
  started = ensure_folder(ctx)
  folder = args[1].replace("$DIR", folder_of(started))
  made = check(started, Dir.mkdir("#{SPECS}/#{folder}"))
  words = args[0].replace("$DIR", folder_of(made)).split(" ").select do |word| word != "" end
  run_program(made, "agentica", [PROGRAM].concat(words), {"TMPDIR": folder})
end

def folder_empty(ctx: BDD.Context, args: List[String]) -> BDD.Context
  path = host_path(ctx, args[0])
  case Dir.list(path)
    ok(names) -> BDD.assert(ctx, names.empty?, "#{path} holds #{names.join(", ")}")
    error(message) -> BDD.assert(ctx, false, "#{message}")
  end
end

# The text dump with CCHECKER_AST, the define the rules dump uses (the rules read the JSON dump; the text shows
# the marks).
def dump_ast(ctx: BDD.Context, args: List[String]) -> BDD.Context
  run_program(ctx, "clang", ["-w", "-DCCHECKER_AST", "-Xclang", "-ast-dump", "-fsyntax-only", "-I../include", args[0]])
end

# What a normal build of a project sees: no CCHECKER_AST.
def preprocess(ctx: BDD.Context, args: List[String]) -> BDD.Context
  run_program(ctx, "clang", ["-E", "-I../include", args[0]])
end

# The JSON dump as the rules tool asks for it, to show that a fixture is larger than what `Process.output` holds.
def dump_json_ast(ctx: BDD.Context, args: List[String]) -> BDD.Context
  run_program(ctx, "clang", ["-Xclang", "-ast-dump=json", "-fsyntax-only", "-I../include", args[0]])
end

def dump_is_large(ctx: BDD.Context, args: List[String]) -> BDD.Context
  truncated = JSON.bool(BDD.get(ctx, "truncated").unwrap!).unwrap!
  BDD.assert(ctx, truncated, "the output of the dump is 1 MiB or less")
end

# Runs a program in specs/, or in `folder`, and keeps its exit code and output for the steps that check them.
def run_program(
  ctx: BDD.Context,
  program: String,
  args: List[String],
  env: Map[String, String] = {},
  folder: String = SPECS,
) -> BDD.Context
  process = Process.spawn_captured(program, args, Process.Options(timeout_ms: RUN_MS, chdir: folder, env: env)).unwrap!
  output = Process.output(process, RUN_MS).unwrap!
  code = Process.wait(process, RUN_MS).unwrap!
  Process.close(process)
  (
    ctx
    |> BDD.set("code", JSON.from(code))
    |> BDD.set("stdout", JSON.from(output.stdout))
    |> BDD.set("stderr", JSON.from(output.stderr))
    |> BDD.set("truncated", JSON.from(output.truncated))
  )
end

def exit_code_is(ctx: BDD.Context, args: List[String]) -> BDD.Context
  code = JSON.int(BDD.get(ctx, "code").unwrap!).unwrap!
  BDD.assert(ctx, code == args[0].to_i!, "exit code #{code}, stderr: #{text(ctx, "stderr")}")
end

# $DIR in the text is the folder of the scenario, as the report shows it (on standard error too).
def output_includes(ctx: BDD.Context, args: List[String]) -> BDD.Context
  expected = BDD.doc_string(ctx).strip.replace("$DIR", folder_of(ctx))
  shown = text(ctx, "stdout")
  BDD.assert(ctx, shown.include?(expected), "the output does not include #{expected}: #{shown}")
end

def output_excludes(ctx: BDD.Context, args: List[String]) -> BDD.Context
  unwanted = BDD.doc_string(ctx).strip.replace("$DIR", folder_of(ctx))
  shown = text(ctx, "stdout")
  BDD.assert(ctx, not shown.include?(unwanted), "the output includes #{unwanted}: #{shown}")
end

def errors_include(ctx: BDD.Context, args: List[String]) -> BDD.Context
  expected = BDD.doc_string(ctx).strip.replace("$DIR", folder_of(ctx))
  shown = text(ctx, "stderr")
  BDD.assert(ctx, shown.include?(expected), "the errors do not include #{expected}: #{shown}")
end

def errors_not_empty(ctx: BDD.Context, args: List[String]) -> BDD.Context
  BDD.assert(ctx, text(ctx, "stderr").strip != "", "the errors are empty")
end

def errors_exclude(ctx: BDD.Context, args: List[String]) -> BDD.Context
  unexpected = BDD.doc_string(ctx).strip.replace("$DIR", folder_of(ctx))
  shown = text(ctx, "stderr")
  BDD.assert(ctx, not shown.include?(unexpected), "the errors include #{unexpected}: #{shown}")
end

def errors_include_once(ctx: BDD.Context, args: List[String]) -> BDD.Context = included_once(ctx, "stderr", "errors")

def output_includes_once(ctx: BDD.Context, args: List[String]) -> BDD.Context = included_once(ctx, "stdout", "output")

# Whether the stream of the run holds the doc string exactly once; `word` names the stream in the message.
def included_once(ctx: BDD.Context, stream: String, word: String) -> BDD.Context
  expected = BDD.doc_string(ctx).strip.replace("$DIR", folder_of(ctx))
  shown = text(ctx, stream)
  times = shown.split(expected).size - 1
  BDD.assert(ctx, times == 1, "the #{word} include #{expected} #{times} times: #{shown}")
end

def remove_file(ctx: BDD.Context, args: List[String]) -> BDD.Context = check(ctx, Path.remove(host_path(ctx, args[0])))

def file_includes(ctx: BDD.Context, args: List[String]) -> BDD.Context
  path = host_path(ctx, args[0])
  expected = BDD.doc_string(ctx).strip
  held = File.read_text(path).unwrap_or("")
  BDD.assert(ctx, held.include?(expected), "#{path} does not include #{expected}: #{held}")
end

def file_excludes(ctx: BDD.Context, args: List[String]) -> BDD.Context
  path = host_path(ctx, args[0])
  unwanted = BDD.doc_string(ctx).strip
  held = File.read_text(path).unwrap_or("")
  BDD.assert(ctx, not held.include?(unwanted), "#{path} includes #{unwanted}: #{held}")
end

def file_exists(ctx: BDD.Context, args: List[String]) -> BDD.Context
  path = host_path(ctx, args[0])
  BDD.assert(ctx, File.stat(path).ok?, "#{path} does not exist")
end

def file_missing(ctx: BDD.Context, args: List[String]) -> BDD.Context
  path = host_path(ctx, args[0])
  BDD.assert(ctx, not File.stat(path).ok?, "#{path} exists")
end

# The file holds the pid of a process the tool started, so it must be there and hold a number: a missing or stale file
# would pass for a process that ended. A killed process is gone from /proc once its parent or init has reaped it; in a
# container nothing may reap it, and it stays as a zombie, which has ended too.
def process_ended(ctx: BDD.Context, args: List[String]) -> BDD.Context
  path = host_path(ctx, args[0])
  text = File.read_text(path).unwrap_or("").strip
  found = BDD.assert(ctx, text.to_i.ok?, "#{path} does not hold a pid: #{text}")
  BDD.assert(found, ended_within?(text, PROCESS_END_MS), "process #{text} is still running")
end

# Polls every PROCESS_POLL_MS until the process has ended or `limit_ms` has passed, so a step waits only as long as the
# process needs to go away.
def ended_within?(pid: String, limit_ms: Int) -> Bool
  deadline = Time.now_ms() + limit_ms
  while not ended?(pid)
    return false if Time.now_ms() >= deadline

    Task.sleep(PROCESS_POLL_MS)
  end

  true
end

def ended?(pid: String) -> Bool
  case File.read_text("/proc/#{pid}/status")
    ok(status) -> status.include?("State:\tZ")
    error(_) -> true
  end
end

# A path of a step is relative to specs/, $DIR is the folder of the scenario and $PID the pid of the steps, a process
# that runs as long as the scenario.
def host_path(ctx: BDD.Context, path: String) -> String
  "#{SPECS}/#{path.replace("$DIR", folder_of(ctx)).replace("$PID", "#{System.pid()}")}"
end

def text(ctx: BDD.Context, name: String) -> String = JSON.string(BDD.get(ctx, name).unwrap!).unwrap!

def folder_of(ctx: BDD.Context) -> String
  case BDD.get(ctx, "folder")
    ok(value) -> JSON.string(value).unwrap!
    error(_) -> SCRATCH
  end
end

def ensure_folder(ctx: BDD.Context) -> BDD.Context
  return ctx if BDD.get(ctx, "folder").ok?

  folder = "#{SCRATCH}/#{System.pid()}-#{Time.now_ms()}"
  made = check(ctx, Dir.mkdir("#{SPECS}/#{folder}"))
  (
    made
    |> BDD.set("folder", JSON.from(folder))
    |> BDD.after(&remove_folder)
  )
end

def remove_folder(ctx: BDD.Context) -> Result[Void] = Path.remove("#{SPECS}/#{folder_of(ctx)}")

# Fails the step with the error of a file operation.
def check(ctx: BDD.Context, result: Result[Void]) -> BDD.Context
  case result
    ok(_) -> ctx
    error(message) -> BDD.assert(ctx, false, "#{message}")
  end
end

def tables_hold(ctx: BDD.Context, args: List[String]) -> BDD.Context
  name = name_of(
    args,
    "A blocking function stored in a table is always found through it",
    "A blocking function stored in a table is always found through it, on many cases",
  )

  with_compiled(ctx, args[0].to_i!, prop_seed(), batch_of(args), name, &Props.scanner_keeps_paths)
end

def tables_clean(ctx: BDD.Context, args: List[String]) -> BDD.Context
  name = name_of(
    args,
    "A function stored in a table that does not block is never blamed",
    "A function stored in a table that does not block is never blamed, on many cases",
  )

  with_compiled(ctx, args[0].to_i!, prop_seed(), batch_of(args), name, &Props.scanner_blames_nothing)
end

def walks_agree(ctx: BDD.Context, args: List[String]) -> BDD.Context
  name = name_of(
    args,
    "The lock walk finds every path that leaves the lock held or releases it unheld, and only those",
    "The lock walk agrees with the oracle on many functions",
  )

  with_compiled(ctx, args[0].to_i!, prop_seed(), batch_of(args), name, &LockProps.walk_agrees)
end

def suppressions_agree(ctx: BDD.Context, args: List[String]) -> BDD.Context
  name = name_of(
    args,
    "Suppressions hold where the rule says: a trailing comment for its line, one alone for the next line too",
    "Suppressions agree with the rule on many files",
  )

  with_compiled(ctx, args[0].to_i!, prop_seed(), batch_of(args), name, &SuppressionProps.suppressions_agree)
end

def nothing_suppressed(ctx: BDD.Context, args: List[String]) -> BDD.Context
  name = name_of(
    args,
    "With nothing to suppress, every suppression is unused",
    "With nothing to suppress, every suppression is unused, on many files",
  )

  with_compiled(ctx, args[0].to_i!, prop_seed(), batch_of(args), name, &SuppressionProps.nothing_to_suppress)
end

# The batch of a property step: the second `{int}` when the step carries one (the rows of an outline), else 0.
def batch_of(args: List[String]) -> Int
  return args[1].to_i! if args.size > 1

  0
end

# The name that selects the scenario of a property step with `--only`: for a batch step, the row of its outline
# with its batch; else the scenario itself.
def name_of(args: List[String], fast: String, outline: String) -> String
  return "#{outline} (#{args[1]})" if args.size > 1

  fast
end

# The seed of a property step: CCHECKER_PROP_SEED when the run sets it, else a drawn seed, in the range `prop`
# draws for a `none` seed.
def prop_seed() -> Int
  seed: Optional[Int] = none
  case System.env(PROP_SEED)
    ok(value) -> seed = some(value.to_i!)
    error(_) -> seed = none
  end

  seed.unwrap_or(Random.int(0, 2147483647))
end

# The seed batch `batch` runs from, derived from `base` (the wiring of `with_compiled` goes through this): a
# mixed 32-bit seed, tagged above those bits with `batch + 1`, so the seed a failure prints (the derived one)
# replays its batch when it is given back as CCHECKER_PROP_SEED. A `base` that already carries the tag of
# `batch` is such a printed seed and stands.
def seed_for(base: Int, batch: Int) -> Int
  return base if base.shift_right(32) == batch + 1

  (batch + 1) * 4294967296 + mix_seed(base, batch)
end

# Spreads `seed` and `batch` over 32 bits, with the mixing of the seeds of `prop` offset by the batch: the
# batches of one base seed start from different seeds, and `prop` masks a seed to these bits in any case.
def mix_seed(seed: Int, batch: Int) -> Int
  x = (seed.bit_and(0xFFFFFFFF) + batch * 0x9E3779B1).bit_and(0xFFFFFFFF)
  x = (x.shift_right(16).bit_xor(x) * 0x45D9F3B).bit_and(0xFFFFFFFF)
  x = (x.shift_right(16).bit_xor(x) * 0x45D9F3B).bit_and(0xFFFFFFFF)
  x.shift_right(16).bit_xor(x)
end

# A law that records the seed it was called with, instead of running cchecker: for `batch_seeds_hold`, which
# reads it back with `seed_of`.
def record_seed(program: String, folder: String, runs: Int, seed: Optional[Int]) -> Result[Void]
  File.write_text("#{SPECS}/#{folder}/seed.txt", "#{seed.unwrap_or(-1)}")
end

# The seed a law was called with, recorded by `record_seed` in the folder of the scenario.
def seed_of(ctx: BDD.Context) -> Int = File.read_text("#{SPECS}/#{folder_of(ctx)}/seed.txt").unwrap_or("0").strip.to_i!

# The batches of one base seed do not re-run one another's cases, and the seed printed for a batch replays it:
# both through `with_compiled` itself, with `record_seed` for a law, so a wiring that bypasses `seed_for`
# fails here.
def batch_seeds_hold(ctx: BDD.Context, args: List[String]) -> BDD.Context
  first = args[0].to_i!
  seeds: List[Int] = []
  current = ctx
  batch = first
  while batch <= args[1].to_i!
    current = with_compiled(current, 1, args[2].to_i!, batch, "batch seeds", &record_seed)
    seeds = seeds.push(seed_of(current))
    batch += 1
  end

  distinct = true
  i = 0
  while i < seeds.size
    j = i + 1
    while j < seeds.size
      if seeds[i] == seeds[j]
        distinct = false
      end

      j += 1
    end

    i += 1
  end

  replays = true
  i = 0
  while i < seeds.size
    current = with_compiled(current, 1, seeds[i], first + i, "batch seeds", &record_seed)
    if seed_of(current) != seeds[i]
      replays = false
    end

    i += 1
  end

  BDD.assert(current, distinct and replays, "the seeds of batches #{first} to #{args[1]} from #{args[2]}: #{seeds}")
end

# cchecker is compiled once into the folder of the scenario, so that each generated case is one short run.
def with_compiled(
  ctx: BDD.Context,
  runs: Int,
  base_seed: Int,
  batch: Int,
  name: String,
  law: Fn[String, String, Int, Optional[Int], Result[Void]],
) -> BDD.Context
  started = ensure_folder(ctx)
  program = "#{folder_of(started)}/cchecker.agcb"
  compiled = run_program(started, "agentica", ["compile", PROGRAM, "-o", program])
  if JSON.int(BDD.get(compiled, "code").unwrap!).unwrap! != 0
    return BDD.assert(compiled, false, "cannot compile cchecker: #{text(compiled, "stderr")}")
  end

  held = law.call(program, folder_of(compiled), runs, some(seed_for(base_seed, batch)))
  replay = "replay it with #{PROP_SEED}=<the seed above> agentica test --only \"#{name}\" specs/properties.feature"
  BDD.assert(compiled, held.ok?, "#{held.message}\n#{replay}")
end

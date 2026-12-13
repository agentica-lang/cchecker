## The lock rules on the paths of each function: a lock that a function takes is released on every path that returns,
## and a lock that it releases is one it holds. The set of a CC_PAIR is a lock too, which its restore releases; a
## restore with no set before it is a finding in a function that calls the set, and does nothing in one that does not.
## The body of a set with its own CC_PAIR is how the pair works, and may leave another pair set for its caller, except
## on a return of an error value, after which the caller does not restore. A function with CC_ACQUIRES or CC_RELEASES
## is a helper that takes or drops a lock for its callers: its body is how the lock works (a count of nested takes, a
## spin before the wait), and the rules trust it and check its callers. So is one with CC_ACQUIRES_IF, CC_RELEASES_IF
## or CC_TRIES, which does so on one side only: its callers take the side of its flag or of its result.
##
## The walk follows the graph of `Flow` in breadth, with the state of each path: how many times it took each lock less
## the times it released it, and the value of the conditions it went through that the function tests twice (`if
## (locked) lock(); ... if (locked) unlock();`), so a path that would need a condition to be true and false is not
## followed. A write to a variable forgets the conditions that read it. A call that may jump out (CC_MAY_JUMP) is also
## a way out of the function, with the locks held before it, and so is one that always jumps (CC_JUMPS), where the path
## ends. A lock that the function takes and releases only through helpers marked CC_JUMP_RELEASES (or `[assume]
## jump_releases`) is one that the catcher of the jump gives back: a jump does not check it, a return does.

import Effects from "effects"
import {Finding, IncompleteFunction} from "findings"
import Flow from "flow"
import {Body, Event, Fact, Lock, Mark, Site} from "flow"
import Held from "held"
import Known from "known"
import {Function, PAIR_MARK, Section, Unit} from "unit"

## The code of a path that returns with a lock that the function took.
NOT_RELEASED = "CC-PATH-LOCK-NOT-RELEASED"

## The code of a path that releases a lock that the function did not take.
NOT_HELD = "CC-PATH-LOCK-NOT-HELD"

## The code of a path that returns after a call of the set of a CC_PAIR and no call of its restore.
PAIR_NOT_RESTORED = "CC-PATH-PAIR-NOT-RESTORED"

## The code of a path that calls the restore of a CC_PAIR with no call of its set before it, in a function that calls
## the set on some path.
PAIR_NOT_SET = "CC-PATH-PAIR-NOT-SET"

## The findings of the lock rules, and the functions with more paths than the walk follows with their conditions
## (their findings are those of the paths it went through, or of a walk that does not know the conditions). `sections` are the calls made while a lock is held, in every function that
## takes or releases one, helpers included, and `partial` the classes whose sections are not all known: those of the
## functions whose paths the walk did not all go through, and those of a lock that a function returns or jumps out
## with, or releases without holding it (a helper: one its marks do not name), as its caller holds the lock across code
## that no walk sees. A lock of a class that the inference cannot trust (`section_class`) is "" in both, and a take of
## a lock that no text names (`unnamed` of a call) puts "" in `partial`.
struct Checked
  findings: List[Finding]
  incomplete: List[IncompleteFunction]
  sections: List[Section] = []
  partial: List[String] = []
end

## Returns the findings of the lock rules on the functions of the units. A function defined in several units (a static
## inline function of a header) is checked once. `owned` names the pointer fields and globals that point to a mutex of
## their own (`[assume] owned_locks`): a lock through one keeps its class in the sections.
def check(units: List[Unit], owned: List[String] = []) -> Checked
  graph = Effects.graph_of(units)
  rules = Held.rules_of(units, graph)
  functions: Map[String, Function] = {}
  for function in graph.functions.values
    functions = functions.put(function.key, function)
  end

  owning = Set.new(owned)
  done: Set[String] = Set.new([])
  findings: List[Finding] = []
  incomplete: List[IncompleteFunction] = []
  sections: List[Section] = []
  partial: Set[String] = Set.new([])
  for unit in units
    for body in unit.bodies
      if not done.include?(body.key) and unnamed?(body)
        partial = partial.add("")
      end

      if not done.include?(body.key) and not locks_of(body).empty?
        # The body of a helper is how its lock works, so its findings are not kept; what it calls after it takes the
        # lock is still a section of that lock.
        helper = helper?(functions.get(body.key))
        walk = checked(body, functions, rules, owning)
        sections = sections.concat(walk.sections.values)
        locks = locks_of(body)
        if not walk.complete
          partial = partial.union(Set.new(locks.values.map do |lock| section_class(lock, owning) end))
        end

        # A lock left to the caller is held (or was) across code that no walk reads; a helper may do so with the
        # locks of its own marks only.
        own = annotated_keys(body, functions.get(body.key))
        left = unbalanced(walk.findings).select do |key| not own.include?(key) end
        partial = partial.union(
          Set.new(left.map do |key| section_class(locks.get(key).unwrap_or(Lock(key: key, shown: key)), owning) end),
        )

        if not helper
          findings = findings.concat(walk.findings.values)
          if not walk.complete or not walk.exact
            incomplete = incomplete.push(IncompleteFunction(file: body.file, line: body.line, function: body.name))
          end
        end
      end

      done = done.add(body.key)
    end
  end

  Checked(findings: findings, incomplete: incomplete, sections: sections, partial: partial.to_a)
end

## Returns the conditions that the function tests, or sets (a constant written to a variable, the result of a trylock
## kept in one), in two places or more: only those can make a path impossible. A test or a kept result counts by its
## side where the value is true, a constant or a `case` label by its one node.
def tracked_of(body: Body) -> Set[String]
  seen: Set[String] = Set.new([])
  twice: Set[String] = Set.new([])
  for node in body.nodes
    case node.event
      Event.Branch(fact) ->
        if fact.text != "" and (fact.value or fact.single)
          if seen.include?(fact.text)
            twice = twice.add(fact.text)
          end

          seen = seen.add(fact.text)
        end

      _ -> next
    end
  end

  twice
end

## Returns the nodes of the failure side of a lock call that fails only on an error (`Fact.if_tested`, `ret =
## pthread_mutex_lock(&m)`) from which a test of the result can come before a new value of the variable: a path goes
## to such a side only there. A test is a condition in the code, not a fact that a write made (`Fact.written`), and a
## test of the variable before the call, or after a new value, is not one of its result.
def tested_after(body: Body) -> Set[Int]
  tested: Set[String] = Set.new([])
  results: Set[String] = Set.new([])
  failing: List[Int] = []
  for at in 0...body.nodes.size
    case body.nodes[at].event
      Event.Branch(fact) ->
        if fact.text != "" and not fact.written
          tested = tested.add(fact.text)
        end

        if fact.if_tested
          failing = failing.push(at)
          results = results.add(fact.text)
        end

      _ -> next
    end
  end

  # Only the tests of a lock result are followed: the liveness pass grows with the texts it tracks.
  tested = tested.intersection(results)
  found: Set[Int] = Set.new([])
  return found if tested.empty?

  live = live_facts(body, tested, roots_of(body))
  for at in failing
    node = body.nodes[at]
    text = case node.event
      Event.Branch(fact) -> fact.text
      _ -> ""
    end

    if node.next.any? do |after| live.get(after, Set.new([])).include?(text) end
      found = found.add(at)
    end
  end

  found
end

## Returns a finding at the function, with its path cut to the first and the last steps when it is long.
def located(body: Body, code: String, message: String, path: List[String]) -> Finding
  texts = path
  if texts.size > MAX_PATH
    texts = texts.take(MAX_PATH / 2).push("...").concat(texts.drop(texts.size - MAX_PATH / 2))
  end

  Finding(
    code: code,
    tool: Effects.TOOL,
    file: body.file,
    line: body.line,
    column: body.column,
    message: message,
    path: texts,
  )
end

## Returns the variables each condition reads, so a write to one of them forgets the condition.
def roots_of(body: Body) -> Map[String, List[String]]
  roots: Map[String, List[String]] = {}
  for node in body.nodes
    case node.event
      Event.Branch(fact) -> roots = roots.put(fact.text, fact.roots)
      _ -> next
    end
  end

  roots
end

## Returns the known conditions without those that read one of `names`, which a path just wrote.
def forgotten(facts: Map[String, Bool], roots: Map[String, List[String]], names: List[String]) -> Map[String, Bool]
  facts.select do |text, _value| not roots.get(text, []).any? do |root| names.include?(root) end end
end

## Returns the known conditions that are still in `live`, the ones a later path can read.
def kept(facts: Map[String, Bool], live: Set[String]) -> Map[String, Bool]
  return facts if facts.empty?

  return facts if facts.keys.all? do |text| live.include?(text) end

  facts.select do |text, _value| live.include?(text) end
end

## Returns, for each node, the tracked conditions that a path from it can still test before a write to a variable of
## theirs: the only known values that can still make a path impossible. The walks drop the others from their state, so
## that two paths that differ in a condition that is not read again are one. A node not in the map has none.
def live_facts(body: Body, tracked: Set[String], roots: Map[String, List[String]]) -> Map[Int, Set[String]]
  live: Map[Int, Set[String]] = {}
  return live if tracked.empty?

  nodes = body.nodes
  before: Map[Int, List[Int]] = {}
  for at in 0...nodes.size
    for after in nodes[at].next
      before = before.put(after, before.get(after, []).push(at))
    end
  end

  # Backwards from every node: a set only grows, so a node is read again only when its size changed.
  queue = (0...nodes.size).to_a.reverse
  i = 0
  while i < queue.size
    at = queue[i]
    i += 1
    reads: Set[String] = Set.new([])
    for after in nodes[at].next
      reads = reads.union(live.get(after, Set.new([])))
    end

    reads = read_before(nodes[at].event, reads, tracked, roots)

    if reads.size != live.get(at, Set.new([])).size
      live = live.put(at, reads)
      queue = queue.concat(before.get(at, []))
    end
  end

  live
end

## Returns whether a call never comes back: by its type or name, or by a CC_NORETURN on the function.
def stops?(site: Site, functions: Map[String, Function]) -> Bool
  looked_up = functions.get(site.key).map do |f| f.noreturn end
  noreturn = looked_up.unwrap_or(false)
  site.stops or noreturn
end

## Returns whether a call may jump out of its caller (CC_MAY_JUMP, `[assume] may_jump`, CC_JUMPS, `[assume] jumps`):
## the call is a way out of the caller. When it also never comes back (`stops?`), the jump is its only way out and the
## path ends there; otherwise the path goes on after the call too.
def jumps?(site: Site, functions: Map[String, Function]) -> Bool
  looked_up = functions.get(site.key).map do |f| f.marks end
  marks = looked_up.unwrap_or([])
  marks.include?(Effects.MAY_JUMP) or marks.include?(Effects.JUMPS)
end

## Returns the step that ends a path at a call that jumps out of the caller: `jumps in` for a call that never comes
## back (`stops`), `may jump in` for one that may also return. An inferred jump names its chain of calls, the first
## MAX_VIA of them (`may jump in path_of (as_string, wrong_tag)`); for a function that never returns it says so, as
## the inference shows only that it may jump (`may jump in bad_signature (fail), never returns`).
def jump_text(site: Site, stops: Bool, functions: Map[String, Function]) -> String
  at = "#{site.line}:#{site.column}"
  looked_up = functions.get(site.key).map do |f| f.via end
  via = looked_up.unwrap_or([])
  return "#{at} jumps in #{site.name}" if via.empty? and stops

  return "#{at} may jump in #{site.name}" if via.empty?

  shown = via.take(MAX_VIA)
  if via.size > MAX_VIA
    shown = shown.push("...")
  end

  text = "#{at} may jump in #{site.name} (#{shown.join(", ")})"
  return "#{text}, never returns" if stops

  text
end

## Returns the `source` of a finding at a call that jumps: the flag of the inference when the jump is inferred.
def jump_source(site: Site, functions: Map[String, Function]) -> String
  looked_up = functions.get(site.key).map do |f| not f.via.empty? end
  inferred = looked_up.unwrap_or(false)
  return Known.JUMP_CALLERS_FLAG if inferred

  ""
end

## Returns the word of the value of a condition on a step of a path: that of the test as the code wrote it.
def truth(fact: Fact) -> String
  return fact.word if fact.word != ""

  return "true" if fact.value

  "false"
end

private

# A lock taken or released more times than this on one path counts as this many (and a take past it clamps the
# lock, see State), so a loop ends.
MAX_COUNT = 2

# The states the walk of one function may visit, with the conditions and then without them. A function with more
# paths than this is walked again without its conditions, which may follow paths that cannot happen, and is counted
# (`Checked.incomplete`); with more paths than this again, it is checked on those it went through only.
MAX_STATES = 200_000

# The most steps of a path a finding shows: the first ones and the last ones.
MAX_PATH = 24

# The most functions of the chain of an inferred jump that its step names.
MAX_VIA = 3

# The marks of a helper that takes or releases a lock for its callers: its body is how the lock works.
HELPER_MARKS = ["acquires", "releases", "acquires_if", "releases_if", "tries"]

# The state of a path: for each lock key, the takes less the releases, and the known value of each tracked condition.
struct State
  held: Map[String, Int]
  facts: Map[String, Bool]
  # The locks taken more than MAX_COUNT times on the path: their count is a floor, so a restore at zero is no
  # finding, a lock at zero still owes a release (with_exit), and a pair restore at zero counts past it, paying
  # the clamped take. A release lost at the floor count -MAX_COUNT clears the mark.
  clamped: Set[String]
end

# One step of a path, as the finding shows it, and the key and the text of the lock it took (`took`) or released (""
# for none), or that a kept trylock did not take (`failed`), where a path that releases it after starts.
struct Step
  text: String
  lock: String = ""
  shown: String = ""
  took: Bool = false
  failed: Bool = false
end

struct Item
  node: Int
  state: State
  path: List[Step]
end

# What a node does to a path: it goes on with a new state, it ends with this path (a return), or it stops (a call
# that does not come back, or a condition that the path already knows is the other way).
enum Moved
  Went(Item)
  Ended(List[Step])
  Stopped
end

# What the walk of one function reads: the merged functions of the project, the rules on held locks, the conditions it
# tracks, the variables they read and where they are read again, the locks of its calls by key, and the keys of its
# own CC_NO_SYSCALL_UNDER(lock).
struct Walker
  body: Body
  functions: Map[String, Function]
  rules: Held.Rules
  tracked: Set[String]
  # The failure sides of lock calls whose result a test reads after them (`tested_after`).
  reached: Set[Int]
  roots: Map[String, List[String]]
  # The tracked conditions that each node can still read (`live_facts`); the state keeps no other.
  live: Map[Int, Set[String]]
  locks: Map[String, Lock]
  quiet: Set[String]
  # The keys of the pairs whose set the function calls on some path.
  sets: Set[String]
  # Whether the function is the set of its own CC_PAIR, whose successful returns may leave another pair set.
  own_set: Bool
  # The keys of the locks that the catcher of a jump gives back (`caught_of`), which a jump does not check.
  caught: Set[String]
  # The pointer fields and globals of `[assume] owned_locks`, whose locks keep their class (`section_class`).
  owned: Set[String]
end

# What a walk found: the findings by code and lock key, the calls made while a lock is held (by class and place),
# whether it went through every path, and whether it knew its conditions (`exact`).
struct Walk
  findings: Map[String, Finding]
  complete: Bool
  sections: Map[String, Section] = {}
  exact: Bool = true
end

# Whether a function takes or releases a lock for its callers, always or on one side (HELPER_MARKS).
def helper?(function: Optional[Function]) -> Bool
  looked_up = function.map do |f| f.marks end
  marks = looked_up.unwrap_or([])
  marks.any? do |mark| HELPER_MARKS.any? do |word| mark.start_with?("#{word}(") end end
end

# The findings of one function: with the conditions it tests twice, or without them when there are too many paths.
def checked(body: Body, functions: Map[String, Function], rules: Held.Rules, owned: Set[String]) -> Walk
  looked_up = functions.get(body.key).map do |f| f.marks end
  marks = looked_up.unwrap_or([])
  tracked = tracked_of(body)
  roots = roots_of(body)
  walker = Walker(
    body: body,
    functions: functions,
    rules: rules,
    tracked: tracked,
    reached: tested_after(body),
    roots: roots,
    live: live_facts(body, tracked, roots),
    locks: locks_of(body),
    quiet: Set.new(marks.flat_map(&quiet_keys)),
    sets: sets_of(body),
    own_set: pair_set?(body.name, marks),
    caught: caught_of(body, functions),
    owned: owned,
  )

  walk = walked(walker)
  if not walk.complete
    walk = walked(walker.with(tracked: Set.new([]), live: {})).with(exact: false)
  end

  walk
end

# Whether a function is the set of a CC_PAIR on its own declaration: `pair(name, ...)`.
def pair_set?(name: String, marks: List[String]) -> Bool
  marks.any? do |mark| mark.start_with?("#{PAIR_MARK}#{name},") end
end

# The keys of the locks of a mark `no_syscall_under(a, b)` of the function itself.
def quiet_keys(mark: String) -> List[String]
  prefix = "no_syscall_under("
  return [] if not mark.start_with?(prefix) or not mark.end_with?(")")

  inside = mark.slice(prefix.length, mark.length - prefix.length - 1)
  stripped = inside.split(",").map do |text| text.strip end
  named = stripped.select do |text| text != "" end
  named.map(&Flow.key_of)
end

# The locks that the calls of a function take, release or wait on, by key.
def locks_of(body: Body) -> Map[String, Lock]
  locks: Map[String, Lock] = {}
  for node in body.nodes
    case node.event
      Event.Call(site) ->
        for lock in site.takes.concat(site.drops).concat(site.waits)
          if not locks.key?(lock.key) or locks[lock.key].class == ""
            locks = locks.put(lock.key, lock)
          end
        end

      _ -> next
    end
  end

  locks
end

# The keys of the locks that the catcher of a jump gives back: those that the body takes or releases only through calls
# of functions marked CC_JUMP_RELEASES (or `[assume] jump_releases`). A lock that one call takes another way, such as
# `pthread_mutex_lock`, is not one the catcher knows, so the jumps still check it. The set of a CC_PAIR is never
# caught: the mark is about locks. A wait (`pthread_cond_wait`) gives the lock back and takes it again before it
# returns, so it does not change who holds the lock at a jump. Keys are texts: a lock spelled two ways (`&p->mu` for a
# local `p = q`) is two keys, and each must go through the marked helpers alone to be caught; a return that takes one
# and releases the other is a finding on both, as without the mark.
def caught_of(body: Body, functions: Map[String, Function]) -> Set[String]
  caught: Set[String] = Set.new([])
  other: Set[String] = Set.new([])
  for node in body.nodes
    case node.event
      Event.Call(site) ->
        looked_up = functions.get(site.key).map do |f| f.marks end
        marks = looked_up.unwrap_or([])
        for lock in site.takes.concat(site.drops)
          if marks.include?(Effects.JUMP_RELEASES) and lock.pair == ""
            caught = caught.add(lock.key)
          else
            other = other.add(lock.key)
          end
        end

      _ -> next
    end
  end

  caught.difference(other)
end

# The keys of the pairs whose set the body calls.
def sets_of(body: Body) -> Set[String]
  keys: Set[String] = Set.new([])
  for node in body.nodes
    case node.event
      Event.Call(site) ->
        for lock in site.takes
          if lock.pair != ""
            keys = keys.add(lock.key)
          end
        end

      _ -> next
    end
  end

  keys
end

def walked(walker: Walker) -> Walk
  body = walker.body
  queue = [Item(node: 0, state: State(held: {}, facts: {}, clamped: Set.new([])), path: [])]
  visited: Set[String] = Set.new([])
  unread: Set[String] = Set.new([])
  found: Map[String, Finding] = {}
  sections: Map[String, Section] = {}
  i = 0
  while i < queue.size
    return Walk(findings: found, complete: false, sections: sections) if i >= MAX_STATES

    item = queue[i]
    i += 1
    node = body.nodes[item.node]
    sections = with_sections(sections, walker, item, node.event)
    found = with_breaches(found, walker, item, node.event)
    found = with_jump(found, walker, item, node.event)
    case stepped(walker, node.event, item)
      Moved.Ended(path) -> found = with_exit(found, walker, item.state, path, failed?(node.event))
      Moved.Stopped -> next
      Moved.Went(moved) ->
        for after in node.next
          next_state = moved.state.with(facts: kept(moved.state.facts, walker.live.get(after, unread)))
          seen = "#{after}|#{encoded(next_state)}"
          if not visited.include?(seen)
            visited = visited.add(seen)
            queue = queue.push(moved.with(node: after, state: next_state))
          end
        end
    end
  end

  Walk(findings: found, complete: true, sections: sections)
end

# The keys of the locks of a function's CC_ACQUIRES and CC_RELEASES in the names of the parameters of its body, or,
# when the unit of the body did not see the marked prototype, as its marks write them (`Held.stop_keys` does the same).
def annotated_keys(body: Body, function: Optional[Function]) -> Set[String]
  if not body.acquires.empty? or not body.releases.empty?
    return Set.new(body.acquires.concat(body.releases).select do |key| key != "" end)
  end

  looked_up = function.map do |f| f.marks end
  marks = looked_up.unwrap_or([])
  texts = marks.flat_map do |mark|
    words = HELPER_MARKS.select do |word| mark.start_with?("#{word}(") and mark.end_with?(")") end
    words.flat_map do |word|
      locks = mark.slice(word.length + 1, mark.length - word.length - 2).split(",")
      # The second text of a mark by a flag is the flag.
      if word.end_with?("_if")
        locks = locks.take(1)
      end

      locks
    end
  end

  Set.new(texts.map do |lock| Flow.key_of(lock.strip) end)
end

# Whether the function takes a lock that no text names, so that its sections are not known.
def unnamed?(body: Body) -> Bool
  for node in body.nodes
    case node.event
      Event.Call(site) -> return true if site.unnamed

      _ -> next
    end
  end

  false
end

# The keys of the locks of the findings of a walk that leave a lock to the caller: held at a return or a jump, or
# released and not taken (findings are keyed `CODE KEY`).
def unbalanced(findings: Map[String, Finding]) -> List[String]
  findings.keys.flat_map do |id|
    codes = [NOT_RELEASED, NOT_HELD].select do |code| id.start_with?("#{code} ") end
    codes.map do |code| id.slice(code.length + 1, id.length - code.length - 1) end
  end
end

# The class of a lock as the inference of short locks reads it: "" when the rules cannot tell it, or when its field or
# global is a pointer to the mutex, as then another class may name the same mutex, unless `owned` names it.
def section_class(lock: Lock, owned: Set[String]) -> String
  return "" if lock.through and not Effects.named_class?(owned, lock.class)

  lock.class
end

# The sections of a call that the path makes while it holds locks: one for each class held, by class and place. The
# set of a CC_PAIR is no lock. The take of the lock is not in its section; its release is, and does not block.
def with_sections(sections: Map[String, Section], walker: Walker, item: Item, event: Event) -> Map[String, Section]
  case event
    Event.Call(site) ->
      kept = sections
      unpaired = site.takes.select do |taken| taken.pair == "" end
      takes = unpaired.map do |taken| section_class(taken, walker.owned) end
      for key in item.state.held.keys
        lock = walker.locks.get(key).unwrap_or(Lock(key: key, shown: key))
        class = section_class(lock, walker.owned)
        # Two calls of one macro have one place: the callee and the locks it takes tell them apart.
        id = "#{class}|#{site.line}:#{site.column}|#{site.name}|#{site.key}|#{takes.join(",")}|#{site.tried}"
        if item.state.held[key] > 0 and lock.pair == "" and not kept.key?(id)
          section = Section(
            class: class,
            caller: walker.body.key,
            callee: site.key,
            pointer: site.pointer,
            line: site.line,
            column: site.column,
            takes: takes,
            tried: site.tried,
          )

          kept = kept.put(id, section)
        end
      end

      kept
    _ -> sections
  end
end

# A call that may jump out is a way out of the function too, with the locks the path holds before the call: one that
# jumps did not finish, so it took and released nothing. The jump is an error exit (`failed: true` for `with_exit`).
# A call that never comes back and jumps (CC_JUMPS) is checked here too, before `stepped` ends its path. The locks
# that the catcher gives back (`Walker.caught`) are no finding there, held or released.
def with_jump(found: Map[String, Finding], walker: Walker, item: Item, event: Event) -> Map[String, Finding]
  case event
    Event.Call(site) ->
      return found if not jumps?(site, walker.functions)

      step = Step(text: jump_text(site, stops?(site, walker.functions), walker.functions))
      held = item.state.held.select do |key, _count| not walker.caught.include?(key) end
      clamped = item.state.clamped.difference(walker.caught)
      kept = with_exit(found, walker, item.state.with(held: held, clamped: clamped), item.path.push(step), true)
      source = jump_source(site, walker.functions)
      return kept if source == ""

      for id in kept.keys
        if not found.key?(id)
          kept = kept.put(id, kept[id].with(source: source))
        end
      end

      kept
    _ -> found
  end
end

# Whether an event is a return of an error value.
def failed?(event: Event) -> Bool
  case event
    Event.Exit(mark) -> mark.failed
    _ -> false
  end
end

# The findings of the rules on held locks at a call that the path makes, and of a restore with no set before it.
def with_breaches(found: Map[String, Finding], walker: Walker, item: Item, event: Event) -> Map[String, Finding]
  case event
    Event.Call(site) ->
      unset = with_unset(found, walker, item, site)
      held_keys = item.state.held.keys.select do |key| item.state.held[key] > 0 end
      held = held_keys.map do |key| held_lock(walker, item, key) end

      kept = unset
      for breach in Held.at_call(walker.rules, walker.body, held, site, "#{site.line}:#{site.column}")
        if not kept.key?(breach.id)
          kept = kept.put(breach.id, located(walker.body, breach.code, breach.message, breach.path))
        end
      end

      kept
    _ -> found
  end
end

# A restore that restores nothing on the path, of a pair whose set the function calls: every pair it restores is at a
# count of zero (one restore of two sets restores either), and none was set more than MAX_COUNT times. The path goes
# from the last set (or the start) to the restore. A count of zero stays zero, so a set after it still needs its own
# restore.
def with_unset(found: Map[String, Finding], walker: Walker, item: Item, site: Site) -> Map[String, Finding]
  state = item.state
  pairs = site.drops.select do |lock| lock.pair != "" end
  return found if pairs.any? do |lock| state.held.get(lock.key, 0) > 0 or state.clamped.include?(lock.key) end

  sets = pairs.select do |lock| walker.sets.include?(lock.key) end
  return found if sets.empty? or found.key?("#{PAIR_NOT_SET} #{sets.first.key}")

  key = sets.first.key
  steps = from_last(item.path, key, true).map do |step| step.text end
  message = "#{walker.body.name} calls #{site.name} with no call of #{set_of(key)} before it on a path"
  path = steps.push("#{site.line}:#{site.column} calls #{site.name}")
  found.put("#{PAIR_NOT_SET} #{key}", located(walker.body, PAIR_NOT_SET, message, path))
end

def held_lock(walker: Walker, item: Item, key: String) -> Held.Held
  lock = walker.locks.get(key).unwrap_or(Lock(key: key, shown: key))
  steps = from_last(item.path, key, true).map do |step| step.text end
  Held.Held(lock: lock, quiet: walker.quiet.include?(key), path: steps)
end

def stepped(walker: Walker, event: Event, item: Item) -> Moved
  functions = walker.functions
  tracked = walker.tracked
  roots = walker.roots
  state = item.state
  case event
    Event.Join -> Moved.Went(item)
    Event.Call(site) ->
      return Moved.Stopped if stops?(site, functions)

      Moved.Went(after_call(item, site))
    Event.Branch(fact) ->
      return Moved.Stopped if fact.if_tested and not walker.reached.include?(item.node)

      path = item.path
      if not fact.quiet
        path = path.push(fact_step(fact))
      end

      return Moved.Went(item.with(path: path)) if not tracked.include?(fact.text)

      contradicted = state.facts.get(fact.text).map do |known| known != fact.value end
      return Moved.Stopped if contradicted.unwrap_or(false)

      facts = state.facts.put(fact.text, fact.value)
      Moved.Went(item.with(state: state.with(facts: facts), path: path))
    Event.Writes(names) -> Moved.Went(item.with(state: state.with(facts: forgotten(state.facts, roots, names))))
    Event.Passed(names) -> Moved.Went(item.with(state: state.with(facts: forgotten(state.facts, roots, names))))
    Event.Note(mark) -> Moved.Went(item.with(path: item.path.push(marked(mark))))
    Event.Exit(mark) -> Moved.Ended(item.path.push(marked(mark)))
    _ -> Moved.Went(item)
  end
end

def marked(mark: Mark) -> Step = Step(text: "#{mark.line}:#{mark.column} #{mark.word}")

# The step of a condition, which names the lock of a kept trylock on the side where it failed.
def fact_step(fact: Fact) -> Step
  step = Step(text: "#{fact.line}:#{fact.column} #{truth(fact)}")
  return step if fact.failed.empty?

  step.with(lock: fact.failed.first.key, shown: fact.failed.first.shown, failed: true)
end

# The state and the path after a call: the locks it takes and releases. The step of a pair names the call.
def after_call(item: Item, site: Site) -> Item
  held = item.state.held
  clamped = item.state.clamped
  steps = item.path
  for lock in site.takes
    if held.get(lock.key, 0) >= MAX_COUNT
      clamped = clamped.add(lock.key)
    end

    held = counted(held, lock.key, 1)
    text = "takes #{lock.shown}"
    if lock.pair != ""
      text = "calls #{site.name}"
    end

    steps = steps.push(
      Step(text: "#{site.line}:#{site.column} #{text}", lock: lock.key, shown: lock.shown, took: true),
    )
  end

  for lock in site.drops
    text = "releases #{lock.shown}"
    if lock.pair != ""
      text = "calls #{site.name}"
    end

    # A pair restore at zero does nothing, unless the pair is clamped: then it counts past zero, paying the
    # clamped set instead of leaving the path owing one at the exit. A release at the floor count is lost by
    # counted; losing one there clears the clamped mark, so a path balanced again after over-releasing too
    # much owes nothing at the exit.
    if lock.pair == "" or held.get(lock.key, 0) > 0 or clamped.include?(lock.key)
      if held.get(lock.key, 0) == -MAX_COUNT
        clamped = clamped.delete(lock.key)
      end

      held = counted(held, lock.key, -1)
    end

    steps = steps.push(Step(text: "#{site.line}:#{site.column} #{text}", lock: lock.key, shown: lock.shown))
  end

  item.with(state: item.state.with(held: held, clamped: clamped), path: steps)
end

# A count of zero leaves the map, so two paths that hold the same locks have the same state.
def counted(held: Map[String, Int], key: String, by: Int) -> Map[String, Int]
  count = held.get(key, 0) + by
  if count > MAX_COUNT
    count = MAX_COUNT
  end

  if count < -MAX_COUNT
    count = -MAX_COUNT
  end

  return held.delete(key) if count == 0

  held.put(key, count)
end

# The findings of a path that ends: each lock it holds that it took, each clamped lock at a count of zero (it took
# one more than the count shows, past MAX_COUNT), and each lock it released and did not take. A pair counted past
# zero by a restore that paid its clamped set owes nothing. One finding for each code and lock: the first path,
# which is a shortest one.
def with_exit(
  found: Map[String, Finding],
  walker: Walker,
  state: State,
  path: List[Step],
  failed: Bool,
) -> Map[String, Finding]
  kept = found
  keys = Set.new(state.held.keys)
  for key in state.clamped
    keys = keys.add(key)
  end

  for key in keys
    count = state.held.get(key, 0)
    clamped = state.clamped.include?(key)
    paired = walker.locks.get(key).map do |lock| lock.pair end
    restore = paired.unwrap_or("")
    code = ""
    if restore != ""
      if count > 0 or (count == 0 and clamped)
        code = PAIR_NOT_RESTORED
      end
    elsif count < 0
      code = NOT_HELD
    elsif count > 0 or (count == 0 and clamped)
      code = NOT_RELEASED
    end

    if code != ""
      # The body of a set with its own pair leaves the other pairs set for its caller, unless it returns an error.
      trusted = code == PAIR_NOT_RESTORED and walker.own_set and not failed
      id = "#{code} #{key}"
      if not trusted and not kept.key?(id)
        kept = kept.put(id, finding(walker.body, code, key, restore, path))
      end
    end
  end

  kept
end

# The path starts at the last take of the lock for a lock left held (or a pair not restored), at its last release
# for one not held.
def finding(body: Body, code: String, key: String, restore: String, path: List[Step]) -> Finding
  steps = from_last(path, key, code != NOT_HELD)
  shown = steps.first.shown
  message = "#{body.name} does not release #{shown} on every path"
  if code == NOT_HELD
    message = "#{body.name} releases #{shown}, which it does not hold, on a path"
  elsif code == PAIR_NOT_RESTORED
    set = set_of(key)
    message = "#{body.name} calls #{set} and does not call #{restore} after it on every path"
  end

  located(body, code, message, steps.map do |step| step.text end)
end

# The set of the lock key of a pair: `mask_signals` for `pair:mask_signals:restore_signals`.
def set_of(key: String) -> String
  key.slice(Flow.PAIR_PREFIX.length, key.length - Flow.PAIR_PREFIX.length).split(":").first
end

# The steps of a path from the last one that took the lock (`took`) or released it. A release right after a kept
# trylock that failed on that lock starts where the call failed.
def from_last(path: List[Step], key: String, took: Bool) -> List[Step]
  start = 0
  for i in 0...path.size
    if path[i].lock == key and path[i].took == took and not path[i].failed
      start = i
    end
  end

  if not took
    i = start - 1
    while i >= 0 and path[i].lock != key
      i -= 1
    end

    if i >= 0 and path[i].failed
      start = i
    end
  end

  path.drop(start)
end

# The state as a text, the same for two states with the same locks and conditions whatever their order.
def encoded(state: State) -> String
  held = state.held.keys.sort.map do |key| "#{key}=#{state.held[key]}" end
  facts = state.facts.keys.sort.map do |text| "#{text}=#{state.facts[text]}" end
  "#{held.join(";")}|#{facts.join(";")}|#{state.clamped.to_a.sort.join(";")}"
end

# The conditions read from a node, given those read from what follows it: a test of a tracked one adds it, and a write
# to a variable of one takes it out.
def read_before(
  event: Event,
  reads: Set[String],
  tracked: Set[String],
  roots: Map[String, List[String]],
) -> Set[String]
  case event
    Event.Branch(fact) ->
      return reads.add(fact.text) if tracked.include?(fact.text)

      reads
    Event.Writes(names) ->
      Set.new(reads.to_a.select do |text| not roots.get(text, []).any? do |root| names.include?(root) end end)
    _ -> reads
  end
end

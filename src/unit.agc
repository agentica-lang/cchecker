## What the rules need from the AST of one translation unit: its functions with their annotations, its calls, and the
## functions it stores in function pointers.
##
## A function pointer is followed through the place it is stored in, a slot: a parameter of a function, a variable or
## a field of a struct. A call through a slot reaches every function the project stores in that slot anywhere; a slot
## that no function is stored in reaches nothing.

import Ast from "ast"
import Collector from "collector"
import Config from "config"
import {Finding} from "findings"
import Flow from "flow"
import Known from "known"

## The start of the mark of CC_PAIR(set, restore).
PAIR_MARK = "pair("

## A function of the project, as one translation unit declares it. `key` is its name, and `name@file` for a static
## function, which is another function in each file. `marks` are the annotations, as written after `cchecker:`
## (`short`, `blocking`, `hot`). The place is that of the declaration, of the definition when `defined`. `noreturn`
## says that the declaration never returns (an attribute, its type, CC_NORETURN or CC_JUMPS), and `cold` that it is
## `__attribute__((cold))`: either is an error exit. `via` is the chain of calls by which a function may jump out when
## that is inferred (`Effects.with_jumps`): the functions it calls down to the one that is marked. `arity` is the
## number of its named parameters, as this declaration has them (no `...`).
struct Function
  key: String
  name: String
  file: String
  line: Int
  column: Int
  defined: Bool
  marks: List[String]
  noreturn: Bool = false
  cold: Bool = false
  via: List[String] = []
  arity: Int = 0
end

## Where a call goes: a function, by key, or a slot.
enum Target
  Direct(String)
  Slot(String)
end

## A call of `caller`, a function key. A call through a slot has the place of the call, so the path rules find the
## functions that a call of a pointer under a lock reaches. A call that takes a lock (`Known.TAKES`, or a helper
## marked CC_ACQUIRES) has the classes of its locks in `locks` (`queue.mu`, or a global; "" for a lock of a known
## take that the rules cannot tell, and none for another call). `own_take` says the call is where its caller itself
## takes a lock its plain CC_ACQUIRES names, by the full path of its argument: for a known take that argument, for
## a call of a helper every lock the helper acquires so forwarded. A call of `Known.FLAG_ARGUMENTS` has
## the value of its flags in `flags` when they are a constant, else -1, and `named` says that they name the flag that
## makes it return at once as a constant of an enum.
struct Call
  caller: String
  target: Target
  line: Int = 0
  column: Int = 0
  locks: List[String] = []
  own_take: Bool = false
  flags: Int = -1
  named: Bool = false
end

## A call that a function makes while it holds a lock of `class` ("" when the rules cannot tell): a critical section
## of that class (`Locking.check` finds them). `callee` is the key of the function it calls; a call through a pointer
## (`pointer`) has none, and its place (`line`, `column`) finds the functions stored in it. `takes` are the classes of
## the locks the call itself takes ("" for one the rules cannot tell), and `tried` says it is a trylock.
struct Section
  class: String
  caller: String
  callee: String
  pointer: Bool = false
  line: Int = 0
  column: Int = 0
  takes: List[String] = []
  tried: Bool = false
end

## What a slot gets: a function, by key, or every function of another slot (a copy of a pointer).
enum Source
  Function(String)
  Copy(String)
end

## A store of a function pointer in a slot.
struct Store
  slot: String
  source: Source
end

## An annotation of a lock: a field (`queue.mu`, by struct and field name) or a global variable, and the mark
## (`no_syscall_under()`, `lock_level(2)`).
struct LockMark
  class: String
  mark: String
  named: String = ""
  file: String = ""
end

## A lock mark that cannot be read: what is wrong with it, and the file it is written in (a header shared by several
## units gives the same error in each).
struct MarkError
  file: String
  message: String
end

## A function pointer passed to a libuv call, or stored in a field that libuv calls, on the loop thread
## (`Known.LOOP_CALLBACKS`, `Known.LOOP_CALLBACK_FIELDS`): the call (the field for a store), the place of the argument
## (from 0; -1 for a store), the place of the call or store (`file` absolute), and what the argument holds, which is
## empty when it is neither a function nor a pointer that the rules follow.
struct Callback
  call: String
  argument: Int
  file: String
  line: Int
  sources: List[Source]
end

## The functions, calls and stores of one translation unit, its callbacks of libuv, the graphs of its functions that
## take or release a lock or own a pointer, the annotations of its locks, and the findings of the collector rule, which
## reads one unit. `too_large` names the functions too large for a graph (`MAX_BODY_NODES`), and `mark_errors` says
## what is wrong with the lock marks that cannot be read. `target` is the triple of clang that the unit was built for,
## "" when it is not known.
struct Unit
  functions: List[Function]
  calls: List[Call]
  stores: List[Store]
  bodies: List[Flow.Body] = []
  lock_marks: List[LockMark] = []
  too_large: List[String] = []
  mark_errors: List[MarkError] = []
  callbacks: List[Callback] = []
  collected: List[Finding] = []
  target: String = ""
end

## Returns the unit of the declarations that `Scan` kept, a JSON array.
def read(decls: JSON.Value) -> Result[Unit] = read_with(decls, [], [], [])

## Returns the unit of the declarations, with the lock wrappers of `[assume] acquires`, `releases` and `tries`
## (`name(N)` or `name@path(N)`) marked as CC_ACQUIRES, CC_RELEASES and CC_TRIES of their parameter `N` would: the C of
## a library cannot be edited, so the settings say it.
def read_with(decls: JSON.Value, acquires: List[String], releases: List[String], tries: List[String]) -> Result[Unit]
  nodes = try JSON.list(decls)
  wrappers = Wrappers(
    acquires: parsed_wrappers(acquires),
    releases: parsed_wrappers(releases),
    tries: parsed_wrappers(tries),
  )

  tables = tables_of(nodes)
  built = context_of(tables, nodes, wrappers)
  ctx = built.ctx
  marks = collector_marks(tables, nodes)
  functions: List[Function] = []
  bodies: List[Flow.Body] = []
  collected = Collector.statics(marks, nodes)
  too_large: List[String] = []
  found = Found(calls: [], stores: [])
  for node in nodes
    case Ast.kind(node)
      "FunctionDecl" ->
        function = function_of(tables, node)
        functions = functions.push(function)
        found = in_function(tables, ctx.callees, function.key, node, found)
        own = paired(ctx, tables, function)
        if function.defined and (Flow.locks?(own, node) or Flow.owns?(own, function.key, node))
          if Ast.size_of(node, MAX_BODY_NODES) > MAX_BODY_NODES
            too_large = too_large.push(function.name)
          else
            bodies = bodies.push(Flow.body_of(own, function.key, node))
          end
        end

        if function.defined
          params = Flow.owned_params(ctx, function.key, node)
          collected = collected.concat(Collector.stores(marks, ctx, function.name, Ast.place_of(node), params, node))
        end

      "VarDecl" ->
        slot = "var:#{variable_key(tables, Ast.text(node, "name"))}"
        for value in values(node)
          found = with_field_stores(found, node, stored(tables, file_scope(), slot, value))
        end

      _ -> next
    end
  end

  marked = lock_marks_of(tables, nodes)
  ok(
    Unit(
      functions: functions.map do |f| with_assumed_marks(ctx, f) end,
      calls: found.calls,
      stores: found.stores,
      bodies: bodies,
      lock_marks: marked.marks,
      too_large: too_large,
      mark_errors: marked.errors.concat(built.errors),
      callbacks: found.callbacks,
      collected: collected,
    ),
  )
end

private

# The prefix of an annotation of include/cchecker.h. Under CCHECKER_AST the macros are `deprecated` attributes, whose
# message clang 19 keeps in its JSON AST (it drops the string of an `annotate` attribute).
MARK_PREFIX = "cchecker:"

# The attributes of a function that never returns (`_Noreturn`, `[[noreturn]]`).
NORETURN_ATTRS = Set.new(["C11NoReturnAttr", "NoReturnAttr", "CXX11NoReturnAttr"])

# The name that stands for the lock parameter of a wrapper of `[assume] acquires` and `releases`, whatever the
# declarations call it (or call nothing, in a prototype with no names).
ASSUMED_LOCK = "__cc_lock"

# The annotations that name locks, and whether the function takes them.
LOCK_MARKS = {"acquires": true, "releases": false}

# The annotations of a function that takes or releases a lock on one side only: by a flag (CC_ACQUIRES_IF,
# CC_RELEASES_IF), or where it returns 0 (CC_TRIES).
ACQUIRES_IF_MARK = "acquires_if"
RELEASES_IF_MARK = "releases_if"
TRIES_MARK = "tries"

# The marks of ownership.
OWNS = "owns"
FREES = "frees"
OWNS_OUT = "owns_out"

# The marks of the collector rule.
GC_MARK = "gc"
GC_ALLOC = "gc_alloc"

# The most nodes of the AST of a function that the path rules build a graph for, about four times the largest function
# of the Agentica VM. A larger function is an error of the tool, so a run never runs out of memory on one.
MAX_BODY_NODES = 20_000

# The words of a type that are not the name of its struct.
TYPE_QUALIFIERS = Set.new([
  "const", "volatile", "restrict", "__restrict", "__restrict__", "_Atomic", "_Nonnull", "_Nullable",
  "_Null_unspecified", "struct", "union",
])

# The selection and iteration statements with a condition, other than `for`.
CONDITIONED = Set.new(["WhileStmt", "DoStmt", "IfStmt", "SwitchStmt"])

# The letters and digits of a C identifier, with `_`.
IDENTIFIER_CHARS = Set.new("abcdefghijklmnopqrstuvwxyz0123456789".split(""))

# The qualifiers of a value, which do not change the record of its type or the type an initializer converts to.
VALUE_QUALIFIERS = Set.new(["const", "volatile", "restrict", "__restrict", "__restrict__", "_Atomic"])

# The marks of a lock field or global: CC_NO_SYSCALL_UNDER() and CC_LOCK_LEVEL(n), n a decimal number.
QUIET_MARK = "no_syscall_under"
LEVEL_MARK = "lock_level"

# The slot that the argument of a callback is read into, which no other store names: only its sources are kept.
CALLBACK_SLOT = "callback"

# The nodes a function pointer goes through on its way to a call or a store, which do not change where it points.
TRANSPARENT = Set.new(["ImplicitCastExpr", "CStyleCastExpr", "ParenExpr", "CompoundLiteralExpr"])

# The lock marks of a unit that can be read, and the errors of those that cannot.
struct LockMarks
  marks: List[LockMark]
  errors: List[MarkError]
end

# The lock wrappers of `[assume] acquires`, `releases` and `tries`.
struct Wrappers
  acquires: List[Config.Wrapper]
  releases: List[Config.Wrapper]
  tries: List[Config.Wrapper] = []
end

# The callees with the assumed locks of `[assume]` added, and the errors of the wrappers that name a function the C
# already marks another way (`with_assumed_lock`).
struct AssumedLocks
  callees: Map[String, Flow.Callee]
  errors: List[MarkError]
end

# The context of a unit and the errors of its `[assume]` wrappers.
struct BuiltContext
  ctx: Flow.Context
  errors: List[MarkError]
end

# A struct or union: its name (a typedef name for an anonymous one), the ids and names of its fields, their types
# as written and without their typedefs ("" for a type with none), and whether it is a union.
struct Record
  name: String
  field_ids: List[String]
  fields: List[String]
  types: List[String] = []
  desugared: List[String] = []
  union: Bool = false
end

# The functions of a CC_PAIR(set, restore), by name.
struct Pair
  set: String
  restore: String
end

# A record declaration and its name: an anonymous one takes the name of a typedef of it, else the name of the record
# it is declared in ("" at the top level).
struct Nested
  node: JSON.Value
  name: String
end

# What the walk of the function bodies in `typed_of` knows: the tags and the typedef names in scope, by name, one map
# per block with the innermost last (a typedef that names no record maps to ""), the unnamed record that each field
# of an unnamed type is (`members`), the records by id, the record found for each node by its id, and the local
# variables whose record does not fit their uses (`unfit`).
struct Typing
  tags: List[Map[String, String]]
  typedefs: List[Map[String, String]]
  members: Map[String, String]
  records: Map[String, Record]
  found: Map[String, String] = {}
  unfit: Set[String]
  lengths: Map[String, Int] = {}
end

# The records that `typed_of` found by the id of each node, and the number of items of each local array of structs
# (`struct pair a[2]`) by the id of its declaration.
struct Typed
  found: Map[String, String]
  lengths: Map[String, Int]
end

# What the walk of the functions needs from the whole unit: the keys of its static functions and variables by name,
# the slots of the fields by id, and the records by type name.
struct Tables
  static_functions: Map[String, String]
  static_variables: Map[String, String]
  field_slots: Map[String, String]
  records: Map[String, Record]
  record_ids: Map[String, Record]
end

# The function a walk is in: its key, its parameters by name and the names of its local variables.
struct Scope
  caller: String
  params: Map[String, Int]
  locals: Set[String]
  # The bodies of the function, where a flag in a local variable gets its values.
  bodies: List[JSON.Value] = []
  # What the functions of the unit say about locks, so a call of a helper marked CC_ACQUIRES records its class.
  callees: Map[String, Flow.Callee] = {}
end

# What a walk found so far.
struct Found
  calls: List[Call]
  stores: List[Store]
  callbacks: List[Callback] = []
end

# What the functions of the unit say about locks, from all their declarations: the locks of CC_ACQUIRES and
# CC_RELEASES, with the names of the parameters of the declaration that carries them, and whether they never return
# (`_Noreturn`, `__attribute__((noreturn))`, CC_NORETURN).
def context_of(tables: Tables, nodes: List[JSON.Value], wrappers: Wrappers) -> BuiltContext
  callees: Map[String, Flow.Callee] = {}
  variables = nodes.select do |node| Ast.kind(node) == "VarDecl" end
  globals: Map[String, String] = {}
  global_ids: Map[String, String] = {}
  pointers: Set[String] = Set.new([])
  for node in variables
    class = variable_key(tables, Ast.text(node, "name"))
    globals = globals.put(Ast.text(node, "name"), class)
    global_ids = global_ids.put(Ast.text(node, "id"), class)
    type = JSON.get(node, "type").unwrap_or(JSON.from(""))
    if [Ast.text(type, "qualType"), Ast.text(type, "desugaredQualType")].any? do |t| t.include?("*") end
      pointers = pointers.add(Ast.text(node, "name"))
    end
  end

  declarations = nodes.select do |node| Ast.kind(node) == "FunctionDecl" end
  for node in declarations
    function = function_of(tables, node)
    params = Flow.params_named(node)
    types = param_types_of(node)
    # A definition inherits the annotations of the prototype before it, in the names of the prototype's parameters:
    # only the declaration that wrote an annotation knows what its names are.
    annotations = own_marks(node).flat_map do |mark| annotated(mark, params) end
    locks = annotations.map do |lock|
      lock.with(
        class: class_of_text(tables, globals, lock.text, params, types),
        through: through_text?(tables, pointers, lock.text, params, types),
      )
    end

    stops = function.noreturn
    if not locks.empty? or stops
      known = callees.get(function.key).unwrap_or(Flow.Callee(locks: [], stops: false))
      callees = callees.put(function.key, Flow.Callee(locks: known.locks.concat(locks), stops: known.stops or stops))
    end
  end

  assumed = with_assumed_locks(callees, tables, globals, declarations, wrappers)
  callees = assumed.callees

  # CC_PAIR(set, restore) on `set` itself holds in every function that calls it.
  for node in declarations
    name = Ast.text(node, "name")
    for pair in own_marks(node).flat_map(&pair_of)
      if pair.set == name
        callees = with_pair(callees, tables, pair)
      end
    end
  end

  fields: Map[String, String] = {}
  for id in tables.field_slots.keys
    fields = fields.put(id, tables.field_slots[id].replace("field:", ""))
  end

  BuiltContext(
    ctx: Flow.Context(
      callees: callees,
      statics: tables.static_functions,
      fields: fields,
      globals: global_ids,
      owning: owning_of(tables, nodes),
    ),
    errors: assumed.errors,
  )
end

# What the declarations of the unit say about ownership: CC_OWNS on a function (it returns an owned pointer), on a
# parameter (it takes what the caller passes), on a field or a global (a store into it hands a pointer on), CC_FREES
# on a parameter, and CC_OWNS_OUT on a parameter (the function hands an owned pointer out to the caller through it).
# The marks of the parameters of all the declarations of a function hold, by index.
def owning_of(tables: Tables, nodes: List[JSON.Value]) -> Flow.Owning
  returns: Set[String] = Set.new([])
  takes: Map[String, List[Int]] = {}
  frees: Map[String, List[Int]] = {}
  outs: Map[String, List[Int]] = {}
  declarations = nodes.select do |n| Ast.kind(n) == "FunctionDecl" end
  for node in declarations
    key = function_key(tables, Ast.text(node, "name"))
    if own_marks(node).include?(OWNS)
      returns = returns.add(key)
    end

    parameters = Ast.children(node).select do |child| Ast.kind(child) == "ParmVarDecl" end
    for i in 0...parameters.size
      marks = own_marks(parameters[i])
      if marks.include?(OWNS) and not takes.get(key, []).include?(i)
        takes = takes.put(key, takes.get(key, []).push(i))
      end

      if marks.include?(OWNS_OUT) and not outs.get(key, []).include?(i)
        outs = outs.put(key, outs.get(key, []).push(i))
      end

      if marks.include?(FREES) and not frees.get(key, []).include?(i)
        frees = frees.put(key, frees.get(key, []).push(i))
      end
    end
  end

  # The records of the unit, those declared in a function body too.
  bodies = declarations.flat_map do |n| Ast.children(n).select do |child| Ast.kind(child) == "CompoundStmt" end end
  declared_stmts = Flow.descendants(bodies).select do |n| Ast.kind(n) == "DeclStmt" end
  inner = declared_stmts.flat_map(&Ast.children)
  fields: Set[String] = Set.new([])
  unions: Set[String] = Set.new([])
  for nested in record_decls(nodes, "").concat(record_decls(inner, ""))
    record_fields = Ast.children(nested.node).select do |child| Ast.kind(child) == "FieldDecl" end
    for field in record_fields
      if own_marks(field).include?(OWNS)
        fields = fields.add(Ast.text(field, "id"))
        if Ast.text(nested.node, "tagUsed") == "union"
          unions = unions.add(Ast.text(field, "id"))
        end
      end
    end
  end

  # The structs with a CC_OWNS field that is not in a union, or with a field of such a struct (`struct outer { struct
  # pair inner; }`), by the id of their declaration, with all their fields in the order of the items of an
  # initializer, and the record that the type of each local variable, field, initializer and `sizeof` of a type names.
  all_records = records_of(nodes.concat(inner))
  typed_nodes = typed_of(nodes, declarations, all_records)
  found = typed_nodes.found
  owning = Set.new(
    all_records.keys.select do |id|
      all_records[id].field_ids.any? do |field| fields.include?(field) and not unions.include?(field) end
    end,
  )

  grew = true
  while grew
    grew = false
    for id in all_records.keys
      record = all_records[id]
      if (
        not owning.include?(id) and
        not record.union and
        record.field_ids.any? do |f| owning.include?(found.get(f, "")) end
      )
        owning = owning.add(id)
        grew = true
      end
    end
  end

  records: Map[String, Flow.OwnedRecord] = {}
  for id in owning.to_a
    record = all_records[id]
    nested_ids = record.field_ids.map do |f| found.get(f, "") end
    nested = nested_ids.map do |r| owning_or_none(owning, r) end
    records = records.put(id, Flow.OwnedRecord(ids: record.field_ids, names: record.fields, nested: nested))
  end

  typed: Map[String, String] = {}
  for id in found.keys
    if records.key?(found[id])
      typed = typed.put(id, found[id])
    end
  end

  # A global by the ids of all its declarations, so that the mark of one holds in the others and a local of the same
  # name is not it.
  variables = nodes.select do |n| Ast.kind(n) == "VarDecl" end
  owned_vars = variables.select do |n| own_marks(n).include?(OWNS) end
  marked = Set.new(owned_vars.map do |n| Ast.text(n, "name") end)
  marked_vars = variables.select do |n| marked.include?(Ast.text(n, "name")) end
  globals = marked_vars.map do |n| Ast.text(n, "id") end
  Flow.Owning(
    returns: returns,
    takes: takes,
    frees: frees,
    outs: outs,
    fields: fields,
    globals: Set.new(globals),
    unions: unions,
    records: records,
    typed: typed,
    lengths: typed_nodes.lengths.select do |id, _| typed.key?(id) end,
  )
end

# What the collector rule needs from the unit: the types marked CC_GC (a struct or a union by its name, a typedef by
# its name and the name of the record it names, and a typedef of a marked record), the records that hold a value of
# one of them (by value or by pointer, directly or in a record they hold), the allocators marked CC_GC_ALLOC, and the
# variables of static storage declared at the top of the file.
def collector_marks(tables: Tables, nodes: List[JSON.Value]) -> Collector.Marks
  types: Set[String] = Set.new([])
  for nested in record_decls(nodes, "")
    if own_marks(nested.node).include?(GC_MARK)
      gc_record = tables.record_ids.get(Ast.text(nested.node, "id")).map do |r| r.name end
      types = types.add(gc_record.unwrap_or(""))
    end
  end

  allocators: Set[String] = Set.new([])
  statics: Set[String] = Set.new([])
  for node in nodes
    marks = own_marks(node)
    case Ast.kind(node)
      "TypedefDecl" ->
        # A typedef of a marked record is marked too: clang does not desugar the pointee of `obj_t *`.
        named_record = tables.record_ids.get(own_record_id(node)).map do |r| r.name end
        named = named_record.unwrap_or("")
        if marks.include?(GC_MARK) or types.include?(named)
          types = types.add(Ast.text(node, "name")).add(named)
        end

      "FunctionDecl" ->
        if marks.include?(GC_ALLOC)
          allocators = allocators.add(function_key(tables, Ast.text(node, "name")))
        end

      "VarDecl" -> statics = statics.add(Ast.text(node, "id"))
      _ -> next
    end
  end

  start = Collector.Marks(types: types.delete(""), holders: Set.new([]), allocators: allocators, statics: statics)
  with_holders(start, tables)
end

# The marks with the records that hold a value of the collector, until no more are found.
def with_holders(marks: Collector.Marks, tables: Tables) -> Collector.Marks
  grown = marks
  grew = true
  while grew
    grew = false
    for record in tables.record_ids.values
      types = record.types.concat(record.desugared)
      if not grown.holders.include?(record.name) and types.any? do |t| Collector.collector_type?(grown, t) end
        grown = grown.with(holders: grown.holders.add(record.name))
        grew = true
      end
    end
  end

  grown
end

# The record that a typedef names itself (`typedef struct obj obj_t`), not one in a pointer or a function type
# (`typedef value (*make_fn)(void)`); "" for none.
def own_record_id(node: JSON.Value) -> String
  types = Ast.children(node).select do |child| not Ast.kind(child).end_with?("Attr") end
  return "" if types.empty?

  type = types.first
  if Ast.kind(type) == "ElaboratedType" and not Ast.children(type).empty?
    type = Ast.children(type).first
  end

  return "" if Ast.kind(type) != "RecordType"

  Ast.text(JSON.get(type, "decl").unwrap_or(JSON.from("")), "id")
end

# The context of the body of a function: CC_PAIR(set, restore) on a function other than `set` holds in its body only.
def paired(ctx: Flow.Context, tables: Tables, function: Function) -> Flow.Context
  callees = ctx.callees
  for pair in function.marks.flat_map(&pair_of)
    if pair.set != function.name
      callees = with_pair(callees, tables, pair)
    end
  end

  ctx.with(callees: callees)
end

# The callees with the lock of a pair, `pair:set:restore`: `set` takes it and `restore` releases it, so two pairs on
# one set, or one restore of two sets, are two locks. The lock names no parameter, so a call passes nothing to it. A
# pair written twice (on two declarations, or on `set` and on its caller) counts once.
def with_pair(callees: Map[String, Flow.Callee], tables: Tables, pair: Pair) -> Map[String, Flow.Callee]
  text = "#{Flow.PAIR_PREFIX}#{pair.set}:#{pair.restore}"
  added = callees
  for side in [pair.set, pair.restore]
    lock = Flow.Annotated(text: text, params: [], takes: side == pair.set, pair: pair.restore)
    key = function_key(tables, side)
    known = added.get(key).unwrap_or(Flow.Callee(locks: [], stops: false))
    if not known.locks.include?(lock)
      added = added.put(key, known.with(locks: known.locks.push(lock)))
    end
  end

  added
end

# The functions of a mark `pair(set, restore)`; none for another mark, or one that does not name two functions.
def pair_of(mark: String) -> List[Pair]
  return [] if not mark.start_with?(PAIR_MARK) or not mark.end_with?(")")

  names = mark.slice(PAIR_MARK.length, mark.length - PAIR_MARK.length - 1).split(",").map do |name| name.strip end
  return [] if names.size != 2 or names.any? do |name| name == "" end

  [Pair(set: names[0], restore: names[1])]
end

# Whether the lock of an annotation is reached through a pointer that its class names: the text reads a pointer
# (`*g`), or the global or the last field it ends in is one, or an array of them (`shared` of `pthread_mutex_t
# *shared`, `c->lk` of `pthread_mutex_t *lk`), as written or behind a typedef. `pointers` are the globals whose type
# is a pointer.
def through_text?(
  tables: Tables,
  pointers: Set[String],
  text: String,
  params: List[String],
  types: List[String],
) -> Bool
  shown = Flow.shown_of(text)
  return true if shown.start_with?("*")

  path = shown.replace("->", ".").split(".").map do |part| part.split("[").first end
  at = -1
  for i in 0...params.size
    if params[i] == path.first
      at = i
    end
  end

  return path.size == 1 and pointers.include?(path.first) if at < 0

  type = types[at]
  written = [type]
  for j in 1...path.size
    case tables.records.get(type_name(type))
      some(record) ->
        for k in 0...record.fields.size
          if record.fields[k] == path[j]
            type = record.types[k]
            written = [record.types[k], record.desugared[k]]
          end
        end

      none -> return false
    end
  end

  path.size > 1 and written.any? do |t| t.include?("*") end
end

# The class of the lock of an annotation, through the types of the parameters: `s->pool->mu` of `struct server *s` is
# `pool.mu`, and `p->m[0]` the field `m`; a global is its name (`name@file` for a static one), unless a parameter has
# that name. "" when a type on the way is not a struct of the project.
def class_of_text(
  tables: Tables,
  globals: Map[String, String],
  text: String,
  params: List[String],
  types: List[String],
) -> String
  path = Flow.shown_of(text).replace("*", "").replace("->", ".").split(".").map do |part| part.split("[").first end
  at = -1
  for i in 0...params.size
    if params[i] == path.first
      at = i
    end
  end

  if at < 0
    return globals.get(path.first).unwrap_or("") if path.size == 1

    return ""
  end

  type = types[at]
  for j in 1...path.size
    case tables.records.get(type_name(type))
      some(record) ->
        for k in 0...record.fields.size
          if record.fields[k] == path[j]
            return "#{record.name}.#{path[j]}" if j == path.size - 1

            type = record.types[k]
          end
        end

      none -> return ""
    end
  end

  ""
end

# The name of the struct of a type as clang writes it: `struct server *`, `const server *`, `struct server *const`,
# `_Atomic(struct server *)` and `struct server * _Nonnull` are `server`.
def type_name(type: String) -> String
  words = type.replace("_Atomic(", " ")
    .replace(")", " ")
    .replace("*", " ")
    .split(" ")
    .select do |word| word != "" and not TYPE_QUALIFIERS.include?(word) end

  words.join(" ")
end

# The lock marks of the fields and the global variables of the unit, by their class, and the errors of the marks that
# cannot be read: a level that is not a decimal number, a lock named in the mark of a field, or a field of a struct
# with no name.
def lock_marks_of(tables: Tables, nodes: List[JSON.Value]) -> LockMarks
  marks: List[LockMark] = []
  for nested in record_decls(nodes, "")
    fields = Ast.children(nested.node).select do |child| Ast.kind(child) == "FieldDecl" end
    for field in fields
      class = tables.field_slots.get(Ast.text(field, "id")).unwrap_or("").replace("field:", "")
      named = class
      if named == ""
        named = Ast.text(field, "name")
      end

      file = Ast.place_of(field).file
      marks = marks.concat(
        own_marks(field).map do |mark| LockMark(class: class, mark: mark, named: named, file: file) end,
      )
    end
  end

  variables = nodes.select do |node| Ast.kind(node) == "VarDecl" end
  for node in variables
    class = variable_key(tables, Ast.text(node, "name"))
    file = Ast.place_of(node).file
    marks = marks.concat(
      own_marks(node).map do |mark| LockMark(class: class, mark: mark, named: class, file: file) end,
    )
  end

  locks = marks.select do |found| lock_mark?(found.mark) end
  bad_marks = locks.select do |found| mark_error(found) != "" end
  errors = bad_marks.map do |found| MarkError(file: found.file, message: mark_error(found)) end
  functions = nodes.select do |node| Ast.kind(node) == "FunctionDecl" end
  for node in functions
    params = Flow.params_named(node)
    for mark in own_marks(node)
      message = function_mark_error(mark, params)
      if message != ""
        errors = errors.push(
          MarkError(file: Ast.place_of(node).file, message: "#{Ast.text(node, "name")}: #{message}"),
        )
      end
    end
  end

  LockMarks(marks: locks.select do |found| mark_error(found) == "" end, errors: errors)
end

# What is wrong with a mark of a function that takes or releases a lock on one side only, or "": its flag must be a
# parameter (`*flag` for CC_ACQUIRES_IF), and CC_TRIES names one lock.
def function_mark_error(mark: String, params: List[String]) -> String
  if mark.start_with?("#{ACQUIRES_IF_MARK}(") and flagged(mark, ACQUIRES_IF_MARK, params).empty?
    return "CC_ACQUIRES_IF(lock, *flag) needs a parameter as its flag: #{mark}"
  end

  if mark.start_with?("#{RELEASES_IF_MARK}(") and flagged(mark, RELEASES_IF_MARK, params).empty?
    return "CC_RELEASES_IF(lock, flag) needs a parameter as its flag: #{mark}"
  end

  return "CC_TRIES(lock) names one lock: #{mark}" if mark.start_with?("#{TRIES_MARK}(") and tried(mark).empty?

  ""
end

# The lock and the flag of a mark `acquires_if(lock, *flag)` or `releases_if(lock, flag)` (`word`), with the flag a
# parameter of `params`: [lock, flag], or [] when the mark is not of that form.
def flagged(mark: String, word: String, params: List[String]) -> List[String]
  parts = inside_of(mark, word)
  return [] if parts.size != 2 or parts[0] == ""

  flag = parts[1]
  if word == ACQUIRES_IF_MARK
    return [] if not flag.start_with?("*")

    flag = flag.slice(1, flag.length - 1).strip
  end

  return [] if not params.include?(flag)

  [parts[0], flag]
end

# The lock of a mark `tries(lock)`, or [] when it does not name one lock.
def tried(mark: String) -> List[String]
  parts = inside_of(mark, TRIES_MARK)
  return [] if parts.size != 1 or parts[0] == ""

  parts
end

# The texts between the commas of a mark `word(a, b)`, stripped; [] for another mark.
def inside_of(mark: String, word: String) -> List[String]
  return [] if not mark.start_with?("#{word}(") or not mark.end_with?(")")

  inside = mark.slice(word.length + 1, mark.length - word.length - 2)
  inside.split(",").map do |text| text.strip end
end

def lock_mark?(mark: String) -> Bool = mark.start_with?("#{QUIET_MARK}(") or mark.start_with?("#{LEVEL_MARK}(")

# What is wrong with a lock mark, or "".
def mark_error(mark: LockMark) -> String
  # A field of a struct with no name and no typedef has the class `.field`, which no other struct can name.
  if mark.class == "" or mark.class.start_with?(".")
    return "#{mark.named}: a lock mark needs a field of a named struct or a global"
  end

  if mark.mark.start_with?("#{QUIET_MARK}(") and mark.mark != "#{QUIET_MARK}()"
    return "#{mark.named}: CC_NO_SYSCALL_UNDER() on a lock names no lock: #{mark.mark}"
  end

  if mark.mark.start_with?("#{LEVEL_MARK}(")
    inside = mark.mark.slice(LEVEL_MARK.length + 1, mark.mark.length - LEVEL_MARK.length - 2).strip
    digits = inside != "" and inside.split("").all? do |c| c.code >= 48 and c.code <= 57 end
    if not digits or not mark.mark.end_with?(")")
      return "#{mark.named}: CC_LOCK_LEVEL takes a decimal number: #{mark.mark}"
    end
  end

  ""
end

# The locks of an annotation `acquires(a, b)` or `releases(a)`, and the lock of `acquires_if(lock, *flag)`,
# `releases_if(lock, flag)` or `tries(lock)` when it can be read (`function_mark_error`); none for another one.
def annotated(mark: String, params: List[String]) -> List[Flow.Annotated]
  for word in [ACQUIRES_IF_MARK, RELEASES_IF_MARK]
    found = flagged(mark, word, params)
    if not found.empty?
      return [Flow.Annotated(text: found[0], params: params, takes: word == ACQUIRES_IF_MARK, flag: found[1])]
    end
  end

  tries = tried(mark)
  return [Flow.Annotated(text: tries[0], params: params, takes: true, tries: true)] if not tries.empty?

  for word in LOCK_MARKS.keys
    if mark.start_with?("#{word}(") and mark.end_with?(")")
      inside = mark.slice(word.length + 1, mark.length - word.length - 2)
      stripped = inside.split(",").map do |text| text.strip end
      texts = stripped.select do |text| text != "" end
      return texts.map do |text| Flow.Annotated(text: text, params: params, takes: LOCK_MARKS[word]) end
    end
  end

  []
end

# The wrappers that the entries write; the settings only hold valid ones.
def parsed_wrappers(texts: List[String]) -> List[Config.Wrapper]
  found: List[Config.Wrapper] = []
  for text in texts
    case Config.wrapper_of(text)
      some(wrapper) -> found = found.push(wrapper)
      none -> next
    end
  end

  found
end

# The lock of each wrapper of `[assume] acquires`, `releases` and `tries` that the unit declares, as the mark would
# give it: the parameter at the place of the entry. A function gets one, whatever the number of its declarations: not
# when it has a lock of that kind from the C already (CC_ACQUIRES, CC_RELEASES), and not twice when it is listed
# twice. A bare name is every function of that name; `name@path` tells static functions apart, by the file of their
# key, and a function with external linkage is one in the whole project, so its path is only checked against the
# declarations of the project (`Effects.missing_assumed`). A declaration with fewer named parameters than the place
# gets none. A wrapper that names a function the C marks CC_TRIES (`acquires`), CC_ACQUIRES (`tries`) or
# CC_ACQUIRES_IF (either) is an error instead of a silent drop, once for each function.
def with_assumed_locks(
  callees: Map[String, Flow.Callee],
  tables: Tables,
  globals: Map[String, String],
  declarations: List[JSON.Value],
  wrappers: Wrappers,
) -> AssumedLocks
  found = AssumedLocks(callees: callees, errors: [])
  for wrapper in wrappers.acquires
    found = with_assumed_lock(found.callees, tables, globals, declarations, wrapper, true, false, found.errors)
  end

  for wrapper in wrappers.releases
    found = with_assumed_lock(found.callees, tables, globals, declarations, wrapper, false, false, found.errors)
  end

  for wrapper in wrappers.tries
    found = with_assumed_lock(found.callees, tables, globals, declarations, wrapper, true, true, found.errors)
  end

  found
end

def with_assumed_lock(
  callees: Map[String, Flow.Callee],
  tables: Tables,
  globals: Map[String, String],
  declarations: List[JSON.Value],
  wrapper: Config.Wrapper,
  takes: Bool,
  tries: Bool,
  errors: List[MarkError],
) -> AssumedLocks
  found = callees
  grown = errors
  reported: Set[String] = Set.new([])
  for node in declarations
    next if Ast.text(node, "name") != wrapper.name

    key = function_key(tables, wrapper.name)
    names = Flow.params_named(node)
    known = found.get(key).unwrap_or(Flow.Callee(locks: [], stops: false))
    conflict = ""
    if wrapper.index < names.size and static_file_matches?(key, wrapper.tail)
      if takes and not tries and known.locks.any? do |l| l.tries end
        conflict = "#{wrapper.name}: assume.acquires names a function marked CC_TRIES"
      elsif takes and not tries and known.locks.any? do |l| l.takes and l.flag != "" end
        conflict = "#{wrapper.name}: assume.acquires names a function marked CC_ACQUIRES_IF"
      end

      if tries and known.locks.any? do |l| l.takes and l.flag != "" end
        conflict = "#{wrapper.name}: assume.tries names a function marked CC_ACQUIRES_IF"
      elsif tries and known.locks.any? do |l| l.takes and l.flag == "" and not l.tries end
        conflict = "#{wrapper.name}: assume.tries names a function marked CC_ACQUIRES"
      end
    end

    if conflict != "" and not reported.include?(key)
      grown = grown.push(MarkError(file: Ast.place_of(node).file, message: conflict))
      reported = reported.add(key)
    end

    if (
      wrapper.index >= names.size or
      not static_file_matches?(key, wrapper.tail) or
      known.locks.any? do |l| l.takes == takes and l.pair == "" end
    )
      next
    end

    params = names.take(wrapper.index).concat([ASSUMED_LOCK]).concat(names.drop(wrapper.index + 1))
    class = class_of_text(tables, globals, ASSUMED_LOCK, params, param_types_of(node))
    lock = Flow.Annotated(text: ASSUMED_LOCK, params: params, takes: takes, class: class, tries: tries)
    found = found.put(key, Flow.Callee(locks: known.locks.push(lock), stops: known.stops))
  end

  AssumedLocks(callees: found, errors: grown)
end

# Whether the key of a function is not that of a static one (`name`), or the file of the static function ends with the
# path `tail` ("" matches any).
def static_file_matches?(key: String, tail: String) -> Bool
  case key.index_of("@")
    some(at) ->
      file = key.slice(at + 1, key.length - at - 1)
      tail == "" or file == tail or file.end_with?("/#{tail}")
    none -> true
  end
end

# The marks of the wrappers of `[assume]` on a function, as `CC_ACQUIRES`, `CC_RELEASES` and `CC_TRIES` would put
# them.
def with_assumed_marks(ctx: Flow.Context, function: Function) -> Function
  callee_locks = ctx.callees.get(function.key).map do |c| c.locks end
  locks = callee_locks.unwrap_or([])
  marks = function.marks
  for lock in locks
    if lock.text == ASSUMED_LOCK
      word = "releases"
      if lock.tries
        word = TRIES_MARK
      elsif lock.takes
        word = "acquires"
      end

      marks = marks.push("#{word}(#{lock.text})")
    end
  end

  function.with(marks: marks.uniq)
end

def own_marks(node: JSON.Value) -> List[String]
  written = Ast.children(node).select do |child|
    Ast.kind(child) == "DeprecatedAttr" and not Ast.flag?(child, "inherited")
  end

  written.map(&mark_of).select do |mark| mark != "" end
end

# The text of an annotation after `cchecker:`, or "" for another `deprecated` attribute.
def mark_of(attribute: JSON.Value) -> String
  message = Ast.text(attribute, "message")
  return "" if not message.start_with?(MARK_PREFIX)

  message.slice(MARK_PREFIX.length, message.length - MARK_PREFIX.length)
end

def param_types_of(node: JSON.Value) -> List[String]
  parameters = Ast.children(node).select do |child| Ast.kind(child) == "ParmVarDecl" end
  parameters.map do |child| Ast.text(JSON.get(child, "type").unwrap_or(JSON.from("")), "qualType") end
end

def tables_of(nodes: List[JSON.Value]) -> Tables
  static_variables: Map[String, String] = {}
  for node in nodes
    if Ast.kind(node) == "VarDecl" and Ast.text(node, "storageClass") == "static"
      name = Ast.text(node, "name")
      if not static_variables.key?(name)
        static_variables = static_variables.put(name, "#{name}@#{Ast.place_of(node).file}")
      end
    end
  end

  records = records_of(nodes)
  field_slots: Map[String, String] = {}
  by_type: Map[String, Record] = {}
  for record in records.values
    by_type = by_type.put(record.name, record)
    for i in 0...record.fields.size
      field_slots = field_slots.put(record.field_ids[i], "field:#{record.name}.#{record.fields[i]}")
    end
  end

  # A typedef of a named struct (`typedef struct runtime runtime_t`) is another name of its type.
  for node in nodes
    if Ast.kind(node) == "TypedefDecl"
      case records.get(record_id_of(node))
        some(record) -> by_type = by_type.put(Ast.text(node, "name"), record)
        none -> next
      end
    end
  end

  Tables(
    static_functions: static_functions_of(nodes),
    static_variables: static_variables,
    field_slots: field_slots,
    records: by_type,
    record_ids: records,
  )
end

# The keys of the static functions by name. A static function is keyed by the file of its definition, its own file: a
# header can declare a static function that each file including it defines in its own way.
def static_functions_of(nodes: List[JSON.Value]) -> Map[String, String]
  keys: Map[String, String] = {}
  statics = nodes.select do |node| Ast.kind(node) == "FunctionDecl" and Ast.text(node, "storageClass") == "static" end
  for node in statics.select(&defines?).concat(statics)
    name = Ast.text(node, "name")
    if not keys.key?(name)
      keys = keys.put(name, "#{name}@#{Ast.place_of(node).file}")
    end
  end

  keys
end

def defines?(node: JSON.Value) -> Bool = Ast.children(node).any? do |child| Ast.kind(child) == "CompoundStmt" end

# The records of the unit by id, nested ones included. An anonymous one takes the name of a typedef of it.
def records_of(nodes: List[JSON.Value]) -> Map[String, Record]
  # The typedef names come first, so that a record nested in an anonymous typedef'd one takes the typedef name too.
  aliases: Map[String, String] = {}
  for node in nodes
    if Ast.kind(node) == "TypedefDecl" and not aliases.key?(record_id_of(node))
      aliases = aliases.put(record_id_of(node), Ast.text(node, "name"))
    end
  end

  records: Map[String, Record] = {}
  for nested in record_decls(nodes, "", aliases)
    node = nested.node
    if has_fields?(node)
      # An unnamed bit-field takes no item of an initializer; the field of an anonymous union or struct does.
      fields = Ast.children(node).select do |child|
        Ast.kind(child) == "FieldDecl" and not unnamed_bit_field?(child)
      end

      records = records.put(
        Ast.text(node, "id"),
        Record(
          name: nested.name,
          field_ids: fields.map do |f| Ast.text(f, "id") end,
          fields: fields.map do |f| Ast.text(f, "name") end,
          types: fields.map do |f| Ast.text(JSON.get(f, "type").unwrap_or(JSON.from("")), "qualType") end,
          desugared: fields.map do |f| Ast.text(JSON.get(f, "type").unwrap_or(JSON.from("")), "desugaredQualType") end,
          union: Ast.text(node, "tagUsed") == "union",
        ),
      )
    end
  end

  records
end

# `id` when it is one of the records in `owning`, else "".
def owning_or_none(owning: Set[String], id: String) -> String
  return id if owning.include?(id)

  ""
end

# The records at the top level and those declared in them, each with its name (see Nested). The fields of
# an anonymous union or struct are read as fields of the record it is in, as C reads them.
def record_decls(nodes: List[JSON.Value], parent: String, aliases: Map[String, String] = {}) -> List[Nested]
  found: List[Nested] = []
  for node in nodes
    if Ast.kind(node) == "RecordDecl"
      name = Ast.text(node, "name")
      if name == ""
        name = aliases.get(Ast.text(node, "id")).unwrap_or(parent)
      end

      found = found.push(Nested(node: node, name: name)).concat(record_decls(Ast.children(node), name, aliases))
    end
  end

  found
end

def unnamed_bit_field?(node: JSON.Value) -> Bool = Ast.text(node, "name") == "" and Ast.flag?(node, "isBitfield")

def has_fields?(node: JSON.Value) -> Bool = Ast.children(node).any? do |child| Ast.kind(child) == "FieldDecl" end

# The record that a typedef names: the `decl` of the RecordType in its type.
def record_id_of(node: JSON.Value) -> String
  for child in Flow.descendants(Ast.children(node))
    if Ast.kind(child) == "RecordType"
      case JSON.get(child, "decl")
        ok(decl) -> return Ast.text(decl, "id")
        error(_) -> next
      end
    end
  end

  ""
end

# The record that the type of each local variable, initializer, compound literal and `sizeof` of a type in the
# function bodies names, by the id of the node: a tag or a typedef name is looked up in the blocks around the node, as
# C does, then at the top level, so a tag or a typedef of a block that shadows another one is its own record. An
# unnamed struct is the one declared with the variable (`struct { ... } p`), or the unnamed member that the item of an
# initializer gives. A variable is left out when a field it reads (`p.f`) or an item of its initializer does not fit
# the record: clang's AST has no node for a tag declared in a parameter list (`void f(struct pair { int k; } x)`), so
# its name finds the top-level tag instead. The parameters of a function are walked before its body, in the scope of
# the file. A local array of structs of a constant size (`struct pair a[2]`) is typed by the record of its items.
def typed_of(nodes: List[JSON.Value], functions: List[JSON.Value], records: Map[String, Record]) -> Typed
  bodies = functions.flat_map do |n| Ast.children(n).select do |child| Ast.kind(child) == "CompoundStmt" end end
  tags: Map[String, String] = {}
  for nested in record_decls(nodes, "")
    name = Ast.text(nested.node, "name")
    if name != "" and (has_fields?(nested.node) or not tags.key?(name))
      tags = tags.put(name, Ast.text(nested.node, "id"))
    end
  end

  typedefs: Map[String, String] = {}
  for node in nodes
    if Ast.kind(node) == "TypedefDecl"
      typedefs = typedefs.put(Ast.text(node, "name"), typedef_record(node))
    end
  end

  members: Map[String, String] = {}
  for nested in record_decls(nodes.concat(Flow.descendants(bodies)), "")
    members = unnamed_members(members, nested.node)
  end

  t = Typing(tags: [tags], typedefs: [typedefs], members: members, records: records, unfit: Set.new([]))
  for nested in record_decls(nodes, "")
    t = typed_fields(t, nested.node)
  end

  for function in functions
    parts = Ast.children(function)
    if parts.any? do |child| Ast.kind(child) == "CompoundStmt" end
      for child in parts
        if Ast.kind(child) == "ParmVarDecl"
          t = typed_variable(t, child, "")
        elsif Ast.kind(child) == "CompoundStmt"
          t = typed_in(t, child, "")
        end
      end
    end
  end

  typed: Map[String, String] = {}
  for id in t.found.keys
    if not t.unfit.include?(id)
      typed = typed.put(id, t.found[id])
    end
  end

  Typed(found: typed, lengths: t.lengths)
end

# `members` with each field of a record whose type is the unnamed record declared just before it, by the id of the
# field (`struct { ... };` in a struct, or `struct { ... } in;`).
def unnamed_members(members: Map[String, String], node: JSON.Value) -> Map[String, String]
  found = members
  unnamed = ""
  for child in Ast.children(node)
    if Ast.kind(child) == "RecordDecl"
      unnamed = ""
      if Ast.text(child, "name") == ""
        unnamed = Ast.text(child, "id")
      end
    elsif Ast.kind(child) == "FieldDecl" and unnamed != "" and unnamed_type?(type_text(child))
      found = found.put(Ast.text(child, "id"), unnamed)
    end
  end

  found
end

# Whether a statement opens a scope of tags and typedef names: a block, a `for` (a tag declared in its clauses is
# not seen after it), and a selection or iteration statement whose condition declares a tag (`if (sizeof(struct q {
# int k; }))`), which C makes a block too. Any other such statement declares nothing of its own: a body that is not a
# block cannot be a declaration.
def opens_scope?(node: JSON.Value) -> Bool
  kind = Ast.kind(node)
  return true if kind == "CompoundStmt" or kind == "ForStmt"

  return false if not CONDITIONED.include?(kind) or Ast.children(node).empty?

  condition = Ast.children(node).first
  if kind == "DoStmt"
    condition = Ast.children(node).last
  end

  Flow.descendants([condition]).any? do |n| Ast.kind(n) == "RecordDecl" end
end

# The walk of `typed_of` through a node. `given` is the record that the node around it says an unnamed type is.
def typed_in(t: Typing, node: JSON.Value, given: String) -> Typing
  if opens_scope?(node)
    inner = t.with(tags: t.tags.push({}), typedefs: t.typedefs.push({}))
    for child in Ast.children(node)
      inner = typed_in(inner, child, "")
    end

    return inner.with(tags: t.tags, typedefs: t.typedefs)
  end

  case Ast.kind(node)
    "DeclStmt" ->
      walked = t
      unnamed = ""
      for child in Ast.children(node)
        case Ast.kind(child)
          "RecordDecl" ->
            walked = declared_tags(walked, child)
            for nested in record_decls([child], "")
              walked = typed_fields(walked, nested.node)
            end

            if Ast.text(child, "name") == ""
              unnamed = Ast.text(child, "id")
            end

          "TypedefDecl" ->
            scope = walked.typedefs.last.put(Ast.text(child, "name"), typedef_record(child))
            walked = walked.with(typedefs: walked.typedefs.set(walked.typedefs.size - 1, scope))
          "VarDecl" -> walked = typed_variable(walked, child, unnamed)
          _ -> walked = typed_in(walked, child, "")
        end
      end

      walked
    "InitListExpr" ->
      id = record_named(t, JSON.get(node, "type").unwrap_or(JSON.from("")), given)
      walked = t
      if id != ""
        walked = walked.with(found: walked.found.put(Ast.text(node, "id"), id))
      end

      items = Ast.children(node)
      record_fields = t.records.get(id).map do |record| record.field_ids end
      fields = record_fields.unwrap_or([])
      for i in 0...items.size
        member = ""
        if i < fields.size
          member = t.members.get(fields[i], "")
        end

        walked = typed_in(walked, items[i], member)
      end

      walked
    "MemberExpr" ->
      # A field the record of the variable does not have: the variable is of another record.
      base = Flow.see_through(Ast.children(node).first)
      if Ast.kind(base) == "ArraySubscriptExpr"
        base = Flow.see_through(Ast.children(base).first)
      end

      walked = t
      if not Ast.flag?(node, "isArrow") and Ast.kind(base) == "DeclRefExpr"
        var = Ast.referenced_id(base)
        var_fields = t.records.get(t.found.get(var, "")).map do |record| record.field_ids end
        fields = var_fields.unwrap_or([])
        if t.found.key?(var) and not fields.include?(Ast.text(node, "referencedMemberDecl"))
          walked = walked.with(unfit: walked.unfit.add(var))
        end
      end

      typed_children(walked, node)
    "UnaryExprOrTypeTraitExpr" ->
      walked = t
      case JSON.get(node, "argType")
        ok(type) ->
          id = record_named(t, type, "")
          if id != ""
            walked = walked.with(found: walked.found.put(Ast.text(node, "id"), id))
          end

        error(_) -> walked = walked
      end

      typed_children(walked, node)
    _ -> typed_children(t, node)
  end
end

# `t` with the record of each field of a record declaration that is a struct or a union by value (`struct pair
# inner;`, or an unnamed member), as C finds its type where the field is declared.
def typed_fields(t: Typing, node: JSON.Value) -> Typing
  found = t.found
  fields = Ast.children(node).select do |child| Ast.kind(child) == "FieldDecl" end
  for field in fields
    id = record_named(t, JSON.get(field, "type").unwrap_or(JSON.from("")), t.members.get(Ast.text(field, "id"), ""))
    if id != ""
      found = found.put(Ast.text(field, "id"), id)
    end
  end

  t.with(found: found)
end

def typed_children(t: Typing, node: JSON.Value) -> Typing
  walked = t
  for child in Ast.children(node)
    walked = typed_in(walked, child, "")
  end

  walked
end

# A local variable or a parameter and its initializer. A variable whose initializer has an item that does not fit the
# field it gives a value to is of another record. An array of structs of a constant size is typed by the record of
# its items, and each item of its initializer that is a list must fit that record.
def typed_variable(t: Typing, node: JSON.Value, unnamed: String) -> Typing
  type = JSON.get(node, "type").unwrap_or(JSON.from(""))
  length = array_length(Ast.text(type, "qualType"))
  if length < 0
    length = array_length(Ast.text(type, "desugaredQualType"))
  end

  id = ""
  if length > 0
    # A typedef of an array (`typedef struct pair two[2]`) shows the array without its typedefs only.
    written = Ast.text(type, "qualType")
    if array_length(written) < 0
      written = Ast.text(type, "desugaredQualType")
    end

    id = record_of_text(t, item_type(written), item_type(Ast.text(type, "desugaredQualType")), unnamed)
  elsif length < 0
    id = record_named(t, type, unnamed)
  end

  walked = t
  if id != ""
    walked = walked.with(found: walked.found.put(Ast.text(node, "id"), id))
    if length > 0
      walked = walked.with(lengths: walked.lengths.put(Ast.text(node, "id"), length))
    end
  end

  for child in Ast.children(node)
    walked = typed_in(walked, child, id)
    lists = [child]
    if length > 0
      lists = Ast.children(child).select do |item| Ast.kind(item) == "InitListExpr" end
    end

    if Ast.kind(child) == "InitListExpr" and not lists.all? do |list| fits?(walked, id, list) end
      walked = walked.with(unfit: walked.unfit.add(Ast.text(node, "id")))
    end
  end

  walked
end

# The number of items of an array type of one constant size (`struct pair[2]`): -1 for a type that is no array, 0 for
# any other array (a size that is not a number, `struct pair[n]`, or one of arrays, `struct pair[2][3]`).
def array_length(text: String) -> Int
  return -1 if not text.end_with?("]")

  open = text.split("[")
  return 0 if open.size != 2

  open[1].slice(0, open[1].length - 1).to_i.unwrap_or(0)
end

# The type of the items of an array type (`struct pair` for `struct pair[2]`), or the type itself.
def item_type(text: String) -> String = text.split("[").first.strip

# Whether each item of an initializer has the type of the field it gives a value to. A union's names its field.
def fits?(t: Typing, id: String, init: JSON.Value) -> Bool
  case t.records.get(id)
    some(record) ->
      return true if JSON.get(init, "field").ok?

      items = Ast.children(init)
      return false if items.size > record.field_ids.size

      for i in 0...items.size
        return false if same_type(type_text(items[i])) != same_type(field_type(record, i))
      end

      true
    none -> true
  end
end

# The type of the field `i` of a record without its typedefs.
def field_type(record: Record, i: Int) -> String
  return record.desugared[i] if i < record.desugared.size and record.desugared[i] != ""

  return record.types[i] if i < record.types.size

  ""
end

# A type without its qualifiers and spaces, as two types that a value converts between without a cast compare.
def same_type(text: String) -> String
  words = text.replace("*", " * ").split(" ").select do |word| word != "" and not VALUE_QUALIFIERS.include?(word) end
  words.join("")
end

# The type of a node without its typedefs.
def type_text(node: JSON.Value) -> String
  type = JSON.get(node, "type").unwrap_or(JSON.from(""))
  desugared = Ast.text(type, "desugaredQualType")
  return desugared if desugared != ""

  Ast.text(type, "qualType")
end

# The scope of `t` with the tags that a record declaration in a block declares: its own (a definition, or a first
# declaration of the name) and those of the named records in it, which C puts in the same scope.
def declared_tags(t: Typing, node: JSON.Value) -> Typing
  scope = t.tags.last
  for nested in record_decls([node], "")
    name = Ast.text(nested.node, "name")
    if name != "" and (has_fields?(nested.node) or tag_of(t, name) == "")
      scope = scope.put(name, Ast.text(nested.node, "id"))
    end
  end

  t.with(tags: t.tags.set(t.tags.size - 1, scope))
end

# The record that a type names, as `typed_of` finds it; `unnamed` for an unnamed struct, "" for any other type (a
# pointer, an array, a number).
def record_named(t: Typing, type: JSON.Value, unnamed: String) -> String
  record_of_text(t, Ast.text(type, "qualType"), Ast.text(type, "desugaredQualType"), unnamed)
end

# `record_named` of a type as clang writes it, and without its typedefs (`desugared`).
def record_of_text(t: Typing, written: String, desugared: String, unnamed: String) -> String
  text = without_qualifiers(written)
  if text.start_with?("typeof") or text.start_with?("__typeof")
    text = without_qualifiers(desugared)
  end

  for word in ["struct ", "union "]
    if text.start_with?(word)
      tag = text.slice(word.length, text.length - word.length)
      return unnamed if unnamed_type?(text)

      return "" if not identifier?(tag)

      return tag_of(t, tag)
    end
  end

  return "" if not identifier?(text)

  i = t.typedefs.size - 1
  while i >= 0
    case t.typedefs[i].get(text)
      some(id) -> return id
      none -> i -= 1
    end
  end

  ""
end

# The record of a tag in the blocks around, then at the top level; "" when there is none.
def tag_of(t: Typing, name: String) -> String
  i = t.tags.size - 1
  while i >= 0
    case t.tags[i].get(name)
      some(id) -> return id
      none -> i -= 1
    end
  end

  ""
end

# The record a typedef names: "" for a pointer, an array or any other type that is not a struct or a union. clang
# writes the type of a typedef of an unnamed struct with the typedef's name (`struct pair`, without typedefs `pair`),
# so either form may be the one that shows the struct.
def typedef_record(node: JSON.Value) -> String
  type = JSON.get(node, "type").unwrap_or(JSON.from(""))
  return "" if not [Ast.text(type, "qualType"), Ast.text(type, "desugaredQualType")].any?(&record_type?)

  record_id_of(node)
end

# Whether a type is a struct or a union itself, not a pointer to one or an array of them.
def record_type?(text: String) -> Bool
  bare = without_qualifiers(text)
  return false if not (bare.start_with?("struct ") or bare.start_with?("union "))

  identifier?(bare.split(" ").drop(1).join(" ")) or unnamed_type?(bare)
end

# Whether a type is an unnamed struct or union as clang writes it: `struct (unnamed struct at f.c:3:5)`, or `struct
# conn::(anonymous at f.c:3:5)` for a member.
def unnamed_type?(text: String) -> Bool
  bare = without_qualifiers(text)
  (bare.include?("(unnamed ") or bare.include?("(anonymous ")) and bare.end_with?(")")
end

def identifier?(text: String) -> Bool
  text != "" and text.split("").all? do |c| c == "_" or IDENTIFIER_CHARS.include?(c.downcase) end
end

# A type without the qualifiers in front of it (`const struct pair` is `struct pair`).
def without_qualifiers(text: String) -> String
  words = text.split(" ")
  start = 0
  while start < words.size and VALUE_QUALIFIERS.include?(words[start])
    start += 1
  end

  words.drop(start).join(" ")
end

def function_of(tables: Tables, node: JSON.Value) -> Function
  name = Ast.text(node, "name")
  place = Ast.place_of(node)
  mark_attrs = Ast.children(node).select do |child|
    Ast.kind(child) == "DeprecatedAttr" and Ast.text(child, "message").start_with?(MARK_PREFIX)
  end

  marks = mark_attrs.map do |child|
    Ast.text(child, "message").slice(MARK_PREFIX.length, Ast.text(child, "message").length - MARK_PREFIX.length)
  end

  Function(
    key: function_key(tables, name),
    name: name,
    file: place.file,
    line: place.line,
    column: place.column,
    defined: Ast.children(node).any? do |child| Ast.kind(child) == "CompoundStmt" end,
    marks: marks,
    noreturn: marks.include?("noreturn") or marks.include?("jumps") or noreturn?(node),
    cold: Ast.children(node).any? do |child| Ast.kind(child) == "ColdAttr" end,
    arity: Flow.params_named(node).size,
  )
end

# A declaration that never returns by an attribute, or by its type, as written or behind a typedef (`fatal_fn die;`).
def noreturn?(node: JSON.Value) -> Bool
  Ast.children(node).any? do |child| NORETURN_ATTRS.include?(Ast.kind(child)) end or Ast.noreturn_type?(node)
end

def in_function(
  tables: Tables,
  callees: Map[String, Flow.Callee],
  key: String,
  node: JSON.Value,
  found: Found,
) -> Found
  params: Map[String, Int] = {}
  parameters = Ast.children(node).select do |child| Ast.kind(child) == "ParmVarDecl" end
  for i in 0...parameters.size
    params = params.put(Ast.text(parameters[i], "name"), i)
  end

  bodies = Ast.children(node).select do |child| Ast.kind(child) == "CompoundStmt" end
  locals_found = Flow.descendants(bodies).select do |n| Ast.kind(n) == "VarDecl" end
  locals = Set.new(locals_found.map do |n| Ast.text(n, "name") end)

  scope = Scope(caller: key, params: params, locals: locals, bodies: bodies, callees: callees)
  walked = found
  for body in bodies
    walked = walk(tables, scope, body, walked)
  end

  walked
end

# Records the calls and the stores of a node and of everything in it.
def walk(tables: Tables, scope: Scope, node: JSON.Value, found: Found) -> Found
  here = case Ast.kind(node)
    "CallExpr" -> with_call(tables, scope, node, found)
    "BinaryOperator" -> with_assignment(tables, scope, node, found)
    "CleanupAttr" -> with_cleanup(tables, scope, node, found)
    "VarDecl" ->
      with_field_stores(
        found,
        node,
        values(node).flat_map do |value| stored(tables, scope, local_slot(scope, node), value) end,
      )
    _ -> found
  end

  walked = here
  for child in Ast.children(node)
    walked = walk(tables, scope, child, walked)
  end

  walked
end

# A direct call also stores the functions it passes in the parameters of the callee.
def with_call(tables: Tables, scope: Scope, node: JSON.Value, found: Found) -> Found
  parts = Ast.children(node)
  return found if parts.empty?

  callee = bare(parts.first)
  if Ast.kind(callee) == "DeclRefExpr" and Ast.referenced_kind(callee) == "FunctionDecl"
    key = function_key(tables, Ast.referenced_name(callee))
    stores: List[Store] = []
    for i in 1...parts.size
      stores = stores.concat(stored(tables, scope, "param:#{key}:#{i - 1}", parts[i]))
    end

    noted = with_callbacks(found, callbacks_of(tables, scope, node, Ast.referenced_name(callee), parts))
    return with_field_stores(noted, node, stores) if async_fs?(Ast.referenced_name(callee), parts)

    call = Call(caller: scope.caller, target: Target.Direct(key))
    if Known.TAKES.include?(Ast.referenced_name(callee)) and parts.size > 1
      klass = lock_class(slot_of(tables, scope, parts[1]).unwrap_or(""))
      call = call.with(locks: [klass])
      if implements_take?(tables, scope, parts[1])
        call = call.with(own_take: true)
      end
    end

    if call.locks.all? do |c| c == "" end
      classes = annotated_lock_classes(tables, scope, key, parts)
      if not classes.empty?
        call = call.with(locks: classes)
        if forwards_all?(tables, scope, key, parts)
          call = call.with(own_take: true)
        end
      end
    end

    # The flags of a call that a flag makes return at once, as the place of its argument says.
    at = Known.FLAG_ARGUMENTS.get(Ast.referenced_name(callee)).unwrap_or(-1)
    if at >= 0 and at + 1 < parts.size
      flag = Known.nonblocking_name(Ast.referenced_name(callee))
      # A mode is one value, not bits to add: only the constant itself names it (`UV_RUN_ONCE | UV_RUN_NOWAIT`
      # does not).
      exact = Known.one_value?(Ast.referenced_name(callee))
      written = flag_values(scope, node, parts[at + 1])
      named = written.all? do |value| names_flag?(value, flag, exact) end
      call = call.with(flags: joined(written, exact), named: named)
    end

    called = noted.with(calls: noted.calls.push(call))
    return with_field_stores(called, node, stores)
  end

  case slot_of(tables, scope, callee)
    some(slot) ->
      place = Ast.start_of(node)
      call = Call(caller: scope.caller, target: Target.Slot(slot), line: place.line, column: place.column)
      found.with(calls: found.calls.push(call))
    none -> found
  end
end

# The classes of the locks a call takes by the plain CC_ACQUIRES marks of the callee, each that can be told: the
# class of the annotation when it has one, else, when the lock is the parameter itself (`*m`, `m[0]`), the class of
# the field or global passed for it. A lock past its parameter (`i->mu`) with no class tells nothing (the argument
# is its container, not the lock), and a plain take that yields no class at all adds "" once: the call then takes a
# lock the rules cannot tell, so it is not short however short its other locks are.
def annotated_lock_classes(tables: Tables, scope: Scope, key: String, parts: List[JSON.Value]) -> List[String]
  case scope.callees.get(key)
    some(callee) ->
      classes: List[String] = []
      for lock in callee.locks
        next if not lock.takes or lock.flag != "" or lock.tries or lock.pair != ""

        if lock.class != ""
          if not classes.include?(lock.class)
            classes = classes.push(lock.class)
          end
        else
          klass = ""
          if lock_path(lock).size == 1
            at = param_at(lock)
            if at >= 0 and at + 1 < parts.size
              klass = lock_class(slot_of(tables, scope, parts[at + 1]).unwrap_or(""))
            end
          end

          if klass != "" and not classes.include?(klass)
            classes = classes.push(klass)
          end

          if klass == "" and not classes.include?("")
            classes = classes.push("")
          end
        end
      end

      classes
    none -> []
  end
end

# Whether a known take in the caller is where the caller itself takes a lock a plain CC_ACQUIRES of its own names:
# the full path of its first argument is the lock's path (`q->mu` is not `q->big`; `*m` is the bare parameter),
# with the argument's parameter put by place, so the names a prototype and the definition give it may differ.
def implements_take?(tables: Tables, scope: Scope, argument: JSON.Value) -> Bool
  case scope.callees.get(scope.caller)
    some(callee) ->
      at = root_param_at(scope, argument)
      return false if at < 0

      path = arg_path(tables, scope, argument)
      return false if path.empty?

      callee.locks.any? do |lock|
        plain = lock.takes and lock.flag == "" and not lock.tries and lock.pair == ""
        plain and at < lock.params.size and lock_path(lock) == [lock.params[at]].concat(path.drop(1))
      end

    none -> false
  end
end

# Whether a call of `key` forwards every lock of its plain CC_ACQUIRES marks to a lock the caller itself takes: for
# each such lock, the argument passed at its parameter (by place) forwards it, by `forwards_lock?`. A lock that
# names no parameter, or that the call passes nothing for, is not forwarded. The graph then ANDs this over the calls
# of each edge, as it does for a known take's `own_take`.
def forwards_all?(tables: Tables, scope: Scope, key: String, parts: List[JSON.Value]) -> Bool
  case scope.callees.get(key)
    some(callee) ->
      plain = callee.locks.select do |lock| lock.takes and lock.flag == "" and not lock.tries and lock.pair == "" end

      return false if plain.empty?

      plain.all? do |lock|
        at = param_at(lock)
        at >= 0 and at + 1 < parts.size and forwards_lock?(tables, scope, lock, parts[at + 1])
      end

    none -> false
  end
end

# Whether the argument passed for a callee's plain lock `lock` forwards a lock the caller itself takes: the callee
# lock instantiated at the argument (the argument put for its root, its tail kept: `*p->big` at `g` is `g->big`, and
# `*m` at `&x->mu` is `x->mu`) is a lock path of the caller, with its root put by place as in `implements_take?`.
# Testing the argument alone would match `*g` for `*p->big` at `g`, although the instantiated lock `g->big` is one
# the caller never takes.
def forwards_lock?(tables: Tables, scope: Scope, lock: Flow.Annotated, argument: JSON.Value) -> Bool
  case scope.callees.get(scope.caller)
    some(caller) ->
      at = root_param_at(scope, argument)
      return false if at < 0

      arg = arg_path(tables, scope, argument)
      return false if arg.empty?

      path = arg.concat(lock_path(lock).drop(1))
      caller.locks.any? do |own|
        plain = own.takes and own.flag == "" and not own.tries and own.pair == ""
        plain and at < own.params.size and lock_path(own) == [own.params[at]].concat(path.drop(1))
      end

    none -> false
  end
end

# The path of an expression after its root, as a lock text writes it: ["q", "mu"] for `&q->mu`, ["m"] for `m`,
# ["p", "m[0]"] for `&p->m[0]`; none when the root is no parameter or a member is no field the tables know.
def arg_path(tables: Tables, scope: Scope, expression: JSON.Value) -> List[String]
  node = bare(expression)
  case Ast.kind(node)
    "DeclRefExpr" ->
      return [Ast.referenced_name(node)] if Ast.referenced_kind(node) == "ParmVarDecl"

      []
    "MemberExpr" ->
      parts = Ast.children(node)
      return [] if parts.empty?

      base = arg_path(tables, scope, parts.first)
      slot = tables.field_slots.get(Ast.text(node, "referencedMemberDecl")).unwrap_or("")
      field = slot.replace("field:", "").split(".").last
      return [] if base.empty? or field == ""

      base.push(field)
    "ArraySubscriptExpr" ->
      parts = Ast.children(node)
      return [] if parts.size < 2

      base = arg_path(tables, scope, parts.first)
      return [] if base.empty?

      suffix = "[]"
      index = bare(parts[1])
      if Ast.kind(index) == "IntegerLiteral"
        suffix = "[#{Ast.text(index, "value")}]"
      end

      base.take(base.size - 1).push(base.last + suffix)
    _ -> []
  end
end

# The place of the parameter an expression starts from; -1 when it starts from no parameter.
def root_param_at(scope: Scope, expression: JSON.Value) -> Int
  node = bare(expression)
  case Ast.kind(node)
    "DeclRefExpr" ->
      return scope.params.get(Ast.referenced_name(node)).unwrap_or(-1) if Ast.referenced_kind(node) == "ParmVarDecl"

      -1
    "MemberExpr" ->
      parts = Ast.children(node)
      return -1 if parts.empty?

      root_param_at(scope, parts.first)
    "ArraySubscriptExpr" ->
      parts = Ast.children(node)
      return -1 if parts.empty?

      root_param_at(scope, parts.first)
    _ -> -1
  end
end

# The place of the parameter a lock text starts from, in the names its declaration carried; -1 when it names none.
def param_at(lock: Flow.Annotated) -> Int
  root = lock_path(lock).first.split("[").first
  for i in 0...lock.params.size
    return i if root != "" and lock.params[i] == root
  end

  -1
end

# The path of a lock text after its root: ["m"] for `*m`, ["q", "mu"] for `q->mu`.
def lock_path(lock: Flow.Annotated) -> List[String]
  Flow.shown_of(lock.text).replace("*", "").replace("->", ".").split(".")
end

# The callbacks of a call of libuv that runs them on the loop. A null pointer (`NULL`, 0) is no callback.
def callbacks_of(
  tables: Tables,
  scope: Scope,
  node: JSON.Value,
  name: String,
  parts: List[JSON.Value],
) -> List[Callback]
  places = Known.LOOP_CALLBACKS.get(name).unwrap_or([])
  return [] if places.empty?

  # The place of the call: where its macro was expanded, when a macro wrote it.
  place = Ast.start_of(node)
  found: List[Callback] = []
  for argument in places
    if argument + 1 < parts.size and not null?(parts[argument + 1])
      sources = stored(tables, scope, CALLBACK_SLOT, parts[argument + 1]).map do |store| store.source end
      found = found.push(
        Callback(call: name, argument: argument, file: place.file, line: place.line, sources: sources),
      )
    end
  end

  found
end

def null?(node: JSON.Value) -> Bool
  value = bare(node)
  Ast.kind(value) == "IntegerLiteral" and Ast.text(value, "value") == "0"
end

def with_callbacks(found: Found, callbacks: List[Callback]) -> Found
  found.with(callbacks: found.callbacks.concat(callbacks))
end

# Records the stores of a node (a variable with an initializer, an assignment). A store in a field that libuv calls on
# the loop (`Known.LOOP_CALLBACK_FIELDS`) is also a callback, placed at the node, with the field in `call` and -1 as
# its argument place: a later call (`uv_spawn`) reads the field, so no argument of the node holds it.
def with_field_stores(found: Found, node: JSON.Value, stores: List[Store]) -> Found
  place = Ast.start_of(node)
  callbacks = stores.flat_map do |store|
    case Known.LOOP_CALLBACK_FIELDS.get(store.slot)
      some(field) -> [Callback(call: field, argument: -1, file: place.file, line: place.line, sources: [store.source])]
      none -> []
    end
  end

  with_callbacks(with_stores(found, stores), callbacks)
end

# The value of an integer constant written with literals, `|` and `+` (`O_RDONLY | O_NONBLOCK` once the macros are
# expanded), or -1 for any other expression.
def constant(node: JSON.Value) -> Int
  value = Flow.see_through(node)
  parts = Ast.children(value)
  case Ast.kind(value)
    "IntegerLiteral" -> Ast.text(value, "value").to_i.unwrap_or(-1)
    "BinaryOperator" ->
      opcode = Ast.text(value, "opcode")
      return -1 if parts.size != 2 or (opcode != "|" and opcode != "+")

      left = constant(parts[0])
      right = constant(parts[1])
      return -1 if left < 0 or right < 0

      return left + right if opcode == "+"

      Int.bit_or(left, right)
    _ -> -1
  end
end

# The values a flag argument may have: the argument itself, or, for a local variable that gets only constants (no
# `&`, `++` or `op=`) and gets one before the call on every path, the constants it gets.
def flag_values(scope: Scope, call: JSON.Value, argument: JSON.Value) -> List[JSON.Value]
  value = Flow.see_through(argument)
  return [argument] if Ast.kind(value) != "DeclRefExpr" or Ast.referenced_kind(value) != "VarDecl"

  id = Ast.referenced_id(value)
  nodes = Flow.descendants(scope.bodies)
  declared = nodes.select do |n| Ast.kind(n) == "VarDecl" and Ast.text(n, "id") == id end
  # A goto may jump over the store that would come first; a static variable keeps the value of another call, and an
  # extern one is stored by other functions too; an asm statement may store what it names.
  if (
    declared.empty? or
    not ["", "auto", "register"].include?(Ast.text(declared.first, "storageClass")) or
    nodes.any? do |n| Ast.kind(n) == "GotoStmt" or Ast.kind(n) == "IndirectGotoStmt" end or
    nodes.any? do |n| Ast.kind(n).end_with?("AsmStmt") and Flow.descendants([n]).any? do |d| refers?(d, id) end end
  )
    return [argument]
  end

  stored: List[JSON.Value] = values(declared.first)
  for n in nodes
    parts = Ast.children(n)
    kind = Ast.kind(n)
    opcode = Ast.text(n, "opcode")
    if kind == "BinaryOperator" and opcode == "=" and refers?(parts.first, id)
      stored = stored.push(parts.last)
    elsif kind == "CompoundAssignOperator" and refers?(parts.first, id)
      return [argument]
    elsif kind == "UnaryOperator" and opcode != "-" and opcode != "!" and opcode != "~" and refers?(parts.first, id)
      return [argument]
    end
  end

  return [argument] if stored.empty? or not first_on_every_path?(scope.bodies, call, id)

  stored
end

# Whether an expression is the variable of declaration `id`, as it is.
def refers?(node: JSON.Value, id: String) -> Bool
  value = Flow.see_through(node)
  Ast.kind(value) == "DeclRefExpr" and Ast.referenced_id(value) == id
end

# Whether the variable `id` gets a value before `call` on every path: a statement that stores it comes before the
# call in a block that holds both, and no `case` or `default` of a switch outside that statement comes between them.
def first_on_every_path?(bodies: List[JSON.Value], call: JSON.Value, id: String) -> Bool
  chain: List[JSON.Value] = []
  for body in bodies
    chain = chain.concat(path_to(body, Ast.text(call, "id")))
  end

  for i in 0...(chain.size - 1)
    block = chain[i]
    if Ast.kind(block) == "CompoundStmt"
      parts = Ast.children(block)
      inner = Ast.text(chain[i + 1], "id")
      before = parts.take_while do |part| Ast.text(part, "id") != inner end
      at = before.size
      # The nearest store: a `case` between it and the call is between any earlier one and the call too.
      j = at - 1
      while j >= 0
        return not parts.drop(j + 1).take(at - j).any?(&labelled?) if stores?(parts[j], id)

        j -= 1
      end
    end
  end

  false
end

# The nodes from `node` down to the one whose id is `id`, or none when it is not inside.
def path_to(node: JSON.Value, id: String) -> List[JSON.Value]
  return [node] if Ast.text(node, "id") == id

  for child in Ast.children(node)
    below = path_to(child, id)
    return [node].concat(below) if not below.empty?
  end

  []
end

# Whether a statement stores the variable `id`: an assignment, or a declaration with a value.
def stores?(statement: JSON.Value, id: String) -> Bool
  value = Flow.see_through(statement)
  if Ast.kind(value) == "BinaryOperator" and Ast.text(value, "opcode") == "="
    return refers?(Ast.children(value).first, id)
  end

  (
    Ast.kind(value) == "DeclStmt" and
    Ast.children(value).any? do |decl| Ast.text(decl, "id") == id and not values(decl).empty? end
  )
end

# Whether a statement holds a `case` or `default` of a switch outside it: a switch may jump there. Those of a switch
# inside it are reached only through that switch.
def labelled?(statement: JSON.Value) -> Bool
  kind = Ast.kind(statement)
  return true if kind == "CaseStmt" or kind == "DefaultStmt"

  kind != "SwitchStmt" and Ast.children(statement).any?(&labelled?)
end

# The flags of the values of a flag argument: those of the constant bits all of them have (the one value of an
# `exact` mode, when all have it), or -1 when one is not a constant.
def joined(written: List[JSON.Value], exact: Bool) -> Int
  constants = written.map(&constant)
  return -1 if constants.empty? or constants.any? do |c| c < 0 end

  if exact
    return constants.first if constants.all? do |c| c == constants.first end

    return -1
  end

  constants.reduce(constants.first) do |all, c| Int.bit_and(all, c) end
end

# Whether flags joined with `|` or `+` name the constant of an enum `flag` (`MSG_DONTWAIT | MSG_NOSIGNAL`), or,
# when the
# argument is one `exact` value, whether it is that constant alone.
def names_flag?(node: JSON.Value, flag: String, exact: Bool) -> Bool
  value = Flow.see_through(node)
  parts = Ast.children(value)
  case Ast.kind(value)
    "DeclRefExpr" -> Ast.referenced_kind(value) == "EnumConstantDecl" and Ast.referenced_name(value) == flag
    "BinaryOperator" ->
      opcode = Ast.text(value, "opcode")
      not exact and (opcode == "|" or opcode == "+") and parts.any? do |part| names_flag?(part, flag, exact) end
    _ -> false
  end
end

# The class of a lock by its slot: a field (`field:queue.mu`) or a global (`var:big_lock`); "" for a local or a
# parameter, whose lock the rules do not know.
def lock_class(slot: String) -> String
  for prefix in ["field:", "var:"]
    return slot.slice(prefix.length, slot.length - prefix.length) if slot.start_with?(prefix)
  end

  ""
end

# A call of libuv's file functions with a callback, its last argument, only starts the work: the loop runs it on a
# thread of its own. Without one (NULL or 0) it runs at once on the calling thread.
def async_fs?(name: String, parts: List[JSON.Value]) -> Bool
  return false if not name.start_with?("uv_fs_") or parts.size < 2

  last = bare(parts.last)
  not (Ast.kind(last) == "IntegerLiteral" and Ast.text(last, "value") == "0")
end

# `__attribute__((cleanup(f)))` on a variable calls f when the variable goes out of scope.
def with_cleanup(tables: Tables, scope: Scope, node: JSON.Value, found: Found) -> Found
  name = Ast.text(JSON.get(node, "cleanup_function").unwrap_or(JSON.from("")), "name")
  return found if name == ""

  found.with(calls: found.calls.push(Call(caller: scope.caller, target: Target.Direct(function_key(tables, name)))))
end

def with_assignment(tables: Tables, scope: Scope, node: JSON.Value, found: Found) -> Found
  parts = Ast.children(node)
  return found if Ast.text(node, "opcode") != "=" or parts.size != 2

  case slot_of(tables, scope, parts[0])
    some(slot) -> with_field_stores(found, node, stored(tables, scope, slot, parts[1]))
    none -> found
  end
end

def with_stores(found: Found, stores: List[Store]) -> Found = found.with(stores: found.stores.concat(stores))

# What a value stores in a slot: the functions it names, or a copy of the slot it reads. The items of an initializer of
# a struct go to the slots of its fields, and those of an array to the slot of the array.
def stored(tables: Tables, scope: Scope, slot: String, value: JSON.Value) -> List[Store]
  node = bare(value)
  case Ast.kind(node)
    "InitListExpr" -> stored_items(tables, scope, slot, node)
    "DeclRefExpr" ->
      if Ast.referenced_kind(node) == "FunctionDecl"
        return [Store(slot: slot, source: Source.Function(function_key(tables, Ast.referenced_name(node))))]
      end

      copied(tables, scope, slot, node)
    "MemberExpr" -> copied(tables, scope, slot, node)
    "ArraySubscriptExpr" -> copied(tables, scope, slot, node)
    "ConditionalOperator" -> Ast.children(node).drop(1).flat_map do |branch| stored(tables, scope, slot, branch) end
    _ -> []
  end
end

def stored_items(tables: Tables, scope: Scope, slot: String, node: JSON.Value) -> List[Store]
  items = Ast.children(node)
  # The initializer of a union names the field it sets, which need not be the first.
  case JSON.get(node, "field")
    ok(field) ->
      case tables.field_slots.get(Ast.text(field, "id"))
        some(field_slot) -> items.flat_map do |item| stored(tables, scope, field_slot, item) end
        none -> []
      end

    error(_) -> stored_fields(tables, scope, slot, node)
  end
end

def stored_fields(tables: Tables, scope: Scope, slot: String, node: JSON.Value) -> List[Store]
  items = Ast.children(node)
  case record_of(tables, node)
    some(record) ->
      stores: List[Store] = []
      for i in 0...[items.size, record.fields.size].min.unwrap_or(0)
        stores = stores.concat(stored(tables, scope, "field:#{record.name}.#{record.fields[i]}", items[i]))
      end

      stores
    none -> items.flat_map do |item| stored(tables, scope, slot, item) end
  end
end

# Only a function pointer is followed: a copy of any other value stores nothing.
def copied(tables: Tables, scope: Scope, slot: String, node: JSON.Value) -> List[Store]
  return [] if not function_pointer?(node)

  case slot_of(tables, scope, node)
    some(from) if from != slot -> [Store(slot: slot, source: Source.Copy(from))]
    _ -> []
  end
end

# The slot that an expression reads or writes: a parameter, a variable, a field, or an item of one of them.
def slot_of(tables: Tables, scope: Scope, expression: JSON.Value) -> Optional[String]
  node = bare(expression)
  case Ast.kind(node)
    "DeclRefExpr" -> named_slot(tables, scope, node)
    "MemberExpr" -> tables.field_slots.get(Ast.text(node, "referencedMemberDecl"))
    "ArraySubscriptExpr" ->
      parts = Ast.children(node)
      return none if parts.empty?

      slot_of(tables, scope, parts.first)
    _ -> none
  end
end

def named_slot(tables: Tables, scope: Scope, node: JSON.Value) -> Optional[String]
  name = Ast.referenced_name(node)
  case Ast.referenced_kind(node)
    "ParmVarDecl" -> scope.params.get(name).map do |i| "param:#{scope.caller}:#{i}" end
    "VarDecl" ->
      return some("local:#{scope.caller}:#{name}") if scope.locals.include?(name)

      some("var:#{variable_key(tables, name)}")
    _ -> none
  end
end

# Whether the type of an expression is a pointer to a function, `int (*)(int)` or `int (*const)(int)`, also under a
# typedef.
def function_pointer?(node: JSON.Value) -> Bool
  type = JSON.get(node, "type").unwrap_or(JSON.from(""))
  pointer_text?(Ast.text(type, "qualType")) or pointer_text?(Ast.text(type, "desugaredQualType"))
end

def pointer_text?(type: String) -> Bool = type.include?("(*") and type.include?(")(")

# What a declaration at the top level of the file reads: no parameters and no local variables.
def file_scope() -> Scope = Scope(caller: "", params: {}, locals: Set.new([]))

def local_slot(scope: Scope, node: JSON.Value) -> String = "local:#{scope.caller}:#{Ast.text(node, "name")}"

# The record of the initializer of a struct, by its type: `struct ops`, `const struct ops` or a typedef name. The
# initializer of a union names its field (`stored_items`).
def record_of(tables: Tables, node: JSON.Value) -> Optional[Record]
  type = JSON.get(node, "type").unwrap_or(JSON.from(""))
  name = Ast.text(type, "qualType")
  for word in ["const ", "volatile ", "struct "]
    name = name.replace(word, "")
  end

  tables.records.get(name.strip)
end

# The expression without the casts, parentheses, `&` and `*` around it, which do not change the function it names.
def bare(node: JSON.Value) -> JSON.Value
  parts = Ast.children(node)
  return node if parts.empty?

  return bare(parts.first) if TRANSPARENT.include?(Ast.kind(node))

  if Ast.kind(node) == "UnaryOperator" and (Ast.text(node, "opcode") == "&" or Ast.text(node, "opcode") == "*")
    return bare(parts.first)
  end

  node
end

# The value of a variable: its children that are no attribute.
def values(node: JSON.Value) -> List[JSON.Value]
  Ast.children(node).select do |child| not Ast.kind(child).end_with?("Attr") end
end

def function_key(tables: Tables, name: String) -> String = tables.static_functions.get(name).unwrap_or(name)

def variable_key(tables: Tables, name: String) -> String = tables.static_variables.get(name).unwrap_or(name)

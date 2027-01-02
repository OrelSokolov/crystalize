# КРИСТАЛИЗАТОР

A **Ruby to Crystal source-to-source converter, written in Ruby**.

Ruby is fast to write, Crystal is fast to run. КРИСТАЛИЗАТОР takes working
Ruby code and emits equivalent, idiomatic Crystal, so hot code can be
moved to a compiled, statically typed language without rewriting it by
hand.

Semantic differences between the languages are not patched inline: they
are delegated to the [ruby.cr](https://github.com/OrelSokolov/ruby.cr)
shard (`Ruby::V2` namespace = pre-3.4 Ruby semantics), which reproduces
Ruby behavior (inspect, Float#round, Integer(), format, Time/Date,
MT19937 Random, Struct, catch/throw) with parity verified against real
Ruby. Whatever the shard lacks gets patched there; the converter just
emits the calls. Heterogeneous arrays are no exception: when a mixed-type
array needs Ruby container semantics (auto-extending `[]=`, nil reads past
the end), it is routed to the shard's `Ruby::V2::DynArray`; homogeneous
ones stay typed Crystal arrays.

This is a complete rewrite of the old `crystalize` gem. The previous
implementation is preserved in the git history; the new code starts from
an empty tree.

## Goals

- Convert runnable Ruby into equivalent, compilable, idiomatic Crystal.
- Work from a real Ruby AST (the `parser` gem) -- never regex rewriting.
- Recover as much semantics and type information as the AST allows:
  literals, receivers, arities, assignments, control flow.
- Add type inference where the AST alone is not enough (planned; not in
  the first versions).
- Detect and report code that cannot be converted (monkey patching,
  `method_missing`, `send`, `eval`, ...) instead of emitting broken
  Crystal.

## Usage

Convert a single file:

    crystalize file.rb file.cr

Convert a whole project (tree in, tree out, requires rewritten):

    crystalize project_dir/ output_dir/

Project mode runs one shared type-inference pass over every file:
call sites in the driver type parameters inside the library files.
`require_relative` resolves against the requiring file, `require`
against the project root; unresolved requires (stdlib/gems) pass
through. The output is a runnable Crystal project: `shard.yml` wires
the `ruby_cr` dependency, files that need compat get
`require "ruby"`. Files with unsupported constructs are refused with
file:line diagnostics; the rest of the project still converts.

Check convertibility without writing anything (dry run):

    crystalize --is-convertible file.rb
    crystalize --is-convertible project_dir/

A single file prints `convertible` (exit 0) or the diagnostics and
`NOT convertible` (exit 1). A directory prints a tree of the project
where every `.rb` file is marked green `✓` (convertible) or red `✗`
(refused, with its diagnostics listed under the file); other files are
listed for context. Exit code is 0 only if the whole project
converts. Colors are disabled when stdout is not a TTY or `NO_COLOR`
is set.

## Status

The per-file converter works end to end. Every example in `examples/`
converts and, when run with `crystal run`, prints exactly the same
stdout as the Ruby original (`bundle exec rake ladder`):

- 01-26: all convert, run and match stdout.
- 16 (dynamic Ruby): refused with line-numbered diagnostics.

Validated on real gems: the pure-Ruby `text` gem converts as a whole
project (`crystalize lib-dir out-dir`) and its Levenshtein, Soundex,
Metaphone, WhiteSimilarity and PorterStemming modules run with
byte-identical output, including UTF-8 inputs, regex interpolation
with constants and mutable-string idioms. The `diff-lcs` gem converts
the same way: its `diff`/`sdiff`/`LCS`/`patch` driver (string and array
sequences, nested patchsets, callback polymorphism) runs with
byte-identical output. RSpec syntax also converts
onto Crystal's spec DSL (`expect(x).to eq(y)` -> `x.should eq(y)`);
`let`/`subject` are refused with a clear message. Fixture
`examples/23_ruby_shard.rb` covers the ruby.cr surface: Time/Date
strftime, seeded MT19937 Random, Struct.new -> Ruby.struct_def,
format/catch/throw, Base64, scan, swapcase.

Implemented so far:

- AST pipeline (parser gem -> analysis -> emitter), no regex rewriting.
- Basic type inference: literal/local-variable tracking, call-site
  evidence for `initialize` params and proc params, hash/array
  element typing, `nil`/union detection.
- Tuple returns: methods whose returns are fixed-arity array literals
  that every call site destructures emit Crystal tuple literals, so
  `a, b = m()` gives each target its positional type instead of the
  merged union.
- Flow evidence: `fail/raise unless @x.is_a?(K)` guards type splat
  `def initialize(*args)` parameters; `v = x.is_a?(K)` predicates are
  inlined into conditions so Crystal narrows the branches (including
  the same-kind-sequences retarget).
- Per-class ivar array typing (subclass-shared ivars keep their
  legitimate unions), instance-method resolution through the owner
  class chain, guard-aware splat casts for `X.new(*arr)`.
- Ruby runtime semantics that Crystal rejects: `[]=` auto-extends
  nilable arrays past their end (and recursive link arrays grow the
  same way), out-of-bounds reads of polymorphic sequences return nil
  (`[]?`), and String-or-Array `<<` dispatches through the shard
  (`Ruby.shovel`).
- Emulation stops where it would cost speed: typed non-nilable arrays
  (`a = [1, "x"]`) keep their tight element type, so an out-of-bounds
  `[]=` or `[]` raises IndexError at run time instead of Ruby's
  auto-extend/nil. Deliberate trade-off: run-time crash over
  `Nil`-widened element unions and blanket `[]?` reads.
- Type-driven rewrites: integer `/` -> `//`, `[] of T` for empty
  arrays, `Hash(K, V).new` for default hashes, `.not_nil!` for nilable
  uses, `.as(T)` for union arithmetic, `[]?` for missing hash keys.
- API/semantic mappings: `starts_with?`/`includes?`, `find` for
  `detect`, `has_key?` for `key?`, `first` for `take`, slice for
  `drop`, `to_i` for `Integer()`, `getter`/`setter`/`property` for
  `attr_*`, `rescue e : T` syntax, `StandardError`/`RuntimeError` ->
  `Exception`, `to_s` -> `to_s(io : IO)`, `include Comparable(T)`,
  safe navigation -> explicit ternary, kwargs -> named parameters,
  `**opts` -> parameters with defaults, regexp literals, Char pads
  for `center`/`ljust`/`rjust`, `swapcase` -> char mapping,
  Ruby-compatible `#inspect` output via a small compat helper.
- Unsupported-construct analyzer (monkey patching, `method_missing`,
  `send`, `define_method`, `eval`, `Struct.new`, ...): refuses instead
  of emitting broken Crystal.

## Pipeline

    file.rb
      -> (parser gem)   Ruby AST
      -> semantic pass  what does this code actually mean?
      -> type analysis  infer types the AST cannot tell us
      -> emitter        idiomatic Crystal source
      -> file.cr

## Development: the examples ladder

`examples/` holds fixtures ordered from trivial to hard:

- **01-05** -- syntax essentially identical in Ruby and Crystal.
- **06-10** -- small structural and API differences.
- **11-13** -- real mapping work: blocks, exceptions, inheritance.
- **14-15** -- `nil`/union types and keyword arguments: semantic
  analysis territory.
- **16** -- dynamic Ruby: must be detected and reported, or rewritten
  with macros.

Each example is a test: run it in Ruby, convert it, run the result in
Crystal, require identical stdout. Work up the ladder iteratively,
closing the problems each level exposes before moving on.

## Development

    bundle install
    bundle exec rake test     # unit tests (minitest)
    bundle exec rake ladder   # convert + verify every example
    bundle exec rake project  # convert examples_project/ as a whole

`bin/test-ladder` is the single-file runner, `bin/test-project` the
project-mode runner; `out*/` holds generated files.

## License

MIT.

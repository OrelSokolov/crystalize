# Examples

The development ladder for the converter, ordered by difficulty.
Each file is a fixture with notes on what it exercises and where
Ruby and Crystal disagree.

The test loop for every fixture:

    ruby examples/NN_name.rb            # record expected stdout
    crystalize examples/NN_name.rb out/NN_name.cr
    crystal run out/NN_name.cr          # stdout must match

Levels:

- 01-05 (level 1): syntax is essentially identical in both languages.
- 06-10 (level 2): small structural/API differences (typed empty
  literals, `attr_*`, Char vs String).
- 11-13 (level 3): blocks and procs, exceptions, inheritance and
  `case/when` -- real mapping work.
- 14-15 (level 4): `nil`/union types and keyword arguments -- semantic
  analysis and type inference territory.
- 16 (level 5): dynamic metaprogramming -- detect and report; convert
  only via pattern rewrites or macros.
- 17-20 (level 3+): the stdlib deep dive -- Enumerable, String/Hash
  API, Comparable; renames, arity changes and call-site typing.
- 21 (level 3): odds and ends -- heredocs, loop modifiers,
  subjectless case, Integer helpers, String#%, each_with_object.
- 22 (level 3): operator methods (def []/<</==), @ivar typing from
  usage, nested modules and classes, tap.
- 23 (level 3): the ruby.cr compat surface -- Time/Date, seeded
  MT19937 Random, Struct, format, catch/throw, Base64, scan.
- 24 (level 4): integer width (64-bit promotion), String#% through
  format, scan with capture groups.
- 25 (level 4): Enumerator, lazy chains, loop/StopIteration.
- 26 (level 4): tuple returns -- fixed-arity array returns destructured
  at every call site become Crystal tuple literals, giving each masgn
  target its own positional type.

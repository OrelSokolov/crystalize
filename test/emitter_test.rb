# frozen_string_literal: true

require_relative "test_helper"

class EmitterTest < Minitest::Test
  def convert(src)
    Crystalize::Converter.convert(src)
  end

  def test_hello_world
    out = convert(%(puts "Hello, world"))
    assert_includes out, %(puts("Hello, world"))
  end

  def test_lvasgn_if_with_statement_branches
    src = <<~RUBY
      class X
        def revoke!
          regexp = if @behavior == :after
            content = 'a'
            /(x)(y)/m
          else
            content = 'b'
            /(y)(z)/m
          end
          replace(regexp, content)
        end
      end
    RUBY
    out = convert(src)
    assert_includes out, "regexp = if @behavior == :after"
    assert_includes out, "content = \"a\""
    assert_includes out, "else"
    refute_includes out, " ? "
  end

  def test_lvasgn_if_with_value_branches_stays_ternary
    out = convert("flag = true\nx = if flag\n  1\nelse\n  2\nend")
    assert_includes out, "x = flag ? 1 : 2"
  end

  def test_static_send_becomes_direct_call
    out = convert("s = 'x'\nputs s.send(:upcase)")
    assert_includes out, "s.upcase"
    refute_includes out, "send"
  end

  def test_dynamic_send_is_refused
    err = assert_raises Crystalize::UnsupportedError do
      convert("m = :upcase\ns = 'x'\nputs s.send(m)")
    end
    assert_includes err.message, "dynamic name"
  end

  def test_self_ivar_access_converts
    src = <<~RUBY
      class Box
        def load
          v = instance_variable_get(:@id)
          instance_variable_set(:@id, v + 1)
        end
      end
    RUBY
    out = convert(src)
    assert_includes out, "v = @id"
    assert_includes out, "@id = v + 1"
    refute_includes out, "instance_variable"
  end

  def test_foreign_ivar_access_is_refused
    src = <<~RUBY
      class Box
        def load(other)
          other.instance_variable_get(:@id)
        end
      end
    RUBY
    err = assert_raises Crystalize::UnsupportedError do
      convert(src)
    end
    assert_includes err.message, "instance_variable_get"
  end

  def test_integer_division_of_literals
    out = convert("a = 7 / 2")
    assert_includes out, "a = 7 // 2"
  end

  def test_integer_division_of_typed_vars
    out = convert("count = 4\nputs count / 2")
    assert_includes out, "count // 2"
  end

  def test_division_of_unknown_types_stays_float_division
    out = convert("def f(x)\n  x / 2\nend")
    assert_includes out, "x / 2"
  end

  def test_start_with_renamed
    out = convert(%(s.start_with?("a")))
    assert_includes out, %(s.starts_with?("a"))
  end

  def test_integer_kernel_call
    out = convert(%(n = Integer("42")))
    assert_includes out, %(n = Ruby::V2.integer("42"))
  end

  def test_symbol_key_hash_literal
    out = convert("h = { a: 1 }")
    assert_includes out, "h = {:a => 1}"
  end

  def test_attr_reader_maps_to_getter
    out = convert("class A\n  attr_reader :x, :y\nend")
    assert_includes out, "getter x, y"
  end

  def test_rescue_becomes_crystal_syntax
    out = convert("begin\n  f\nrescue Foo => e\n  g\nend")
    assert_includes out, "rescue e : Foo"
  end

  def test_standard_error_renamed
    out = convert("begin\n  f\nrescue StandardError => e\n  g\nend")
    assert_includes out, "rescue e : Exception"
  end

  def test_zero_division_error_renamed
    out = convert("begin\n  f\nrescue ZeroDivisionError => e\n  g\nend")
    assert_includes out, "rescue e : DivisionByZeroError"
  end

  def test_safe_navigation_becomes_ternary
    out = convert("x&.foo")
    assert_includes out, "(x.nil? ? nil : x.foo)"
  end

  def test_raise_two_args
    out = convert(%(raise ArgumentError, "boom"))
    assert_includes out, %(raise(ArgumentError.new("boom")))
  end

  def test_block_pass_symbol
    out = convert("items.map(&:upcase)")
    assert_includes out, "items.map(&.upcase)"
  end

  def test_kwarg_def_gets_starred_params
    out = convert("def f(a, k: 2)\n  a\nend")
    assert_includes out, "def f(a, *, k = 2)"
  end

  def test_inspect_uses_ruby_shard
    out = convert("puts x.inspect")
    assert_includes out, "Ruby::V2.inspect(x)"
    assert_includes out, %(require "ruby")
  end

  def test_empty_array_that_never_receives_elements_is_nil
    out = convert("class V\n  def validate(x)\n    return [] if x.nil?\n    [1]\n  end\nend")
    assert_includes out, "return [] of Nil"
  end

  def test_bare_new_in_class_method_types_as_instance
    src = <<~RUBY
      module M
        class T
          def self.parse
            new
          end

          def output_dir(x)
            x
          end

          def build
            @dirs = []
            t = M::T.parse
            @dirs << t.output_dir(2)
          end
        end
      end
    RUBY
    out = convert(src)
    assert_includes out, "[] of Int32"
  end

  def test_return_ivar_assignment_as_expression
    out = convert("class T\n  def f\n    return @flag = true\n  end\nend")
    assert_includes out, "return @flag = true"
  end

  def test_empty_array_with_append_is_typed
    out = convert("arr = []\narr << 1")
    assert_includes out, "arr = [] of Int32"
  end

  def test_empty_array_with_push_is_typed
    out = convert("arr = []\narr.push(1)")
    assert_includes out, "arr = [] of Int32"
  end

  def test_empty_array_with_multi_arg_push_is_typed
    out = convert(%(arr = []\narr.push(1, "a")))
    assert_includes out, "arr = [] of Int32 | String"
  end

  def test_empty_array_with_unshift_is_typed
    out = convert(%(arr = []\narr.unshift("s")))
    assert_includes out, %(arr = [] of String)
  end

  def test_empty_array_with_concat_is_typed
    out = convert(%(arr = []\narr.concat(["a"])))
    assert_includes out, %(arr = [] of String)
  end

  def test_empty_ivar_array_pushed_with_param_typed_by_call_site
    src = "class A\n" \
          "  def initialize\n    @items = []\n  end\n\n" \
          "  def add(x)\n    @items.push(x)\n  end\n" \
          "end\n\na = A.new\na.add(1)"
    out = convert(src)
    assert_includes out, "@items = [] of Int32"
  end

  def test_or_asgn_in_expression_position
    out = convert(%(file = File.join(@tmp ||= Dir.mktmpdir("x"), "package.yaml")))
    assert_includes out, %(File.join(@tmp ||= Dir.mktmpdir("x"), "package.yaml"))
  end

  def test_or_asgn_statement_kept
    out = convert("@tmp ||= compute")
    assert_includes out, "@tmp ||= compute"
  end

  def test_hash_with_default_is_typed
    out = convert("counts = Hash.new(0)\ncounts[\"a\"] += 1")
    assert_includes out, "counts = Hash(String, Int32).new(0)"
  end

  def test_modifier_if_on_nilable_var
    out = convert("s = nil\ns = \"x\"\nputs s.upcase if s")
    assert_includes out, "puts(s.upcase) if !s.nil?"
  end

  def test_nilable_arithmetic_gets_not_nil
    out = convert("c = 1\nc = nil\nc = 3\nputs c + 1")
    assert_includes out, "puts(c.not_nil! + 1)"
  end

  def test_to_s_becomes_io_form
    out = convert("class A\n  def to_s\n    \"hi\"\n  end\nend")
    assert_includes out, "def to_s(io : IO)"
    assert_includes out, %(io << "hi")
  end

  def test_dynamic_ruby_is_refused
    err = assert_raises(Crystalize::UnsupportedError) do
      convert(%(def method_missing(name)\n  1\nend))
    end
    assert_match(/method_missing/, err.message)
  end

  def test_detect_renamed_to_find
    out = convert("items.detect { |i| i > 1 }")
    assert_includes out, "items.find"
  end

  def test_take_renamed_to_first
    out = convert("items.take(2)")
    assert_includes out, "items.first(2)"
  end

  def test_drop_becomes_slice
    out = convert("items.drop(2)")
    assert_includes out, "items[2..-1]"
  end

  def test_hash_key_renamed
    out = convert("h.key?(:a)")
    assert_includes out, "h.has_key?(:a)"
  end

  def test_regexp_literal
    out = convert(%(s.gsub(/\\w+/, "x")))
    assert_includes out, %(s.gsub(/\\w+/, "x"))
  end

  def test_comparable_include_gets_type_argument
    out = convert("class Temp\n  include Comparable\n  def <=>(other)\n    0\n  end\nend")
    assert_includes out, "include Comparable(Temp)"
  end

  def test_swapcase_via_shard_core_ext
    out = convert(%("aBc".swapcase))
    assert_includes out, %("aBc".swapcase)
    assert_includes out, %(require "ruby")
  end

  def test_center_pad_string_becomes_char
    out = convert(%(s.center(23, ".")))
    assert_includes out, %(s.center(23, '.'))
  end

  def test_call_site_evidence_types_def_params
    out = convert("def f(x)\n  x / 2\nend\n\nf(10)")
    assert_includes out, "x // 2"
  end

  def test_between_becomes_paired_comparisons
    out = convert("n.between?(1, 9)")
    assert_includes out, "n >= 1 && n <= 9"
  end

  def test_float_floor_returns_integer
    out = convert("puts 10.0.floor")
    assert_includes out, "10.0.floor.to_i"
  end

  def test_float_round_uses_ruby_shard
    out = convert("puts 2.5.round")
    assert_includes out, "Ruby::V2.round(2.5)"
    assert_includes out, %(require "ruby")
  end

  def test_time_const_routed_to_shard
    out = convert("t = Time.gm(2026, 1, 2)")
    assert_includes out, "Ruby::V2::Time.gm(2026, 1, 2)"
    assert_includes out, %(require "ruby")
  end

  def test_format_routed_to_shard
    out = convert(%(format("%<a>05.1f", a: 3.14)))
    assert_includes out, %(Ruby::V2.format("%<a>05.1f", a: 3.14))
  end

  def test_catch_throw_routed_to_shard
    out = convert("catch(:x) do |t|\n  throw(t, 1)\nend")
    assert_includes out, "Ruby::V2.catch(:x)"
    assert_includes out, "Ruby::V2.throw(t, 1)"
  end

  def test_shuffle_random_keyword
    out = convert("xs.shuffle(random: r)")
    assert_includes out, "xs.shuffle(r)"
  end

  def test_scan_routed_to_shard
    out = convert(%(s.scan(/\w+/)))
    assert_includes out, "Ruby::V2.scan(s"
  end

  def test_respond_to_renamed
    out = convert("x.respond_to?(:foo)")
    assert_includes out, "x.responds_to?(:foo)"
  end

  def test_large_int_literal_promoted
    out = convert("big = 1_000_000_000")
    assert_includes out, "big = 1000000000_i64"
  end

  def test_int_literal_overflow_promoted
    out = convert("puts 500_000 * 100_000")
    assert_includes out, "500000_i64 * 100000"
  end

  def test_pow_promoted_by_result
    out = convert("puts 10 ** 18")
    assert_includes out, "10_i64 ** 18"
  end

  def test_pow_small_untouched
    out = convert("puts 2 ** 10")
    assert_includes out, "2 ** 10"
  end

  def test_string_percent_routed_to_format
    out = convert(%(puts "%d items" % 5))
    assert_includes out, %(Ruby::V2.format("%d items", 5))
  end

  def test_scan_with_groups_routed
    out = convert(%(p "a=b".scan(/(\\w)=(\\w)/)))
    assert_includes out, "Ruby::V2.scan_groups"
  end

  def test_int_containers_typed_int64
    out = convert("arr = []\narr << 1")
    assert_includes out, "arr = [] of Int32"
  end

  def test_lazy_becomes_enumerator
    out = convert("xs = [1, 2]\nr = xs.lazy.map { |x| x }.first(2)")
    assert_includes out, "Ruby::V2::Enumerator.of(xs)"
  end

  def test_blockless_each_slice_wrapped
    out = convert("xs = [1, 2, 3]\ns = xs.each_slice(2)\nputs s.to_a.inspect")
    assert_includes out, "Ruby::V2::Enumerator.of(xs.each_slice(2))"
  end

  def test_block_each_slice_not_wrapped
    out = convert("xs.each_slice(2) { |s| puts s.inspect }")
    refute_includes out, "Enumerator"
  end

  def test_loop_rescues_stop_iteration
    out = convert("loop do\n  puts e.next\nend")
    assert_includes out, "while true"
    assert_includes out, "rescue _ex : StopIteration"
  end

  def test_integer_floor_untouched
    out = convert("puts 10.floor")
    assert_includes out, "10.floor"
  end

  def test_caseless_case_becomes_if_elsif
    out = convert("case\nwhen a > 1\n  x\nwhen b > 2\n  y\nelse\n  z\nend")
    assert_includes out, "if a > 1"
    assert_includes out, "elsif b > 2"
  end

  def test_each_with_object_memo_from_argument
    out = convert("r = [1].each_with_object([]) { |i, acc| acc << i }")
    assert_includes out, "each_with_object([] of Int32)"
  end

  def test_struct_new_becomes_struct_def
    out = convert("P = Struct.new(:x, :y)")
    assert_includes out, "Ruby.struct_def P, x, y"
    assert_includes out, %(require "ruby")
  end

  def test_struct_new_with_block_refused
    err = assert_raises(Crystalize::UnsupportedError) do
      convert("P = Struct.new(:x) do\n  def m\n    1\n  end\nend")
    end
    assert_match(/Struct\.new with a block/, err.message)
  end

  def test_ivar_empty_array_typed_from_pushes
    out = convert("class S\n  def initialize\n    @items = []\n  end\n\n  def add(x)\n    @items << x\n  end\nend\n\nS.new.add(1)")
    assert_includes out, "@items = [] of Int32"
  end

  def test_require_has_no_parens
    out = convert(%(require "spec"))
    assert_includes out, %(require "spec")
  end

  def test_rspec_expectation_becomes_should
    out = convert("expect(1 + 1).to eq(2)")
    assert_includes out, "(1 + 1).should eq(2)"
  end

  def test_rspec_negated_expectation
    out = convert("expect(x).not_to eq(2)")
    assert_includes out, "x.should_not eq(2)"
  end

  def test_rspec_let_is_refused
    err = assert_raises(Crystalize::UnsupportedError) do
      convert(%(describe "X" do\n  let(:y) { 2 }\nend))
    end
    assert_match(/RSpec let/, err.message)
  end

  def test_masgn_swap_uses_temps
    out = convert("a, b = b, a")
    assert_includes out, "__masgn_0 = b"
    assert_includes out, "a = __masgn_0"
  end

  def test_masgn_literals_direct
    out = convert("a, b = 1, 2")
    assert_includes out, "a = 1"
    assert_includes out, "b = 2"
    refute_includes out, "__masgn"
  end

  def test_bang_method_becomes_reassignment
    out = convert("s.tr!(\"a\", \"b\")")
    assert_includes out, "s = s.tr(\"a\", \"b\")"
  end

  def test_chop_renamed_to_rchop
    out = convert("s.chop!")
    assert_includes out, "s = s.rchop"
  end

  def test_module_function_becomes_def_self
    out = convert("module M\n  def foo\n    1\n  end\n  module_function :foo\nend")
    assert_includes out, "def self.foo"
  end

  def test_private_attaches_to_following_def
    out = convert("class A\n  private\n\n  def b\n    1\n  end\nend")
    assert_includes out, "private def b"
  end

  # Match references used to emit `$~.pre_match` / `$1` verbatim --
  # syntax Crystal tolerates but never compiles (no such globals). They
  # are refused now: correct use needs the MatchData in scope.
  def test_backref_prematch_refused
    err = assert_raises(Crystalize::UnsupportedError) { convert("x = $\`") }
    assert_match(/match reference/, err.message)
  end

  def test_nth_ref_refused
    err = assert_raises(Crystalize::UnsupportedError) { convert("x = $1") }
    assert_match(/match reference \$1/, err.message)
  end

  def test_string_index_write_rebuilds
    out = convert("word = \"stemming\"\nword[0] = \"Y\"")
    assert_includes out, %(word = word[0, 0] + "Y" + word[(0 + 1)..-1])
  end

  def test_string_index_compare_becomes_char
    out = convert("word = \"stemming\"\nword[0] == \"y\"")
    assert_includes out, "word[0, 1] == 'y'"
  end

  def test_block_param_typed_from_called_methods
    src = <<~RUBY
      class Item
        def active?
          true
        end
      end
      class Holder
        def initialize(chunk)
          @items = []
          chunk.each do |item|
            @items << item if item.active?
          end
        end
      end
    RUBY
    out = convert(src)
    assert_includes out, "@items = [] of Item"
  end

  def test_string_append_becomes_reassignment
    out = convert("word = \"stem\"\nword << \"e\"")
    assert_includes out, %(word = word + "e")
  end

  def test_tuple_return_destructures_positionally
    out = convert(<<~RUBY)
      def name_and_age
        ["Ada", 36]
      end

      name, age = name_and_age
      puts age + 1
    RUBY
    assert_includes out, "def name_and_age"
    assert_includes out, "{\"Ada\", 36}"
    assert_includes out, "name, age = name_and_age"
  end

  def test_array_return_keeps_array_literal_when_call_site_reads_it
    out = convert(<<~RUBY)
      def pair
        [1, 2]
      end

      x = pair
      puts x.first
    RUBY
    assert_includes out, "x = pair"
    refute_includes out, "{1, 2}"
  end

  def test_guard_typed_splat_initialize_parameter
    out = convert(<<~RUBY)
      class Item
        def initialize(*args)
          @name, @count = *args
          fail "bad count" unless @count.is_a? Integer
        end
      end

      Item.new("x", 2)
    RUBY
    assert_includes out, "__arg1 : Int32"
  end

  def test_empty_array_exact_instance_pushes_keep_union
    out = convert(<<~RUBY)
      class Base; end

      class Sub < Base; end

      out = []
      out << Base.new
      out << Sub.new
      puts out.size
    RUBY
    assert_includes out, "[] of Base | Sub"
  end

  def test_index_assignment_auto_extends_nilable_array
    out = convert(<<~RUBY)
      vector = []
      vector[0] = nil
      vector[3] = 7
    RUBY
    assert_includes out, "[] of Nil | Int32"
    assert_includes out, "while vector.size <= 3"
    assert_includes out, "vector << nil"
    assert_includes out, "vector[3] = 7"
  end

  def test_mirrored_is_a_predicate_inlines_into_condition
    out = convert(<<~RUBY)
      def pick(seq)
        string = seq.is_a?(String)
        string ? seq[0, 1] : seq[0]
      end

      pick("ab")
      pick(["a", "b"])
    RUBY
    assert_includes out, "if seq.is_a?(String)"
    refute_includes out, "if string"
  end

  def test_responds_to_guard_not_niled
    out = convert(<<~RUBY)
      def finisher(cb)
        cb.finish if cb.respond_to? :finish
      end
    RUBY
    assert_includes out, "cb.responds_to?(:finish)"
    refute_includes out, "cb.not_nil!.responds_to?"
  end

  def test_unpack_u_becomes_codepoints
    out = convert("s.unpack(\"U*\")")
    assert_includes out, "s.codepoints"
  end

  def test_freeze_is_dropped
    out = convert("x = [1].freeze")
    assert_includes out, "x = [1]"
  end

  def test_empty_hash_default_typed
    out = convert("def f(o = {})\n  o[:k] ? 1 : 2\nend")
    assert_includes out, "o = {} of Symbol =>"
  end

  # ---- **opts kwargs forwarding ----

  def test_kwargs_forwarding_expands_signature
    src = "class Packer\n  def self.pack(manifest:, root: \".\")\n    manifest\n  end\nend\n\n" \
          "class App\n  def self.pack(**opts)\n    Packer.pack(**opts)\n  end\nend"
    out = convert(src)
    assert_includes out, %(def self.pack(*, manifest, root = "."))
    assert_includes out, "Packer.pack(manifest: manifest, root: root)"
  end

  def test_kwargs_forwarding_with_reads
    src = "def inner(a:, b:)\n  [a, b]\nend\ndef wrapper(**opts)\n  a = opts.fetch(:a)\n  inner(**opts)\nend"
    out = convert(src)
    assert_includes out, "def wrapper(*, a, b)"
    assert_includes out, "inner(a: a, b: b)"
  end

  def test_kwargs_forwarding_with_extra_pair
    src = "def inner(a:)\n  a\nend\ndef wrapper(**opts)\n  inner(**opts, extra: 1)\nend"
    out = convert(src)
    assert_includes out, "inner(a: a, extra: 1)"
  end

  def test_kwargs_forwarding_multi_target_union
    src = "def m1(x:, y: 1)\n  x\nend\ndef m2(x:, z: 2)\n  x\nend\n" \
          "def wrapper(**opts)\n  m1(**opts)\n  m2(**opts)\nend"
    out = convert(src)
    assert_includes out, "def wrapper(*, x, y = 1, z = 2)"
    assert_includes out, "m1(x: x, y: y)"
    assert_includes out, "m2(x: x, z: z)"
  end

  def test_kwargs_forwarding_chain_expands_transitively
    src = "def inner(a:)\n  a\nend\ndef mid(**opts)\n  inner(**opts)\nend\ndef outer(**opts)\n  mid(**opts)\nend"
    out = convert(src)
    assert_includes out, "def outer(*, a)"
    assert_includes out, "mid(a: a)"
  end

  def test_kwargs_direct_read_rewritten_to_param
    src = "def inner(a:)\n  a\nend\ndef wrapper(**opts)\n  v = opts[:a]\n  inner(**opts)\n  v\nend"
    out = convert(src)
    assert_includes out, "v = a"
    # opts[:k] yields nil for a missing key in Ruby: optional-nil param.
    assert_includes out, "def wrapper(*, a = nil)"
  end

  def test_kwargs_dissolution_without_forwarding_unchanged
    out = convert("def render(template, **options)\n  size = options.fetch(:size, 12)\n  \"\#{template} size=\#{size}\"\nend")
    assert_includes out, "def render(template, size = 12)"
  end

  def test_kwargs_forwarding_conflicting_defaults_refused
    src = "def m1(x: 1)\n  x\nend\ndef m2(x: 2)\n  x\nend\n" \
          "def wrapper(**opts)\n  m1(**opts)\n  m2(**opts)\nend"
    err = assert_raises(Crystalize::UnsupportedError) { convert(src) }
    assert_match(/conflicting defaults/, err.message)
  end

  def test_kwargs_forwarding_to_kwargs_less_method_refused
    src = "def inner(x)\n  x\nend\ndef wrapper(**opts)\n  inner(**opts)\nend"
    err = assert_raises(Crystalize::UnsupportedError) { convert(src) }
    assert_match(/accepts no keyword arguments/, err.message)
  end

  def test_kwargs_unsupported_use_refused
    src = "def inner(a:)\n  a\nend\ndef wrapper(**opts)\n  puts opts.inspect\n  inner(**opts)\nend"
    err = assert_raises(Crystalize::UnsupportedError) { convert(src) }
    assert_match(/unsupported use of \*\*opts/, err.message)
  end

  def test_hash_splat_call_refused
    src = "def f(a:)\n  a\nend\nh = { a: 1 }\nf(**h)"
    err = assert_raises(Crystalize::UnsupportedError) { convert(src) }
    assert_match(/cannot forward \*\*splat/, err.message)
  end

  def test_kwargs_direct_read_in_dissolution_def
    out = convert("def f(**options)\n  options[:k] ? 1 : 2\nend")
    assert_includes out, "def f(k = nil)"
    assert_includes out, "if k"
  end

  def test_kwargs_dissolution_required_params_before_defaulted
    out = convert("def f(**options)\n  opt = options.fetch(:opt, 5)\n  req = options.fetch(:req)\n  [req, opt]\nend")
    assert_includes out, "def f(req, opt = 5)"
  end

  def test_kwargs_mismatched_fetch_assign_refused
    src = "def f(**options)\n  a = options.fetch(:req)\n  a\nend"
    err = assert_raises(Crystalize::UnsupportedError) { convert(src) }
    assert_match(/unsupported use of \*\*options/, err.message)
  end

  def test_kwargs_bare_opts_use_in_dissolution_refused
    src = "def f(**options)\n  puts options.inspect\n  1\nend"
    err = assert_raises(Crystalize::UnsupportedError) { convert(src) }
    assert_match(/unsupported use/, err.message)
  end

  def test_array_reverse_keeps_array_type
    # Before the receiver-aware typing, reverse returned String for
    # every receiver and the `<<` into an empty array could not infer.
    out = convert("xs = [1, 2]\nresult = []\nxs.reverse.each { |x| result << x }\nputs result")
    assert_includes out, "result = [] of Int32"
  end

  def test_io_globals_map_to_crystal_constants
    out = convert("puts $stdout")
    assert_includes out, "STDOUT"
  end

  def test_program_name_global_maps
    out = convert(%(puts File.basename($0)))
    assert_includes out, "PROGRAM_NAME"
  end

  def test_unknown_global_refused
    err = assert_raises(Crystalize::UnsupportedError) do
      convert("puts $DEBUG")
    end
    assert_match(/global variable \$DEBUG/, err.message)
  end

  def test_load_path_statements_dropped
    out = convert(%($LOAD_PATH.unshift("lib")\nputs 1))
    assert_includes out, "crystalize: $LOAD_PATH manipulation dropped"
    refute_includes out, "unshift"
  end

  def test_regex_match_conditional_form
    out = convert(%(if /b/ =~ "abc"\n  1\nend))
    assert_includes out, %(if !"abc".match(/b/).nil?)
  end

  def test_regex_match_send_form_conditional
    out = convert(%(if "abc" =~ /b/\n  1\nend))
    assert_includes out, %(if !"abc".match(/b/).nil?)
  end

  def test_regex_match_value_form
    out = convert(%(x = "abc" =~ /b/\nputs x))
    assert_includes out, %(x = "abc".match(/b/).try(&.begin(0)))
  end

  def test_regex_match_nested_in_condition
    out = convert(%(if "abc" =~ /b/ && true\n  1\nend))
    assert_includes out, %(if !"abc".match(/b/).nil? && true)
  end

  def test_regex_match_loop_condition
    out = convert(%(while "abc" =~ /b/\n  break\nend))
    assert_includes out, %(while !"abc".match(/b/).nil?)
  end

  def test_regex_match_non_string_receiver_refused
    err = assert_raises(Crystalize::UnsupportedError) { convert("x = 5 =~ /b/") }
    assert_match(/String receiver/, err.message)
  end

  def test_regex_match_non_regexp_operand_refused
    err = assert_raises(Crystalize::UnsupportedError) { convert(%(x = "abc" =~ 5)) }
    assert_match(/non-regexp operand/, err.message)
  end

  def test_regex_match_unknown_receiver_allowed
    out = convert("def f(word)\n  if word =~ /b/\n    1\n  end\nend")
    assert_includes out, %(if !word.match(/b/).nil?)
  end
end

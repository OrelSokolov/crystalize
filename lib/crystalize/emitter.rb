# frozen_string_literal: true

module Crystalize
  # Emits Crystal source from a Ruby AST (parser-gem node types), consulting
  # the Inference results for type-driven rewrites.
  class Emitter
    INDENT = "  "

    # operator => [precedence, right-assoc?]
    BINARY = {
      :"<=>" => [40, false], :"==" => [40, false], :"!=" => [40, false],
      :"<" => [40, false], :">" => [40, false], :"<=" => [40, false], :">=" => [40, false],
      :"<<" => [55, false],
      :+ => [50, false], :- => [50, false],
      :* => [60, false], :"/" => [60, false], :% => [60, false],
      :"**" => [70, true],
      :"=~" => [40, false]
    }.freeze

    NIL_SAFE_METHODS = %i[inspect to_s nil? class is_a? == != === hash respond_to? responds_to?].freeze
    NILABLE_OPERATORS = %i[+ - * / % ** << >> < > <= >=].freeze
    # Semantic differences are delegated to the ruby.cr shard
    # (github.com/OrelSokolov/ruby.cr). Ruby::V2 = pre-3.4 semantics,
    # matching the Ruby the converter itself runs on.
    SHARD_NS = "Ruby::V2"

    # Ruby identifiers that collide with Crystal-only keywords.
    # Untyped splat-rewrite params: Ruby values are dynamic; a wide
    # union keeps Crystal inference working.
    # Unknown-param annotation: the common Ruby scalar universe. Char
    # is included because Crystal's String#[i] yields Char where Ruby's
    # yields a 1-char String (see container_type_name).
    FALLBACK_PARAM_TYPE = "Int32 | Int64 | String | Char | Bool | Nil"

    CRYSTAL_KEYWORDS = %w[enum union lib annotation spawn abstract select pointer typeof sizeof
                           instance_sizeof offsetof out self_].freeze

    # Ruby globals with Crystal equivalents: IO streams map to the stream
    # constants (kernel.cr defines puts/print on STDOUT) and $0 to the
    # program-name constant; the analyzer refuses every other $global.
    GLOBALS = {
      "$stdout" => "STDOUT",
      "$stdin" => "STDIN",
      "$stderr" => "STDERR",
      "$0" => "PROGRAM_NAME",
    }.freeze

    CONST_RENAME = {
      "StandardError" => "Exception",
      "RuntimeError" => "Exception",
      "ZeroDivisionError" => "DivisionByZeroError",
      "Time" => "#{SHARD_NS}::Time",
      "Date" => "#{SHARD_NS}::Date",
      "DateTime" => "#{SHARD_NS}::DateTime",
      "Random" => "#{SHARD_NS}::Random",
      "Base64" => "#{SHARD_NS}::Base64",
      "SecureRandom" => "#{SHARD_NS}::SecureRandom",
      "StringScanner" => "#{SHARD_NS}::StringScanner"
    }.freeze
    METHOD_RENAME = {
      start_with?: "starts_with?",
      end_with?: "ends_with?",
      length: "size",
      include?: "includes?",
      detect: "find",
      key?: "has_key?",
      value?: "has_value?",
      member?: "includes?",
      respond_to?: "responds_to?",
      chop: "rchop",
      take: "first",
      swapcase: "swapcase" # handled specially in build_send
    }.freeze
    CHAR_PAD_METHODS = %i[center ljust rjust].freeze
    BANG_METHODS = %i[tr! sub! gsub! upcase! downcase! capitalize! strip!
                      chomp! squeeze! reverse! delete! swapcase! chop!].freeze
    ATTR_MAP = { attr_reader: "getter", attr_writer: "setter", attr_accessor: "property" }.freeze

    TYPE_NAMES = {
      int: "Int32", int64: "Int64", float: "Float64", string: "String",
      bool: "Bool", symbol: "Symbol", char: "Char", nil: "Nil", unknown: nil
    }.freeze

    def initialize(inference, require_map: {})
      @inf = inference
      @require_map = require_map
      @lines = []
      @indent = 0
      @need_ruby = false
      @class_stack = []
      @narrowed = []
      @visibility = nil
      @in_sclass = false
      @splat_params = {} # splat param name => positional arity in this def
      @current_block_param = nil
      @guarded_yield = false
      @inline_guarded_yield = false
      @link_classes = {} # ArrayT => class name (recursive arrays)
      @link_class_defs = [] # generated class source lines
      @block_branch_cast = nil
      @cond_depth = 0 # > 0 while emitting a condition (=~ form depends on it)
    end

    # True when the output calls into the ruby.cr shard and needs
    # `require "ruby"`.
    def needs_ruby?
      @need_ruby
    end

    def emit(ast)
      stmts(ast)
      body = @lines.empty? ? "" : @lines.join("\n") + "\n"
      defs = @link_class_defs.empty? ? "" : @link_class_defs.join("\n") + "\n\n"
      defs + body
    end

    private

    def ruby_compat!
      @need_ruby = true
    end

    def id(name)
      n = name.to_s
      CRYSTAL_KEYWORDS.include?(n) ? "#{n}_" : n
    end
    def line(text = nil)
      @lines << (text.nil? ? "" : INDENT * @indent + text)
    end

    def indent
      @indent += 1
      yield
      @indent -= 1
    end

    def stmts(node)
      return if node.nil?
      if node.type == :begin
        node.children.each { |c| stmts(c) }
      elsif @inf.drop_stmt?(node)
        # dropped by **opts dissolution
      else
        stmt(node)
      end
    end

    def top_level_decl?(node)
      %i[def defs class module].include?(node.type) && @indent.zero?
    end

    def stmt(node)
      return if node.nil?
      if node.type == :begin
        node.children.each { |c| stmt(c) }
        return
      end
      if top_level_decl?(node) && @lines.any? && @lines.last != ""
        line
      end

      case node.type
      when :lvasgn then emit_lvasgn(node)
      when :masgn then emit_masgn(node)
      when :ivasgn
        aname, avalue = *node
        if dyn_routed_assign?(aname.to_s, avalue)
          emit_dyn_assign(aname.to_s, avalue)
        else
          line("#{aname} = #{ex(avalue)}")
        end
      when :casgn  then emit_casgn(node)
      when :op_asgn then emit_op_asgn(node)
      when :or_asgn, :and_asgn
        line("#{assign_target(node.children[0])} #{node.type == :or_asgn ? "||=" : "&&="} #{ex(node.children[1])}")
      when :def then emit_def(node)
      when :defs then emit_defs(node)
      when :class then emit_class(node)
      when :module then emit_module(node)
      when :sclass then emit_sclass(node)
      when :if then emit_if(node)
      when :while, :while_post then emit_loop(node, "while")
      when :until, :until_post then emit_loop(node, "until")
      when :case then emit_case(node, nil)
      when :kwbegin then emit_begin_block(node)
      when :block then emit_block_stmt(node)
      when :send, :csend then emit_send_stmt(node)
      when :return
        line(node.children[0] ? "return #{ex(node.children[0])}" : "return")
      when :yield
        if @guarded_yield || @inline_guarded_yield
          args = node.children
          call = args.empty? ? "__block.not_nil!.call" : "__block.not_nil!.call(#{args_str(args)})"
          line("if !__block.nil?")
          indent { line(call) }
          line("end")
        else
          line(node.children.empty? ? "yield" : "yield(#{args_str(node.children)})")
        end
      when :super then line("super(#{args_str(node.children)})")
      when :zsuper then line("super")
      when :break then line("break")
      when :next then line("next")
      when :undef
        # Crystal has no method removal: documented deviation.
        line("# crystalize: undef dropped (line #{line_of(node)})")
      when :alias, :alias_method
        new_name, old_name = *node.children
        if new_name.is_a?(Symbol) && old_name.is_a?(Symbol) &&
           !(new_name.to_s =~ /\A[A-Z]/)
          target = @in_sclass || @inf.module_function?(old_name) ? "self.#{old_name}" : old_name.to_s
          prefix = @in_sclass ? "self." : ""
          line("def #{prefix}#{new_name}(*__args)")
          indent { line("#{target}(*__args)") }
          line("end")
        else
          line("# crystalize: alias #{new_name} -> #{old_name} (uppercase: calls rewritten)")
        end
      when :for then emit_for(node)
      else
        line(ex(node))
      end
    end

    # ---- statements ----

    def emit_lvasgn(node)
      name, value = *node
      # Chained assignment: a = b = c -> emit the inner chain, then a = b.
      if value && value.type == :lvasgn
        emit_lvasgn(value)
        line("#{id(name)} = #{value.children[0]}")
        return
      end
      if dyn_routed_assign?(name.to_s, value)
        emit_dyn_assign(id(name), value)
        return
      end
      if (ht = @inf.hash_new[node])
        key_t = union_type_name(ht.key_types) || "String"
        if value && value.type == :block
          # Hash.new { |h, k| h[k] = [] }: memo hash. The block body is
          # the canonical `h[k] = <empty array>` default.
          val_t = container_type_name(union(ht.values, ht.default)) || "Nil"
          inner = val_t =~ /\AArray\((.*)\)\z/ ? Regexp.last_match(1) : "Nil"
          line("#{name} = Hash(#{key_t}, #{val_t}).new do |h, k|")
          indent { line("h[k] = [] of #{inner}") }
          line("end")
        else
          val_t = container_type_name(union(ht.values, ht.default))
          default = value.children[2]
          line("#{name} = Hash(#{key_t}, #{val_t}).new(#{ex(default)})")
        end
        return
      end
      if value && value.type == :case
        emit_case(value, "#{name} = ")
        return
      end
      if value && value.type == :if
        cond, t, f = *value
        if f && simple_branch?(t) && simple_branch?(f)
          line("#{name} = #{ex(value)}")
        else
          # Branches with statements (x = if c; tmp = a; tmp end): emit
          # as `name = if ... end` -- Crystal takes if/case as an
          # assignment RHS and yields each branch's last expression.
          emit_if_form(value, "#{name} = ")
        end
        return
      end
      line("#{id(name)} = #{value ? ex(value) : "nil"}")
    end

    # Multiple assignment: a, b = b, a. Crystal has no parallel
    # assignment; overlapping RHS references go through temporaries.
    # `a, b = method` auto-splats the returned array in Ruby.
    def emit_masgn(node)
      lhs_node, rhs = *node
      # `a, b = *args` parses as (array (splat args)): unwrap.
      if rhs && rhs.type == :array && rhs.children.size == 1 && rhs.children[0].type == :splat
        rhs = rhs.children[0]
      end
      targets = lhs_node.children.map { |t| t.children[0].to_s }
      masgn_index = lambda do |tmp, i, t|
        # Index reads are nilable; ivars assigned in initialize must not be.
        t.start_with?("@") ? "#{t} = #{tmp}[#{i}].not_nil!" : "#{t} = #{tmp}[#{i}]"
      end
      if rhs && rhs.type == :splat && rhs.children[0].type == :lvar &&
         @splat_params.key?(rhs.children[0].children[0].to_s)
        # @a, @b = *args after the splat param became positional
        arity = @splat_params[rhs.children[0].children[0].to_s]
        targets.each_with_index { |t, i| line("#{t} = __arg#{i}") if i < arity }
        return
      end
      # `a, b = tuple_method()`: Crystal destructures tuple returns
      # positionally, so each target keeps its own type.
      if rhs && rhs.type == :send && @inf.tuple_arity(rhs.children[1]) == targets.size
        line("#{targets.join(", ")} = #{ex(rhs)}")
        return
      end
      if rhs && rhs.type == :splat
        # a, b = *args: the splat is already an array.
        tmp = "__masgn_src"
        line("#{tmp} = #{ex(rhs.children[0])}")
        targets.each_with_index { |t, i| line(masgn_index.call(tmp, i, t)) }
      elsif rhs && rhs.type == :array && rhs.children.size == targets.size
        overlap = values_overlap?(rhs, targets)
        if overlap
          temps = targets.each_index.map { |i| "__masgn_#{i}" }
          temps.zip(rhs.children).each { |tmp, v| line("#{tmp} = #{ex(v)}") }
          targets.zip(temps).each { |t, tmp| line("#{t} = #{tmp}") }
        else
          targets.zip(rhs.children).each { |t, v| line("#{t} = #{ex(v)}") }
        end
      elsif rhs
        tmp = "__masgn_src"
        line("#{tmp} = #{ex(rhs)}")
        targets.each_with_index { |t, i| line(masgn_index.call(tmp, i, t)) }
      else
        raise UnsupportedError, "splat/destructuring multiple assignment is not supported (line #{line_of(node)})"
      end
    end

    def values_overlap?(rhs, targets)
      rhs.children.any? { |v| references_names?(v, targets) }
    end

    def references_names?(node, names)
      return false unless node.is_a?(Parser::AST::Node)
      if %i[lvar ivar gvar cvar].include?(node.type) && names.include?(node.children[0].to_s)
        return true
      end
      node.children.any? { |c| references_names?(c, names) }
    end

    def emit_casgn(node)
      base, name, value = *node
      prefix = base ? const_str(base) + "::" : ""
      # Point = Struct.new(:x, :y) -> Ruby.struct_def Point, x, y
      if struct_new_value?(value)
        members = value.children[2..-1].map { |a| a.children[0] }.join(", ")
        ruby_compat!
        line("Ruby.struct_def #{name}, #{members}")
        return
      end
      line("#{prefix}#{name} = #{ex(value)}")
    end

    def struct_new_value?(value)
      value && value.type == :send && value.children[1] == :new &&
        value.children[0] && value.children[0].type == :const &&
        value.children[0].children[0].nil? &&
        value.children[0].children[1] == :Struct &&
        value.children[2..-1].all? { |a| a && a.type == :sym }
    end

    def emit_op_asgn(node)
      lhs, op, value = *node
      if lhs.type == :send && lhs.children[1] == :[]
        recv, _m, key = *lhs
        read_t = @inf.type(lhs)
        value_t = @inf.type(value)
        recv_s = ex(recv, 90)
        # A read typed as a non-trivial union needs an explicit cast/ascription
        # to keep Crystal's arithmetic happy.
        if read_t.size > 1 && (read_t - [:nil]).size > 1 && value_t.size == 1 && value_t.first.is_a?(Symbol)
          t = TYPE_NAMES[value_t.first]
          line("#{recv_s}[#{ex(key)}] = #{recv_s}[#{ex(key)}].as(#{t}) #{op} #{ex(value)}")
          return
        end
        if read_t.include?(:nil)
          line("#{recv_s}[#{ex(key)}] = #{recv_s}[#{ex(key)}].not_nil! #{op} #{ex(value)}")
          return
        end
        line("#{recv_s}[#{ex(key)}] #{op}= #{ex(value)}")
        return
      end
      line("#{assign_target(lhs)} #{op}= #{ex(value)}")
    end

    def assign_target(node)
      case node.type
      when :lvasgn, :ivasgn, :gvasgn, :cvasgn then node.children[0].to_s
      when :lvar, :ivar, :gvar, :cvar then node.children[0].to_s
      when :send
        recv, meth, *rest = *node
        return "#{ex(recv, 90)}[#{args_str(rest)}]" if meth == :[]
        "#{ex(recv, 90)}.#{meth}"
      when :const
        const_str(node)
      else
        ex(node)
      end
    end

    def emit_def(node)
      name, _args, body = *node
      if name == :to_s
        value = single_expression(body)
        if value
          line("#{visibility_prefix}def to_s(io : IO)")
          indent { line("io << #{ex(value)}") }
          line("end")
          return
        end
      end
      # `yield` guarded by block_given?: drop the guard, the block
      # becomes required in Crystal (call sites without blocks would
      # not have executed the yield anyway).
      if body && (block_given_guarded?(body) || contains_yield_guard?(body)) &&
         (@in_sclass || !%i[traverse_sequences traverse_balanced].include?(name))
        # The yield is conditional: make the block an optional Proc
        # param so no-block call sites keep working (Ruby's
        # `return unless block_given?` becomes a nil check).
        guarded = strip_block_given_guard(body) || Parser::AST::Node.new(:begin, [])
        @guarded_yield = true
        prefix = @in_sclass || @inf.module_function?(name) ? "self." : ""
        line("#{visibility_prefix}def #{prefix}#{name}(#{(def_params(node, node.children[1]) + ["__block = nil"]).join(", ")})")
        indent do
          emit_def_body(guarded)
          emit_default_nil_ivars(guarded) if name == :initialize && !calls_super?(guarded)
        end
        line("end")
        @guarded_yield = false
        return
      end
      # Ruby &block used as a value: optional positional Proc param.
      # (Must run before the sclass/module_function branch: those defs
      # get `def self.x` emission too.)
      if @inf.value_block_method?(name)
        @current_block_param = block_param_name(node)
        if @inf.module_function?(name) || @in_sclass
          args = node.children[1]
          args = node.children[2] unless args.is_a?(Parser::AST::Node)
          block_arg = args.children.find { |a| a.is_a?(Parser::AST::Node) && a.type == :blockarg }
          bp = block_arg ? id(block_arg.children[0]) : "block"
          others = args.children.reject { |a| a.is_a?(Parser::AST::Node) && a.type == :blockarg }.map do |a|
            a.type == :optarg ? "#{id(a.children[0])} = #{ex(a.children[1])}" : id(a.children[0])
          end
          line("#{visibility_prefix}def self.#{name}(#{(others + ["#{bp} = nil"]).join(", ")})")
          emit_def_body(body)
          line("end")
          return
        end
      end
      if @inf.module_function?(name) || @in_sclass
        line("#{visibility_prefix}def self.#{name}(#{def_params(node, node.children[1]).join(", ")})")
        emit_def_body(body)
        line("end")
        return
      end
      # `def initialize(*args)` with known call-site arity becomes
      # positional params (Crystal cannot infer ivar types from splats).
      if name == :initialize && splat_only?(node) && !@class_stack.empty?
        arity = @inf.init_arity(@class_stack.last) || splat_masgn_arity(body)
        if arity && arity > 0
          @splat_params[node.children[1].children[0].children[0].to_s] = arity
          params = (0...arity).map do |i|
            real = splat_param_union(@class_stack.last, i)
            t = real.any? ? union_type_name(real) : nil
            t = "String | Char" if t == "String"
            t = "String | Char | Nil" if t == "String | Nil"
            t ? "__arg#{i} : #{t}" : "__arg#{i} : #{FALLBACK_PARAM_TYPE}"
          end
          line("#{visibility_prefix}def initialize(#{params.join(", ")})")
          emit_def_body(body)
          emit_default_nil_ivars(body)
          line("end")
          return
        end
      end
      line("#{visibility_prefix}#{def_signature(node)}")
      emit_def_body(body)
      emit_default_nil_ivars(body) if name == :initialize && !calls_super?(body)
      line("end")
    ensure
      @current_block_param = nil
    end

    # `yield x if block_given?` modifiers anywhere in the body.
    def contains_yield_guard?(body)
      find = lambda do |n|
        next false unless n.is_a?(Parser::AST::Node)
        if n.type == :if && n.children[2].nil? &&
           n.children[0].type == :send && n.children[0].children[1] == :block_given? &&
           contains_yield?(n.children[1])
          next true
        end
        n.children.any? { |c| find.call(c) }
      end
      find.call(body)
    end

    def contains_yield?(node)
      return false unless node.is_a?(Parser::AST::Node)
      return true if node.type == :yield
      node.children.any? { |c| contains_yield?(c) }
    end

    def calls_super?(body)
      return false unless body
      find = lambda do |n|
        next false unless n.is_a?(Parser::AST::Node)
        next true if %i[super zsuper].include?(n.type)
        n.children.any? { |c| find.call(c) }
      end
      find.call(body)
    end

    # Index args of nilable vars that the enclosing guard narrowed.
    def narrowed_ex(node)
      if node && node.type == :lvar && @narrowed.include?(node.children[0].to_s)
        "#{id(node.children[0])}.not_nil!"
      else
        ex(node)
      end
    end

    def narrowed_args_str(args)
      args.map { |a| narrowed_ex(a) }.join(", ")
    end

    def block_param_name(def_node)
      args = def_node.children[1]
      args = def_node.children[2] unless args.is_a?(Parser::AST::Node)
      return nil unless args.is_a?(Parser::AST::Node)
      block_arg = args.children.find { |a| a.is_a?(Parser::AST::Node) && a.type == :blockarg }
      block_arg ? block_arg.children[0].to_s : nil
    end

    # Ruby instance variables are nil until assigned; a subclass
    # initialize that skips a parent ivar must still declare it nilable.
    # Only this class's own and its ancestors' ivars are considered.
    def emit_default_nil_ivars(body)
      assigned = ivars_assigned_in(body)
      chain = []
      cname = @class_stack.last
      while cname && !chain.include?(cname)
        chain << cname
        cname = @inf.class_super[cname]
      end
      own = {}
      chain.each do |klass|
        @inf.ivars_by_class.fetch(klass, {}).each { |k, v| own[k] ||= v }
      end
      (own.keys - assigned).each do |ivar|
        # Prefer the ancestor's initialize evidence (the masgn index
        # maps the ivar to its positional argument type).
        t = nil
        chain.each do |klass|
          idx = @inf.masgn_ivar_order.fetch(klass, {})[ivar]
          next unless idx
          real = splat_param_union(klass, idx)
          t = real.any? ? union_type_name(real) : nil
          break if t
        end
        # The parent's index with the child's (richer) evidence.
        if t.nil?
          idx = chain.map { |k| @inf.masgn_ivar_order.fetch(k, {})[ivar] }.compact.first
          if idx
            ev = @inf.init_param_evidence(@class_stack.last, idx)
            t = ev && !ev.empty? ? union_type_name(ev) : nil
          end
        end
        t ||= union_type_name(@inf.ivars[ivar]) || "Nil"
        # A guard-asserted (non-nil) annotation: the subclass skips the
        # parent's masgn, and Ruby `undef`s the getter on it anyway, so
        # fabricate the annotation's zero value instead of nil.
        zero = t.include?("Nil") ? nil : zero_value_str(t)
        if zero
          line("#{ivar} = #{zero}.as(#{t})")
        else
          line("#{ivar} = nil.as(#{t} | Nil)")
        end
      end
    end

    # Splat-parameter annotation types for `def initialize(*args)` of
    # klass: literal call-site evidence, falling back to the ivar's
    # `fail unless @x.is_a?(K)` guards.
    def splat_param_union(klass, idx)
      ev = @inf.init_param_evidence(klass, idx)
      real = ev ? (ev - %i[unknown]) : []
      guard = @inf.masgn_ivar_param_guard(klass, idx)
      real = guard if real.empty? && guard
      real
    end

    # A fabricable zero value for a guard annotation.
    def zero_value_str(type_name)
      return "0" if type_name =~ /\bInt(?:8|16|32|64|128)\b/ && !type_name.include?("String")
      return "\"\"" if type_name.include?("String") || type_name.include?("Char")
      return "false" if type_name.include?("Bool")
      return "0.0" if type_name.include?("Float")
      nil
    end

    def ivars_assigned_in(body)
      out = []
      collect = lambda do |n|
        next unless n.is_a?(Parser::AST::Node)
        out << n.children[0].to_s if n.type == :ivasgn
        n.children.each { |c| collect.call(c) }
      end
      collect.call(body)
      out
    end

    def visibility_prefix
      @visibility ? "#{@visibility} " : ""
    end

    def emit_defs(node)
      _self, name, args, body = *node
      params = def_params(node, args)
      params = [params] unless params.is_a?(Array) || params.nil?
      params = Array(params)
      params.reject! { |p| p.nil? }
      sig = params.empty? ? "def self.#{name}" : "def self.#{name}(#{params.join(", ")})"
      line(sig)
      emit_def_body(body)
      line("end")
    end

    def emit_def_body(body)
      emit_handled_body(body)
    end

    # A def/kwbegin body may be wrapped in :ensure (which may or may not
    # wrap :rescue). Parser shapes:
    #   (rescue main resbody* else?)            -- else slot may be nil
    #   (ensure (rescue ...) ensure-body)
    #   (ensure main-body ensure-body)          -- ensure without rescue
    def emit_handled_body(node)
      if node && node.type == :ensure
        inner = node.children[0]
        if inner && inner.type == :rescue
          emit_rescue_part(inner)
        else
          indent { stmts(inner) }
        end
        line("ensure")
        indent { stmts(node.children[1]) }
      elsif node && node.type == :rescue
        emit_rescue_part(node)
      else
        indent { stmts(node) }
      end
    end

    def emit_rescue_part(node)
      return indent { stmts(nil) } unless node
      parts = node.children.dup
      ensure_node = parts.last && parts.last.type == :ensure ? parts.pop : nil
      else_node = nil
      last = parts.last
      if last && last.type != :resbody
        else_node = parts.pop
      elsif last.nil?
        parts.pop
      end
      main = parts.shift
      resbodies = parts.compact
      # The else body runs right after the main body: on an exception,
      # control jumps straight to the resbodies, skipping it.
      indent { stmts(main) }
      indent { stmts(else_node) } if else_node
      resbodies.each { |rb| emit_resbody(rb) }
      if ensure_node
        line("ensure")
        indent { stmts(ensure_node.children[0]) }
      end
    end

    def emit_resbody(node)
      excs, var_node, body = *node
      var = var_node ? var_node.children[0].to_s : nil
      classes = excs ? excs.children.map { |c| ex(c) }.join(" | ") : nil
      head = +"rescue"
      head << " #{var}" if var
      head << " : #{classes}" if classes && var
      head << " #{classes}" if classes && !var
      line(head)
      indent { stmts(body) }
    end

    def emit_class(node)
      name_node, super_node, body = *node
      @class_stack << const_base_name(name_node)
      outer_visibility = @visibility
      @visibility = nil
      line("class #{const_str(name_node)}#{super_node ? " < #{const_str(super_node)}" : ""}")
      indent { stmts(body) }
      # Instance-or-class dispatch (X.new rescue X): the class member of
      # the union needs the instance methods as class stubs. The class
      # path only runs for classes that fail to instantiate -- for the
      # others the stubs are unreachable.
      if @inf.dispatch_class?(const_path(name_node))
        emit_dispatch_stubs(body)
      end
      @class_stack.pop
      @visibility = outer_visibility
      line("end")
    end

    def emit_dispatch_stubs(body)
      defs = []
      attr_names = []
      collect = lambda do |n|
        next unless n.is_a?(Parser::AST::Node)
        if n.type == :def
          defs << n
        elsif n.type == :send && n.children[0].nil? &&
              %i[attr_reader attr_writer attr_accessor].include?(n.children[1]) &&
              n.children[2..-1].all? { |a| a.type == :sym }
          n.children[2..-1].each { |a| attr_names << a.children[0] }
        elsif n.type == :begin
          n.children.each { |c| collect.call(c) }
        end
      end
      collect.call(body)
      defs.each do |d|
        name = d.children[0]
        params = def_params(d, d.children[1])
        line
        line("# crystalize: class-level dispatch stub (instance-or-class union)")
        line("def self.#{name}(#{params.join(", ")})")
        indent { line(%(raise Exception.new("class dispatch stub: #{name}"))) }
        line("end")
      end
      attr_names.each do |name|
        line
        line("# crystalize: class-level dispatch stub (instance-or-class union)")
        line("def self.#{name}")
        indent { line(%(raise Exception.new("class dispatch stub: #{name}"))) }
        line("end")
      end
    end

    def emit_module(node)
      name_node, body = *node
      @class_stack << const_base_name(name_node)
      outer_visibility = @visibility
      @visibility = nil
      line("module #{const_str(name_node)}")
      indent { stmts(body) }
      @class_stack.pop
      @visibility = outer_visibility
      line("end")
    end

    # class << self / class << Const: the defs inside are singleton
    # methods -> `def self.x` (optionally inside a reopened module).
    # Ruby &block used as a value (called, nil-checked) cannot be a
    # Crystal block (blocks are always required there): it becomes an
    # optional positional Proc parameter.
    VALUE_BLOCK_METHODS = [].freeze

    def value_block_def?(def_node)
      return false unless def_node
      args = def_node.children[1]
      block_arg = args.children.find { |a| a.type == :blockarg }
      return false unless block_arg
      name = block_arg.children[0].to_s
      body = def_node.children[2]
      return false unless body
      node_refs_name?(body, name) && node_uses_block_as_value?(body, name)
    end

    def node_uses_block_as_value?(node, name)
      return false unless node.is_a?(Parser::AST::Node)
      if node.type == :send && node.children[1] == :[] &&
         node.children[0] && node.children[0].type == :lvar &&
         node.children[0].children[0].to_s == name
        return true
      end
      if node.type == :send && node.children[1] == :call &&
         node.children[0] && node.children[0].type == :lvar &&
         node.children[0].children[0].to_s == name
        return true
      end
      node.children.any? { |c| node_uses_block_as_value?(c, name) }
    end

    def node_refs_name?(node, name)
      return false unless node.is_a?(Parser::AST::Node)
      if %i[lvar arg].include?(node.type) && node.children[0].to_s == name
        return true
      end
      node.children.any? { |c| node_refs_name?(c, name) }
    end

    # `yield` guarded by block_given?: Crystal requires a block for any
    # yielding method -- fold the pattern into a block param.
    YIELD_GUARD = [:block_given_p].freeze

    def emit_block_given_guard(body)
      return body unless body
      nodes = body.type == :begin ? body.children : [body]
      nodes.each do |n|
        next unless n.is_a?(Parser::AST::Node)
        # return unless block_given?  /  yield self if block_given?
        if n.type == :if && n.children[2].nil? &&
           n.children[0].type == :send && n.children[0].children[1] == :block_given?
          return n.children[1]
        end
        if n.type == :send && n.children[0].nil? &&
           %i[block_given?].include?(n.children[1])
          return nil # bare block_given? call
        end
      end
      body
    end

    def block_given_guarded?(body)
      return false unless body
      nodes = body.type == :begin ? body.children : [body]
      nodes.any? { |n| n.is_a?(Parser::AST::Node) && block_given_guard_node?(n) }
    end

    def block_given_guard_node?(n)
      return false unless n.is_a?(Parser::AST::Node)
      # `return unless block_given?` (else-branch) or `if block_given? ... `
      return true if n.type == :if &&
                     (n.children[0].type == :send && n.children[0].children[1] == :block_given?)
      n.type == :send && n.children[0].nil? &&
        %i[block_given?].include?(n.children[1])
    end

    def strip_block_given_guard(body)
      nodes = body.type == :begin ? body.children : [body]
      kept = nodes.reject { |n| block_given_guard_node?(n) }
      kept = kept.map { |n| strip_guard_inside(n) }
      kept.compact!
      return nil if kept.empty?
      kept.size == 1 ? kept.first : Parser::AST::Node.new(:begin, kept)
    end

    def strip_guard_inside(n)
      return n unless n.is_a?(Parser::AST::Node)
      if n.type == :begin
        kept = n.children.reject { |c| block_given_guard_node?(c) }
        return nil if kept.empty?
        return kept.first if kept.size == 1
        return Parser::AST::Node.new(:begin, kept)
      end
      n
    end

    def splat_only?(def_node)
      args = def_node.children[1]
      args.children.size == 1 && args.children[0].type == :restarg
    end

    # Fallback arity source: `@a, @b = *args` in the body tells how many
    # positional slots the splat captures.
    def splat_masgn_arity(body)
      return nil unless body
      nodes = body.type == :begin ? body.children : [body]
      nodes.each do |n|
        next unless n && n.type == :masgn
        rhs = n.children[1]
        rhs = rhs.children[0] if rhs && rhs.type == :array && rhs.children.size == 1 && rhs.children[0].type == :splat
        return n.children[0].children.size if rhs && rhs.type == :splat
      end
      nil
    end

    def emit_sclass(node)
      expr, body = *node
      outer_sclass = @in_sclass
      outer_visibility = @visibility
      @visibility = nil
      if expr && expr.type == :self
        @in_sclass = true
        stmts(body)
      elsif expr && %i[const cbase].include?(expr.type)
        @in_sclass = true
        line("module #{const_str(expr)}")
        indent { stmts(body) }
        line("end")
      else
        raise UnsupportedError, "class << #{expr ? expr.type : 'nil'} is not supported (line #{line_of(node)})"
      end
      @in_sclass = outer_sclass
      @visibility = outer_visibility
    end

    def emit_if(node)
      cond, t, f = *node
      # `stmt if block_given?` inside a traverse method: the yield
      # becomes a guarded __block call. The statement (often an
      # assignment wrapping the yield) runs only when the block is
      # given -- Ruby skips the whole assignment without one.
      if f.nil? && cond && cond.type == :send && cond.children[0].nil? &&
         cond.children[1] == :block_given? && contains_yield?(t)
        outer = @inline_guarded_yield
        @inline_guarded_yield = true
        line("if !__block.nil?")
        indent { stmt(t) }
        line("end")
        @inline_guarded_yield = outer
        return
      end
      # `module Diff; end unless defined? Diff` (parser: else-branch
      # declaration): Crystal requires are once-only and reopening a
      # module is safe, so the guard is dropped.
      if cond && cond.type == :defined? && t.nil? && f && %i[module class].include?(f.type)
        stmt(f)
        return
      end
      # Constant-fold `Decl unless <literal>.respond_to?(:sym)` guards:
      # evaluate on the Ruby running the converter (dead code drops).
      if f && %i[module class].include?(f.type) && t.nil? && cond &&
         cond.type == :send && cond.children[1] == :respond_to? &&
         cond.children[0] && %i[int float str sym].include?(cond.children[0].type) &&
         cond.children[2] && cond.children[2].type == :sym
        guard_true = cond.children[0].children[0].respond_to?(cond.children[2].children[0])
        stmt(f) unless guard_true
        return
      end
      cond = hoist_condition_assignment(cond)
      if f.nil? && simple_stmt?(t)
        negated = negation?(cond)
        # `module Diff; end unless defined? Diff` guards double-loading:
        # Crystal requires are once-only and module reopen is safe, so
        # the guard is dropped.
        if negated && unwrap_negation(cond).type == :defined?
          stmt(t)
          return
        end
        # `stmt if x` with nilable x: x is non-nil inside the statement.
        narrowed_before = @narrowed.size
        if !negated && cond.type == :lvar && @inf.nilable?(cond)
          @narrowed.push(cond.children[0].to_s)
        end
        body_s = inline_stmt(t)
        cond_s = negated ? cond_expr(unwrap_negation(cond), nil, t) : cond_expr(cond, t, nil)
        kw = negated ? "unless" : "if"
        line("#{body_s} #{kw} #{cond_s}")
        @narrowed.pop(@narrowed.size - narrowed_before)
        return
      end
      # cond may be rewritten by the hoist above (assignment in the
      # condition); pass the rewritten node down so the condition is
      # not hoisted twice.
      emit_if_form(Parser::AST::Node.new(:if, [cond, t, f]), nil)
    end

    def emit_if_form(node, prefix)
      cond, t, f = *node
      cond = hoist_condition_assignment(cond)
      # `if block ... else ALT end` (value-block param): the then-branch
      # maps over the generic Proc -- cast its result to the
      # alternative branch's type.
      outer_cast = @block_branch_cast
      if f && cond && cond.type == :lvar &&
         @current_block_param == cond.children[0].to_s
        @block_branch_cast = ex(f)
      end
      @cond_depth += 1
      cond_s = cond_expr(cond, t, f)
      @cond_depth -= 1
      line("#{prefix}if #{cond_s}")
      indent { stmts(t) }
      while f
        if f.type == :if
          c2, t2, f2 = *f
          @cond_depth += 1
          elsif_s = cond_expr(c2, t2, f2)
          @cond_depth -= 1
          line("elsif #{elsif_s}")
          indent { stmts(t2) }
          f = f2
        else
          line("else")
          indent { stmts(f) }
          f = nil
        end
      end
      line("end")
      @block_branch_cast = outer_cast
    end

    def emit_loop(node, kw)
      cond, body = *node
      @cond_depth += 1
      cond_s = ex(cond)
      @cond_depth -= 1
      line("#{kw} #{cond_s}")
      indent { stmts(body) }
      line("end")
    end

    def emit_case(node, prefix)
      cond, *rest = *node
      rest = rest.compact
      if cond.nil?
        # Ruby's subjectless case: when-conditions with no comparand.
        # Crystal has no such form -- emit an if/elsif chain.
        whens = rest.select { |w| w.type == :when }
        els = rest.find { |w| w.type != :when }
        whens.each_with_index do |w, i|
          # Subjectless case: when-conditions test plain truthiness.
          @cond_depth += 1
          conds = w.children[0...-1].map { |c| ex(c) }.join(" || ")
          @cond_depth -= 1
          keyword = i.zero? ? "if" : "elsif"
          line("#{prefix}#{keyword} #{conds}") if i.zero?
          line("#{keyword} #{conds}") unless i.zero?
          indent { stmts(w.children[-1]) }
          prefix = ""
        end
        if els
          line("else")
          indent { stmts(els) }
        end
        line("end")
        return
      end
      line("#{prefix}case #{ex(cond)}")
      els = nil
      rest.each do |w|
        if w.type == :when
          *conds, wbody = *w
          line("when #{conds.map { |c| ex(c) }.join(", ")}")
          indent { stmts(wbody) }
        else
          els = w
        end
      end
      if els
        line("else")
        indent { stmts(els) }
      end
      line("end")
    end

    def emit_begin_block(node)
      inner = node.children[0]
      if inner && %i[rescue ensure].include?(inner.type)
        line("begin")
        emit_handled_body(inner)
        line("end")
      else
        stmts(inner)
      end
    end

    def emit_block_stmt(node)
      call, args_node, body = *node
      head = block_head(node)
      # Ruby's Kernel#loop stops silently on StopIteration (e.g. when
      # an Enumerator runs dry); Crystal's loop does not.
      if call.type == :send && call.children[0].nil? && call.children[1] == :loop
        ruby_compat!
        line("while true")
        indent do
          line("begin")
          indent { stmts(body) }
          line("rescue _ex : StopIteration")
          indent { line("break") }
          line("end")
        end
        line("end")
        return
      end
      destructure = destructured_block_params(args_node, call)
      if destructure
        line("#{head} do |__pair|")
        indent do
          destructure.each_with_index { |n, i| line("#{n} = __pair[#{i}]") }
          stmts(body)
        end
      else
        params = block_params_str(args_node)
        line("#{head} do#{params}")
        indent { stmts(body) }
      end
      line("end")
      # Maps over the generic value-block Proc cannot infer their return
      # type; cast to the alternative branch's type (the branch only
      # runs when a block was actually passed).
      if @block_branch_cast && call.type == :call_check
        # placeholder
      end
      if @block_branch_cast && call.type == :send && call.children[1] == :map &&
         value_block_param_used?(body)
        @lines[-1] = "end.as(typeof(#{@block_branch_cast}))"
      end
    end

    # Ruby destructures array elements into multiple block parameters
    # (arr.each do |a, b|); Crystal's each yields one element.
    def destructured_block_params(args_node, call)
      return nil unless args_node.children.size >= 2
      return nil unless args_node.children.all? { |a| a.type == :arg }
      return nil unless call.type == :send
      meth = call.children[1]
      return nil if %i[each_with_index each_with_object with_index].include?(meth)
      recv = call.children[0]
      rt = recv ? @inf.type(recv) : []
      return nil if rt.any? { |t| t.is_a?(Inference::HashT) }
      args_node.children.map { |a| a.children[0].to_s }
    end

    def emit_for(node)
      target, collection, body = *node
      params = target.children[0] ? " |#{assign_target(target)}|" : ""
      line("#{ex(collection, 90)}.each do#{params}")
      indent { stmts(body) }
      line("end")
    end

    def emit_send_stmt(node)
      recv, meth, *args = *node
      # $LOAD_PATH manipulation has no Crystal equivalent (requires are
      # file-relative there); the statement converts to a note.
      if recv && recv.type == :gvar && recv.children[0].to_s == "$LOAD_PATH" &&
         %i[unshift <<].include?(meth)
        line("# crystalize: $LOAD_PATH manipulation dropped (line #{line_of(node)})")
        return
      end
      if recv.nil? && meth == :instance_variable_set && (name = static_ivar_name(args[0])) && args[1]
        line("#{name} = #{ex(args[1])}")
        return
      end
      if recv.nil? && meth == :instance_variable_get && (name = static_ivar_name(args[0]))
        line(name)
        return
      end
      if %i[send public_send].include?(meth) && (rewritten = rewrite_static_send(node, meth, args))
        return emit_send_stmt(rewritten)
      end
      if recv.nil? && ATTR_MAP.key?(meth) && args.all? { |a| a.type == :sym }
        line("#{ATTR_MAP[meth]} #{args.map { |a| a.children[0] }.join(", ")}")
        return
      end
      # alias_method :new_name, :old_name: forwarding method (Crystal
      # has no aliasing, but a def that calls the old one works).
      if recv.nil? && meth == :alias_method && args.size == 2 &&
         args.all? { |a| a.type == :sym }
        new_name = args[0].children[0]
        old_name = args[1].children[0]
        unless new_name.to_s =~ /\A[A-Z]/
          target = @in_sclass || @inf.module_function?(old_name) ? "self.#{old_name}" : old_name.to_s
          prefix = @in_sclass ? "self." : ""
          line("def #{prefix}#{new_name}(*__args)")
          indent { line("#{target}(*__args)") }
          line("end")
        else
          line("# crystalize: alias #{new_name} -> #{old_name} (uppercase methods are illegal; calls rewritten)")
        end
        return
      end
      if recv.nil? && meth == :module_function
        # module_function :m -> the def is emitted as `def self.m`
        return
      end
      if recv.nil? && meth == :private && args.size == 1 && args[0].type == :sym && args[0].children[0] == :new
        # `private :new` (Ruby hides the constructor): reproduce the
        # runtime control flow -- callbacks_for's rescue kicks in.
        line("def self.new")
        indent { line(%(raise Exception.new("private method new called"))) }
        line("end")
        return
      end
      # Symbol-argument visibility calls: Crystal's private is
      # stricter; the method stays public (documented deviation).
      if recv.nil? && !args.empty? && %i[private protected public module_function].include?(meth) &&
         args.all? { |a| a.type == :sym }
        line("# crystalize: #{meth} #{args_str(args)} dropped (visibility differs)")
        return
      end
      if recv.nil? && %i[private protected public module_function].include?(meth) && args.empty?
        # Bare visibility declarations: Crystal needs `private def`, so
        # remember the mode and attach it to the following defs.
        @visibility = (meth == :public ? nil : meth.to_s)
        return
      end
      if recv.nil? && meth == :puts && args.size == 1 &&
         (t = @inf.type(args[0])).any? { |x| x.is_a?(Inference::ArrayT) } &&
         t.all? { |x| x.is_a?(Inference::ArrayT) || x == :unknown }
        # Ruby's puts prints an array element by element; Crystal prints the
        # whole array. Rewrite as an explicit each loop. Mixed unions
        # (String-or-Array returns) keep plain puts: .each would not
        # type-check on the scalar members.
        line("#{ex(args[0], 90)}.each do |line|")
        indent { line("puts(line)") }
        line("end")
        return
      end
      if meth == :call && recv && recv.type == :lvar &&
         @current_block_param == recv.children[0].to_s && @block_branch_cast
        return ["#{id(recv.children[0])}.not_nil!.call(#{args_str(args)}).as(Nil)", 90]
      end
      if meth == :[]=
        recv, _m, key, value = *node
        recv_s = nilsafe_recv_str(recv, :[]=)
        # Recursive array write: links[k] = [a, b, c] -> Box.new(a, b, c).
        # Ruby's auto-extend applies: grow the array up to k first.
        rat = @inf.type(recv).find { |t| t.is_a?(Inference::ArrayT) && @inf.recursive_array_elem(t) }
        if rat && value && value.type == :array
          cls = link_class_name(rat)
          rhs = "#{cls}.new(#{value.children.map { |c| ex(c) }.join(", ")})"
          emit_oob_write(recv, recv_s, key, rhs, force: true) ||
            line("#{recv_s}[#{ex(key)}] = #{rhs}")
          return
        end
        value_s = ex(value)
        # Mixed-type receivers (nested literals like `ea[2][1] = nil`,
        # where ea[2] is statically String | Array): Ruby dispatches at
        # runtime; Crystal needs the is_a? narrowing to see []=. Before
        # the String rewrite: the Array member is the write target.
        rt = @inf.type(recv)
        if rt.any? { |t| t.is_a?(Inference::ArrayT) } &&
           rt.any? { |t| !t.is_a?(Inference::ArrayT) && t != :unknown && t != :nil }
          line("__recv = #{recv_s}")
          line("if __recv.is_a?(Array)")
          indent { line("__recv[#{ex(key)}] = #{value_s}") }
          line("end")
          return
        end
        # String index assignment: Crystal strings are immutable.
        if string_index_write?(recv, key)
          line("#{recv_s} = #{recv_s}[0, #{narrowed_ex(key)}] + #{ex(value)} + #{recv_s}[(#{narrowed_ex(key)} + 1)..-1]")
          return
        end
        # Ruby's []= auto-extends the array with nils on out-of-bounds
        # indexes; Crystal raises IndexError.
        return if emit_oob_write(recv, recv_s, key, value_s)
        # DynArray-маршрутизированный получатель: DynArray#[]= принимает
        # nil (Ruby хранит nil), not_nil! не нужен и уронил бы легальную
        # запись nil.
        if value && value.type != :nil && @inf.nilable?(value) && !hash_typed_recv?(recv) &&
           !dyn_routed_recv?(recv)
          # Assigning a nilable value to a typed Crystal array needs not_nil!
          # (a literal nil is an explicit Ruby nil store, not a nilable read).
          value_s = "#{value_s}.not_nil!"
        end
        line("#{recv_s}[#{ex(key)}] = #{value_s}")
        return
      end
      line(ex(node))
    end

    def array_typed?(node)
      @inf.type(node).any? { |t| t.is_a?(Inference::ArrayT) }
    end

    # Ruby's []= auto-extends arrays past their end (nil-filling the
    # gap); Crystal raises IndexError. Emits the extend loop for
    # nilable-element arrays declared as `[] of T` (the annotation
    # matches the elem union); returns true when emitted, false when
    # the caller should write plainly. force: recursive arrays are
    # nilable by construction (auto-extend).
    def emit_oob_write(recv, recv_s, key, value_str, force: false)
      # DynArray#[]= авто-расширяется сам — цикл не нужен.
      return false if dyn_routed_recv?(recv)
      at = @inf.type(recv).find { |t| t.is_a?(Inference::ArrayT) }
      return false unless at && %i[lvar ivar].include?(recv.type) &&
                          !hash_typed_recv?(recv)
      return false unless force ||
                          ((at.elem - [:unknown]).include?(:nil) && @inf.empty_declared?(at))
      if key && %i[lvar int].include?(key.type)
        key_s = ex(key)
        line("while #{recv_s}.size <= #{key_s}")
        indent { line("#{recv_s} << nil") }
        line("end")
        line("#{recv_s}[#{key_s}] = #{value_str}")
      else
        line("__idx = #{ex(key)}")
        line("while #{recv_s}.size <= __idx")
        indent { line("#{recv_s} << nil") }
        line("end")
        line("#{recv_s}[__idx] = #{value_str}")
      end
      true
    end

    # Array-ish receivers for Enumerator wrapping: typed arrays, array
    # literals, ranges (possibly parenthesized).
    def arrayish?(node)
      return false unless node
      node = node.children[0] if node.type == :begin && node.children.size == 1
      return true if %i[range irange erange array].include?(node.type)
      array_typed?(node)
    end

    def hash_typed_recv?(recv)
      @inf.type(recv).any? { |t| t.is_a?(Inference::HashT) }
    end

    # (send X :[] int...) where X reads as a String: in Crystal the read
    # yields a Char.
    def string_index_read?(recv)
      recv && recv.type == :send && recv.children[1] == :[] &&
        recv.children[0] && @inf.type(recv.children[0]).include?(:string)
    end

    def string_index_write?(recv, key)
      recv && @inf.type(recv).include?(:string) && key && key.type == :int
    end

    # ---- expressions ----

    def ex(node, min_prec = 0)
      s, prec = build(node)
      prec < min_prec ? "(#{s})" : s
    end

    def build(node)
      case node.type
      when :int
        v = node.children[0]
        # Ruby integers are 64-bit: promote literals big enough that
        # Crystal's Int32 arithmetic could overflow (Crystal already
        # types literals above Int32::MAX as Int64).
        s = v.to_s
        s += "_i64" if v.abs >= 1_048_576 && v.abs <= 2_147_483_647
        [s, 100]
      when :float
        [node.children[0].to_s, 100]
      when :str
        [node.children[0].inspect, 100]
      when :sym
        [node.children[0].inspect, 100]
      when :true, :false, :nil
        [node.type.to_s, 100]
      when :lvar, :arg
        [id(node.children[0]), 100]
      when :ivar, :cvar
        [id(node.children[0]), 100]
      when :gvar
        # Globals with equivalents map to Crystal constants; the analyzer
        # refuses every other $global, so this raise is a backstop.
        name = node.children[0].to_s
        unless GLOBALS.key?(name)
          raise UnsupportedError, "global variable #{name} has no Crystal equivalent (line #{line_of(node)})"
        end
        [GLOBALS[name], 100]
      when :self
        ["self", 100]
      when :const
        [const_str(node), 100]
      when :yield
        if @inline_guarded_yield
          args = node.children
          return [args.empty? ? "__block.not_nil!.call" : "__block.not_nil!.call(#{args_str(args)})", 90]
        end
        [(node.children.empty? ? "yield" : "yield(#{args_str(node.children)})"), 90]
      when :begin
        c = node.children
        return ["(#{ex(c[0])})", 100] if c.size == 1
        [c.map { |x| ex(x) }.join("; "), 1]
      when :dstr
        [emit_dstr(node), 100]
      when :irange
        ["#{ex(node.children[0], 11)}..#{ex(node.children[1], 10)}", 10]
      when :erange
        ["#{ex(node.children[0], 11)}...#{ex(node.children[1], 10)}", 10]
      when :splat
        ["*#{ex(node.children[0])}", 90]
      when :regexp
        [emit_regexp(node), 100]
      when :nth_ref
        ["$#{node.children[0]}", 100]
      when :back_ref
        case node.children[0].to_s
        when "$`" then ["$~.pre_match", 100]
        when "$'" then ["$~.post_match", 100]
        when "$&" then ["$~[0]", 100]
        else ["$~", 100]
        end
      when :array
        [emit_array(node), 100]
      when :hash
        [emit_hash(node), 100]
      when :if
        cond, t, f = *node
        @cond_depth += 1
        cond_s = pred_cond_str(cond, t, f) || ex(cond, 11)
        @cond_depth -= 1
        ["#{cond_s} ? #{ex(t, 10)} : #{ex(f, 10)}", 10]
      when :and
        left = node.children[0]
        if left && left.type == :lvar && @inf.nilable?(left)
          name = left.children[0].to_s
          outer = @narrowed.size
          @narrowed.push(name) unless @narrowed.include?(name)
          right_s = ex(node.children[1], 31)
          @narrowed.pop(@narrowed.size - outer)
          ["!#{name}.nil? && #{right_s}", 30]
        else
          ["#{ex(node.children[0], 30)} && #{ex(node.children[1], 31)}", 30]
        end
      when :or
        ["#{ex(node.children[0], 20)} || #{ex(node.children[1], 21)}", 20]
      when :send
        build_send(node)
      when :csend
        build_csend(node)
      when :block
        build_block_expr(node)
      when :super
        ["super(#{args_str(node.children)})", 90]
      when :zsuper
        ["super", 90]
      when :yield
        [node.children.empty? ? "yield" : "yield(#{args_str(node.children)})", 90]
      when :defined?
        raise UnsupportedError, "defined? is not supported (line #{line_of(node)})"
      when :lvasgn, :ivasgn
        # Assignment as an expression: `return @flag = true`.
        name, value = node.children
        ["#{name} = #{ex(value)}", 100]
      when :or_asgn, :and_asgn
        # `x ||= y` / `x &&= y`: Crystal has the same operators, and
        # accepts them in expression position (verified on 1.22). The
        # lhs is an assign node with only a name (no value child), so
        # it goes through assign_target like the statement branch.
        op = node.type == :or_asgn ? "||=" : "&&="
        ["#{assign_target(node.children[0])} #{op} #{ex(node.children[1])}", 100]
      when :match_with_lvasgn
        # `/re/ =~ str`: the regexp-on-left form of String#=~.
        re, target = node.children
        unless re && re.type == :regexp && target
          raise UnsupportedError, "=~ with a non-regexp operand is not convertible (line #{line_of(node)})"
        end
        build_regex_match(target, re)
      else
        raise UnsupportedError, "cannot emit expression node :#{node.type} (line #{line_of(node)})"
      end
    end

    # Static metaprogramming: obj.send(:name, ...) with a literal name
    # becomes obj.name(...); instance_variable_get(:@x) and
    # instance_variable_set(:@x, v) on self become direct ivar access.
    def rewrite_static_send(node, meth, args)
      recv = node.children[0]
      target = args[0] && %i[sym str].include?(args[0].type) ? args[0].children[0].to_s : nil
      return nil unless target
      unless target.match?(/\A[a-zA-Z_][a-zA-Z0-9_]*[?!=]?\z/)
        raise UnsupportedError, "##{meth}(:#{target}) has a special method name with no direct-call form (line #{line_of(node)})"
      end
      Parser::AST::Node.new(:send, [recv, target.to_sym, *args[1..-1]])
    end

    def static_ivar_name(arg)
      s = arg && %i[sym str].include?(arg.type) ? arg.children[0].to_s : nil
      s && s.match?(/\A@[a-zA-Z_][a-zA-Z0-9_]*\z/) ? s : nil
    end

    def build_send(node)
      recv, meth, *args = *node

      # A recognized `opts[:k]` / `opts.fetch(:k)` read of a **opts
      # parameter becomes the parameter reference (the hash no longer
      # exists in the emitted code).
      if (k = @inf.kwrest_read(node))
        return [k, 100]
      end

      # `str =~ /re/`: String#=~ (the regexp-on-left form is the
      # match_with_lvasgn node in build).
      if meth.to_s == "=~"
        unless args.size == 1 && args[0].type == :regexp
          raise UnsupportedError, "=~ with a non-regexp operand is not convertible (line #{line_of(node)})"
        end
        return build_regex_match(recv, args[0])
      end

      if %i[send public_send].include?(meth) && (rewritten = rewrite_static_send(node, meth, args))
        return build_send(rewritten)
      end

      if recv.nil? && meth == :instance_variable_get && (name = static_ivar_name(args[0]))
        return [name, 100]
      end
      if recv.nil? && meth == :instance_variable_set && (name = static_ivar_name(args[0])) && args[1]
        return ["(#{name} = #{ex(args[1])})", 100]
      end

      return build_kernel_call(node, meth, args) if recv.nil?

      if meth == :!
        return ["!#{ex(recv, 80)}", 80]
      end
      if meth == :-@ || meth == :+@
        return ["#{meth == :-@ ? "-" : "+"}#{ex(recv, 80)}", 80]
      end

      # Ruby's s[i] is a 1-char String; Crystal's is a Char. Comparisons
      # with single-character string literals become Char comparisons.
      if %i[== !=].include?(meth) && args.size == 1 && args[0].type == :str &&
         args[0].children[0].length == 1 && string_index_read?(recv)
        op = meth == :== ? "==" : "!="
        return ["#{ex(recv, 40)} #{op} #{char_literal(args[0].children[0])}", 40]
      end

      # Index assignment in expression position (e.g. modifier-if bodies).
      if meth == :call && recv && recv.type == :lvar &&
         @current_block_param == recv.children[0].to_s && @block_branch_cast
        return ["#{id(recv.children[0])}.not_nil!.call(#{args_str(args)}).as(Nil)", 90]
      end
      if meth == :[]=
        recv, _m, key, value = *node
        recv_s = nilsafe_recv_str(recv, :[]=)
        rat = @inf.type(recv).find { |t| t.is_a?(Inference::ArrayT) && @inf.recursive_array_elem(t) }
        if rat && value && value.type == :array
          cls = link_class_name(rat)
          return ["#{recv_s}[#{ex(key)}] = #{cls}.new(#{value.children.map { |c| ex(c) }.join(", ")})", 5]
        end
        if string_index_write?(recv, key)
          return ["#{recv_s} = #{recv_s}[0, #{narrowed_ex(key)}] + #{ex(value)} + #{recv_s}[(#{narrowed_ex(key)} + 1)..-1]", 5]
        end
        value_s = ex(value)
        # DynArray-маршрутизированный получатель: not_nil! не нужен
        # (DynArray#[]= принимает nil) и уронил бы легальную запись nil.
        if value && value.type != :nil && @inf.nilable?(value) && !hash_typed_recv?(recv) &&
           !dyn_routed_recv?(recv)
          value_s = "#{value_s}.not_nil!"
        end
        return ["#{recv_s}[#{ex(key)}] = #{value_s}", 5]
      end

      # String#<< appends in place in Ruby; Crystal strings are immutable.
      # A String-or-Array union (polymorphic `res = src.class.new`)
      # dispatches through the shard: no single Crystal method fits both.
      if meth == :<< && args.size == 1 && @inf.type(recv).include?(:string)
        rt = @inf.type(recv)
        recv_s = ex(recv, 40)
        if rt.any? { |t| t.is_a?(Inference::ArrayT) }
          ruby_compat!
          return ["#{recv_s} = Ruby.shovel(#{recv_s}, #{ex(args[0], 41)})", 5]
        end
        return ["#{recv_s} = #{recv_s} + #{ex(args[0], 41)}", 5]
      end

      # Array pushes of subclass-instance unions cast to the most
      # derived class: the container types collapsed (see
      # container_type_name), so the raw union would not fit `<< (T)`.
      if meth == :<< && args.size == 1 &&
         @inf.type(recv).any? { |t| t.is_a?(Inference::ArrayT) }
        vt = @inf.type(args[0])
        insts = vt.select { |t| t.is_a?(Inference::InstanceT) }
        collapsed = collapse_instance_types(insts)
        if insts.size > 1 && collapsed.size < insts.size
          target = union_type_name(collapsed)
          return ["#{ex(recv, 40)}.<<(#{ex(args[0], 41)}.as(#{target}))", 90] if target
        end
      end

      # Bang (mutating) methods do not exist in Crystal: reassignment.
      if recv && BANG_METHODS.include?(meth)
        recv_s = ex(recv, 90)
        plain = meth.to_s.sub(/!\z/, "").to_sym
        name = METHOD_RENAME.fetch(plain, plain).to_s
        return ["#{recv_s} = #{recv_s}.#{name}#{args.empty? ? "" : "(#{args_str(args)})"}", 5]
      end

      # String#% is Ruby's format(): route through the shard.
      if meth == :% && args.size == 1 && @inf.type(recv).include?(:string)
        ruby_compat!
        return ["#{SHARD_NS}.format(#{ex(recv)}, #{ex(args[0])})", 100]
      end

      # Integer ** overflows Int32 long before Ruby's 64-bit range ends:
      # promote the base when the literal result (or the exponent)
      # proves it.
      if meth == :"**" && args.size == 1 && args[0].type == :int &&
         args[0].children[0] >= 0 && @inf.type(recv).include?(:int) &&
         !@inf.type(recv).include?(:float)
        exp = args[0].children[0]
        base_lit = recv.type == :int ? recv.children[0] : nil
        overflows = if base_lit
                      (base_lit ** exp) > 2_147_483_647
                    else
                      exp >= 31
                    end
        if overflows
          base = base_lit ? "#{recv.children[0]}_i64" : "#{ex(recv, 70)}.to_i64"
          return ["#{base} ** #{ex(args[0], 70)}", 70]
        end
      end

      if BINARY.key?(meth) && args.size == 1
        return build_operator(recv, meth, args[0])
      end

      if meth == :call && recv && recv.type == :lvar &&
         @current_block_param == recv.children[0].to_s && @block_branch_cast
        return ["#{id(recv.children[0])}.not_nil!.call(#{args_str(args)}).as(Nil)", 90]
      end
      if meth == :[]
        # Recursive-array element access: link[0] -> .a0
        lt = @inf.type(recv).find { |t| t.is_a?(Inference::LinkT) }
        if lt && args.size == 1 && args[0].type == :int
          idx = args[0].children[0]
          positions = @inf.recursive_array_elem(lt.at)
          if positions && idx < positions.size
            return ["#{ex(recv, 90)}.a#{idx}", 90]
          end
        end
        # Ruby Proc#[] on the value-block parameter -> .call
        if recv && recv.type == :lvar &&
           @current_block_param == recv.children[0].to_s
          call_s = "#{id(recv.children[0])}.not_nil!.call(#{args_str(args)})"
          # Inside a mapped block branch the generic Proc return cannot
          # be inferred: cast (the branch only runs when a block exists).
          call_s += ".as(Nil)" if @block_branch_cast
          return [call_s, 90]
        end
        # Ruby String#[i] -> 1-char String; Crystal's -> Char. Use the
        # 2-arg slice form for String-ish receivers (no ArrayT in the
        # type: real arrays keep the 1-arg element read). Looks through
        # .not_nil! wrappers.
        probe = recv && recv.type == :send && recv.children[1] == :not_nil! ? recv.children[0] : recv
        t0 = @inf.type(probe)
        if t0.include?(:string) && (t0 - %i[string unknown char]).empty? &&
           args.size == 1 && %i[int lvar].include?(args[0].type)
          return ["#{nilsafe_recv_str(recv, :[])}[#{narrowed_ex(args[0])}, 1]", 90]
        end
        recv_s = nilsafe_recv_str(recv, :[])
        key_s = narrowed_args_str(args)
        # Recursive arrays are grown by Ruby-style auto-extending
        # writes: reads past the end must return nil like Ruby's.
        # Mixed String-or-Array receivers (polymorphic sequences):
        # Ruby's OOB read returns nil; both #[]? overloads exist.
        # Range slices are excluded: they feed splat-new base chains.
        rat = @inf.type(recv).find { |t| t.is_a?(Inference::ArrayT) && @inf.recursive_array_elem(t) }
        mixed_seq = args.size == 1 && args[0] &&
                    !%i[irange erange].include?(args[0].type) &&
                    t0.include?(:string) &&
                    t0.any? { |t| t.is_a?(Inference::ArrayT) }
        # Гетерогенный массив: чтение вне границ у Ruby возвращает nil,
        # Crystal бросает IndexError — используем []?. Переменные,
        # маршрутизированные в DynArray, исключены: DynArray#[] уже
        # nil-safe (и []? у него нет).
        hetero_oob = !dyn_routed_recv?(recv) && args.size == 1 && args[0] &&
                     !%i[irange erange].include?(args[0].type) &&
                     t0.any? { |t| t.is_a?(Inference::ArrayT) &&
                              @inf.hetero_array?(t) &&
                              !@inf.recursive_array_elem(t) }
        read_s = @inf.hash_unknown_read[node] || rat || mixed_seq || hetero_oob ? "#{recv_s}[#{key_s}]?" : "#{recv_s}[#{key_s}]"
        return [read_s, 90]
      end

      if meth == :inspect && args.empty?
        ruby_compat!
        return ["#{SHARD_NS}.inspect(#{ex(recv)})", 100]
      end

      name = METHOD_RENAME.fetch(meth, meth).to_s
      # alias_method new_name, old_name: route calls to the target.
      if (at = @inf.alias_target(meth))
        name = METHOD_RENAME.fetch(at, at).to_s
        arg_list = emit_call_args(at, args)
      end
      recv_s = nilsafe_recv_str(recv, meth)
      arg_list = emit_call_args(meth, args) unless @inf.alias_target(meth)

      # Ruby's s[i] is a 1-char String; Crystal's is a Char. Comparisons
      # with single-character string literals become Char comparisons.
      if %i[== !=].include?(meth) && args.size == 1 && args[0].type == :str &&
         args[0].children[0].length == 1 && string_index_read?(recv)
        op = meth == :== ? "==" : "!="
        return ["#{recv_s} #{op} #{char_literal(args[0].children[0])}", 40]
      end

      # RSpec assertion: expect(x).to eq(y) -> x.should eq(y)
      if %i[to not_to to_not].include?(meth) && recv && recv.type == :send &&
         recv.children[0].nil? && recv.children[1] == :expect
        x = recv.children[2]
        negated = meth != :to
        matcher = args.empty? ? "be_nil" : ex(args[0], 20)
        # Parenthesize the subject: `1 + 1.should eq(2)` would bind .should
        # to the last operand only.
        return ["#{ex(x, 90)}.should#{negated ? "_not" : ""} #{matcher}", 20]
      end

      # Ruby's unpack("U*") on a string is the codepoint array.
      if meth == :unpack && args.size == 1 && args[0].type == :str &&
         %w[U* C*].include?(args[0].children[0])
        return [args[0].children[0] == "U*" ? "#{recv_s}.codepoints" : "#{recv_s}.bytes", 90]
      end

      # String#encode(Encoding::UTF_8): Crystal strings are always UTF-8.
      if meth == :encode && args.size == 1 && args[0].type == :const &&
         args[0].children[1] == :UTF_8
        return [recv_s, 90]
      end

      # Object#freeze is a no-op in Crystal: drop it. Same for the Ruby
      # implicit-conversion protocol #to_str (strings pass through).
      if (meth == :freeze || meth == :to_str) && args.empty?
        return [recv_s, 90]
      end

      # Array#shuffle(random: r) / sample(random: r): Ruby takes the RNG
      # as a keyword, ruby.cr's core_ext takes it positionally.
      if %i[shuffle sample].include?(meth) && args.size == 1 &&
         args[0].type == :hash && args[0].children.size == 1 &&
         args[0].children[0].type == :pair &&
         args[0].children[0].children[0].type == :sym &&
         args[0].children[0].children[0].children[0] == :random
        ruby_compat!
        return ["#{recv_s}.#{name}(#{ex(args[0].children[0].children[1])})", 90]
      end

      # X.new(*array): Crystal splats need tuples. Known arity ->
      # positional indexing of the array.
      if meth == :new && args.size == 1 && args[0].type == :splat &&
         recv && recv.type == :const
        klass = recv.children[1].to_s
        arity = @inf.init_arity(klass) ||
                @inf.masgn_ivar_order.fetch(klass, {}).values.max&.+(1)
        if arity && arity > 0
          base = ex(args[0].children[0], 40)
          positional = (0...arity).map do |i|
            elem = "#{base}[#{i}]"
            real = splat_param_union(klass, i)
            t = real.any? ? union_type_name(real) : nil
            t = "String | Char" if t == "String"
            t = "String | Char | Nil" if t == "String | Nil"
            t ||= FALLBACK_PARAM_TYPE
            # Splat sources are generic unions: Crystal may instantiate
            # element types that never overlap T (branches guarded
            # false at runtime), which plain .as rejects at compile
            # time. as? accepts any source; not_nil! keeps non-nilable
            # annotations tight.
            t.include?("Nil") ? "#{elem}.as?(#{t})" : "#{elem}.as?(#{t}).not_nil!"
          end.join(", ")
          return ["#{recv_s}.new(#{positional})", 90]
        end
      end

      # Ruby's .lazy chains map/select/first onto a lazy enumerator;
      # ruby.cr's eager Enumerator keeps the same results.
      if meth == :lazy && args.empty? && arrayish?(recv)
        ruby_compat!
        return ["#{SHARD_NS}::Enumerator.of(#{ex(recv, 90)})", 90]
      end

      # Lazy#force materializes; after map/select the chain is an Array.
      if meth == :force && args.empty? && array_typed?(recv)
        return ["#{recv_s}.to_a", 90]
      end

      # Block-less each_slice/each_cons return a Ruby Enumerator with
      # raising next; wrap the Crystal iterator.
      if %i[each_slice each_cons].include?(meth) && args.size == 1 &&
         args[0].type == :int && !@inf.has_block?(node) && arrayish?(recv)
        ruby_compat!
        return ["#{SHARD_NS}::Enumerator.of(#{ex(recv, 90)}.#{meth}(#{ex(args[0])}))", 90]
      end

      # String#swapcase exists in Crystal only through ruby.cr core_ext.
      if meth == :swapcase && args.empty?
        ruby_compat!
        return ["#{recv_s}.swapcase", 90]
      end

      # Ruby's scan returns matched strings; Crystal's returns
      # MatchData. Patterns without groups give flat strings; with
      # groups Ruby yields arrays of captures. Both go to ruby.cr.
      if meth == :scan && args.size == 1 && args[0].type == :regexp
        ruby_compat!
        method = regexp_has_groups?(args[0]) ? "scan_groups" : "scan"
        return ["#{SHARD_NS}.#{method}(#{recv_s}, #{ex(args[0])})", 100]
      end

      # Array#drop(n) -> slice from n to the end.
      if meth == :drop && args.size == 1 && args[0].type == :int
        return ["#{recv_s}[#{args[0].children[0]}..-1]", 90]
      end

      # Array#flatten(1): non-boxing flat_map idiom (ruby.cr's depth
      # variant boxes into Any, which breaks typed elements).
      if meth == :flatten && args.size == 1 && args[0].type == :int &&
         args[0].children[0] == 1
        return ["#{recv_s}.flat_map { |__x| __x.is_a?(Array) ? __x : [__x] }", 90]
      end

      # Comparable#between?(min, max) does not exist in Crystal.
      if meth == :between? && args.size == 2
        return ["#{recv_s} >= #{ex(args[0])} && #{recv_s} <= #{ex(args[1])}", 20]
      end

      # Float#floor/ceil return Integer in Ruby, Float in Crystal.
      if %i[floor ceil].include?(meth) && args.empty? &&
         @inf.type(recv).include?(:float)
        return ["#{recv_s}.#{name}.to_i", 90]
      end

      # Float#round: Ruby rounds halves away from zero (and returns
      # Integer without digits); Crystal rounds to even. ruby.cr fixes.
      if meth == :round && args.size <= 1 && @inf.type(recv).include?(:float)
        ruby_compat!
        digits = args.empty? ? "" : ", #{ex(args[0])}"
        return ["#{SHARD_NS}.round(#{recv_s}#{digits})", 100]
      end

      # center/ljust/rjust take a Char in Crystal, not a String.
      if CHAR_PAD_METHODS.include?(meth) && args.size == 2 && args[1].type == :str &&
         args[1].children[0].length == 1
        arg_list = "#{ex(args[0])}, #{char_literal(args[1].children[0])}"
      end

      if meth.to_s =~ /\A[a-zA-Z_]\w*=\z/ && args.size == 1
        # attribute writer call: obj.width = 8
        return ["#{recv_s}.#{name.sub(/=\z/, "")} = #{ex(args[0])}", 90]
      end
      ["#{recv_s}.#{name}#{args.empty? && arg_list.empty? ? "" : "(#{arg_list})"}", 90]
    end

    def build_kernel_call(node, meth, args)
      case meth
      when :raise, :fail
        if args.size == 2 && args[0].type == :const
          return ["raise(#{ex(args[0])}.new(#{ex(args[1])}))", 90]
        end
        return ["raise(#{args_str(args)})", 90]
      when :Integer
        # String args take the strict Ruby parser from ruby.cr;
        # non-strings truncate like Ruby's Integer(x).
        if args.size == 1 && @inf.type(args[0]).include?(:string)
          ruby_compat!
          return ["#{SHARD_NS}.integer(#{ex(args[0])})", 100]
        end
        return ["#{ex(args[0])}.to_i", 90] if args.size == 1
      when :Float
        if args.size == 1 && @inf.type(args[0]).include?(:string)
          ruby_compat!
          return ["#{SHARD_NS}.float(#{ex(args[0])})", 100]
        end
      when :Rational
        if args.size >= 1 && args.size <= 2
          ruby_compat!
          return ["#{SHARD_NS}.rational(#{args_str(args)})", 100]
        end
      when :format, :sprintf
        if !args.empty?
          ruby_compat!
          call_args = format_call_args(args)
          return ["#{SHARD_NS}.#{meth}(#{call_args})", 100]
        end
      when :catch
        if args.size == 1
          ruby_compat!
          return ["#{SHARD_NS}.catch(#{ex(args[0])})", 90]
        end
      when :throw
        if args.size >= 1
          ruby_compat!
          return ["#{SHARD_NS}.throw(#{args_str(args)})", 90]
        end
      when :include, :extend
        # Crystal needs the type argument: include Comparable(T).
        if meth == :include && args.size == 1 && args[0].type == :const &&
           args[0].children[1] == :Comparable && !@class_stack.empty?
          return ["include Comparable(#{@class_stack.last})", 90]
        end
        return ["#{meth} #{args_str(args)}", 90]
      when :require, :require_relative
        # Project mode maps require nodes to rewritten Crystal paths;
        # single-file mode passes them through (macro syntax: no parens).
        if (mapped = @require_map[node])
          return ["require #{mapped.inspect}", 90]
        end
        # Ruby-only stdlib requires whose functionality arrives via ruby.cr
        # (const renaming) are dropped.
        if meth == :require && args.size == 1 && args[0].type == :str &&
           %w[date].include?(args[0].children[0])
          return ["", 90]
        end
        return ["#{meth} #{args_str(args)}", 90]
      when :proc, :lambda
        return ["#{meth}", 90]
      end
      if (at = @inf.alias_target(meth))
        return ["#{METHOD_RENAME.fetch(at, at)}#{args.empty? ? "" : "(#{emit_call_args(at, args)})"}", 90]
      end
      ["#{meth}#{args.empty? ? "" : "(#{emit_call_args(meth, args)})"}", 90]
    end

    # format("...", k: v) -- symbol-keyed hashes become Crystal named
    # arguments, which is what ruby.cr's format(**named) overload takes.
    def format_call_args(args)
      if args.size > 1 && args.last.type == :hash && symbol_keyed_hash?(args.last)
        pos = args[0...-1].map { |a| ex(a) }
        kw = args.last.children.map do |pair|
          "#{pair.children[0].children[0]}: #{ex(pair.children[1])}"
        end
        (pos + kw).join(", ")
      else
        args_str(args)
      end
    end

    def build_operator(recv, meth, arg)
      op = meth
      if meth == :"/"
        op = :"//" if int_typed?(recv, arg)
      end
      prec, right_assoc = BINARY[meth]
      left_s = ex(recv, prec)
      left_s = "#{left_s}.not_nil!" if nilable_operand?(recv, meth)
      right_s = ex(arg, right_assoc ? prec : prec + 1)
      if %i[< > <= >=].include?(meth) && !narrowed?(arg)
        t = @inf.type(arg)
        # Ruby crashes on nil comparison operands, so working code never
        # compares nil: .not_nil! is behaviorally identical.
        right_s = "#{right_s}.not_nil!" if t.include?(:nil) || t.include?(:unknown)
      end
      right_s = "#{right_s}.not_nil!" if @inf.nilable?(arg) && !narrowed?(arg) && %i[+ - * / %].include?(meth)
      # Two int literals whose Ruby result overflows Int32: promote.
      if %i[+ - *].include?(meth) && recv.type == :int && arg.type == :int
        lv = recv.children[0]
        rv = arg.children[0]
        product = meth == :* ? lv * rv : lv + rv * (meth == :- ? -1 : 1)
        left_s = "#{recv.children[0]}_i64" if product.abs > 2_147_483_647
      end
      ["#{left_s} #{op} #{right_s}", prec]
    end

    def build_csend(node)
      recv, meth, *args = *node
      name = METHOD_RENAME.fetch(meth, meth).to_s
      call = "#{ex(recv, 90)}.#{name}#{args.empty? ? "" : "(#{args_str(args)})"}"
      ["(#{ex(recv)}.nil? ? nil : #{call})", 10]
    end

    def build_block_expr(node)
      call, args_node, body = *node
      head = block_head(node)
      params = block_params_str(args_node)
      proc_literal = call.type == :send && call.children[0].nil? &&
                     %i[lambda proc].include?(call.children[1])
      # ->(x : T) { ... } declares parameters in the head; Proc(...).new
      # and call blocks declare them as |params| inside the braces.
      params = "" if proc_literal && call.children[1] == :lambda
      inner_node = body && body.type == :begin ? body.children.last : body
      if inner_node && inner_node.type != :begin && simple_value?(inner_node) && body.type == :begin && body.children.size == 1
        inner = ex(inner_node)
        result = "#{head} {#{params} #{inner} }"
      elsif inner_node && body.type != :begin && simple_value?(body)
        inner = ex(body)
        result = "#{head} {#{params} #{inner} }"
      else
        inner_lines = capture_body { stmts(body) }
        result = "#{head} {#{params}\n#{inner_lines}\n#{INDENT * @indent}}"
      end
      # Ruby's n.times.map { } is an eager Array; Crystal's is lazy.
      result += ".to_a" if times_map_call?(call)
      [result, 90]
    end

    def value_block_param_used?(body)
      find = lambda do |n|
        next false unless n.is_a?(Parser::AST::Node)
        next true if %i[lvar arg].include?(n.type) && n.children[0].to_s == @current_block_param
        n.children.any? { |c| find.call(c) }
      end
      find.call(body)
    end

    def times_map_call?(call)
      call.type == :send && call.children[1] == :map && call.children[0] &&
        call.children[0].type == :send && call.children[0].children[1] == :times &&
        call.children[0].children[0] && %i[int send begin].include?(call.children[0].children[0].type)
    end

    def capture_body
      outer_lines = @lines
      outer_indent = @indent
      @lines = []
      @indent = outer_indent + 1
      yield
      inner = @lines.join("\n")
      @lines = outer_lines
      @indent = outer_indent
      inner
    end

    # ---- block heads (procs, lambdas, calls with blocks) ----

    def block_head(node)
      call, args_node, body = *node
      # Ruby's map.with_index is Crystal's map_with_index.
      if call.type == :send && call.children[1] == :with_index &&
         call.children[0] && call.children[0].type == :send &&
         call.children[0].children[1] == :map
        return "#{ex(call.children[0].children[0], 90)}.map_with_index"
      end
      if call.type == :send && call.children[0].nil?
        meth = call.children[1]
        if meth == :lambda
          params = lambda_param_list(node, args_node)
          return "->(#{params})"
        end
        if meth == :proc
          pt = @inf.proc_info_map[node]
          types = pt ? pt.params.map { |u| union_type_name(u) }.compact : []
          ret = pt ? union_type_name(pt.ret) : nil
          if !types.empty? && types.size == args_node.children.size && ret
            return "Proc(#{types.join(", ")}, #{ret}).new"
          end
          raise UnsupportedError, "cannot infer proc parameter types (line #{line_of(node)})"
        end
      end
      ex(call)
    end

    def lambda_param_list(node, args_node)
      pt = @inf.proc_info_map[node]
      types = pt ? pt.params : []
      args_node.children.each_with_index.map do |a, i|
        t = types[i] ? union_type_name(types[i]) : nil
        t ? "#{a.children[0]} : #{t}" : a.children[0].to_s
      end.join(", ")
    end

    def block_params_str(args_node)
      names = args_node.children.map { |a| id(a.children[0]) }
      names.empty? ? "" : " |#{names.join(", ")}|"
    end

    # ---- def signature ----

    def def_signature(node)
      name, args_node, = *node
      params = def_params(node, args_node)
      params.empty? ? "def #{name}" : "def #{name}(#{params.join(", ")})"
    end

    def def_params(def_node, args_node)
      pos = []
      named = []
      kwrest = []

      args_node.children.each_with_index do |a, index|
        case a.type
        when :arg
          pos << init_typed_name(def_node, a, index)
        when :optarg
          pos << "#{id(a.children[0])} = #{ex(a.children[1])}"
        when :restarg
          pos << "*#{id(a.children[0])}"
        when :kwarg
          named << id(a.children[0])
        when :kwoptarg
          named << "#{id(a.children[0])} = #{ex(a.children[1])}"
        when :blockarg
          if value_block_def?(def_node)
            pos << "#{id(a.children[0])} = nil"
          else
            pos << "&#{id(a.children[0])}"
          end
        end
      end

      if def_node
        dissolved = @inf.kwargs_params(def_node)
        # Crystal forbids positional params after defaulted ones: emit
        # the required dissolved keys first (order within each group is
        # preserved; named calls bind by name).
        (dissolved.select { |_k, d| d.nil? } +
         dissolved.reject { |_k, d| d.nil? }).each do |key, default|
          kwrest << (default ? "#{key} = #{ex(default)}" : key.to_s)
        end
        if (exp = @inf.kwargs_expand(def_node))
          raise UnsupportedError, "#{exp[:refuse]} (line #{line_of(def_node)})" if exp[:refuse]
          # Expanded forwarding signature: the wrapper's named params are
          # the union of its targets' kwargs keys and the keys it reads.
          exp[:params].each do |key, default|
            named << (default ? "#{key} = #{ex(default)}" : key.to_s)
          end
        end
      end

      params = pos + kwrest
      unless named.empty?
        params << "*"
        params.concat(named)
      end
      params
    end

    # Annotate initialize parameters with their inferred type when the class
    # is instantiated with consistent literal arguments.
    def init_typed_name(def_node, arg_node, index)
      name = id(arg_node.children[0])
      return name unless def_node.type == :def
      return name unless def_node.children[0] == :initialize
      return name if @class_stack.empty?

      evidence = @inf.init_param_evidence(@class_stack.last, index)
      return name if evidence.nil? || evidence.empty?

      # Literals type as Int32, ruby.cr's Integer()/promotion as Int64:
      # accept both.
      t = (evidence - %i[int int64]).empty? ? "Int32 | Int64" : union_type_name(evidence)
      t ? "#{name} : #{t}" : name
    end

    # ---- helpers ----

    def emit_call_args(meth, args)
      # `f(x, &blk)` forwarding to a value-block method: positional.
      if @inf.value_block_method?(meth) && !args.empty? &&
         args.last.type == :block_pass &&
         args.last.children[0] && args.last.children[0].type != :sym
        return (args[0...-1].map { |a| ex(a) } + [ex(args.last.children[0])]).join(", ")
      end
      if !args.empty? && args.last.type == :hash && kwsplat_in_hash?(args.last)
        return emit_kwrest_forward_args(args)
      end
      if !args.empty? && args.last.type == :hash && symbol_keyed_hash?(args.last) &&
         @inf.kwargs_method?(meth)
        pos = args[0...-1].map { |a| ex(a) }
        kw = args.last.children.map do |pair|
          "#{pair.children[0].children[0]}: #{ex(pair.children[1])}"
        end
        (pos + kw).join(", ")
      else
        args_str(args)
      end
    end

    def kwsplat_in_hash?(node)
      node.type == :hash && node.children.any? { |c| c.type == :kwsplat }
    end

    # `T.m(**opts, extra: v)` in a classified forwarding def: the opts
    # splat becomes explicit named args (one per target key); the extra
    # literal pairs stay as named args (a pair key shadowing a target
    # key wins, mirroring Ruby's later-key-over-splat merge).
    def emit_kwrest_forward_args(args)
      hash_node = args.last
      pos = args[0...-1].map { |a| ex(a) }
      keys = @inf.kwrest_forward_keys(hash_node)
      if keys.nil?
        raise UnsupportedError, "cannot forward **splat: no known kwargs signature for this call (line #{line_of(hash_node)})"
      end
      extra = {}
      hash_node.children.each do |c|
        next unless c.type == :pair && c.children[0].type == :sym
        extra[c.children[0].children[0].to_s] = ex(c.children[1])
      end
      kw = keys.map { |k| extra.key?(k) ? "#{k}: #{extra[k]}" : "#{k}: #{k}" }
      extra.each { |k, v| kw << "#{k}: #{v}" unless keys.include?(k) }
      (pos + kw).join(", ")
    end

    def symbol_keyed_hash?(hash_node)
      hash_node.children.all? do |pair|
        pair.type == :pair && pair.children[0].type == :sym
      end
    end

    def args_str(args)
      args.map { |a| arg_str(a) }.join(", ")
    end

    def arg_str(a)
      if a.type == :block_pass
        inner = a.children[0]
        inner.type == :sym ? "&.#{inner.children[0]}" : "&#{ex(inner)}"
      elsif a.type == :send && a.children[1] == :[] &&
            a.children[0] && a.children[0].type == :lvar &&
            block_param_of_current_def?(a.children[0].children[0].to_s)
        # Ruby Proc#[] on the &block parameter -> .call
        "#{id(a.children[0].children[0])}.not_nil!.call(#{args_str(a.children[2..-1])})"
      else
        ex(a)
      end
    end

    def block_param_of_current_def?(name)
      @current_block_param == name
    end

    def nilsafe_recv_str(recv, meth)
      s = ex(recv, 90)
      if @inf.nilable?(recv) && !NIL_SAFE_METHODS.include?(meth) && !narrowed?(recv)
        "#{s}.not_nil!"
      else
        s
      end
    end

    def nilable_operand?(recv, meth)
      @inf.nilable?(recv) && NILABLE_OPERATORS.include?(meth) && !narrowed?(recv)
    end

    def narrowed?(recv)
      recv.type == :lvar && @narrowed.include?(recv.children[0].to_s)
    end

    def int_typed?(a, b)
      ints = Set.new(%i[int int64])
      (@inf.type(a) - ints.to_a).empty? && (@inf.type(b) - ints.to_a).empty?
    end

    def negation?(cond)
      cond.type == :send && cond.children[1] == :! && cond.children.size == 2
    end

    def unwrap_negation(cond)
      inner = cond.children[0]
      inner.type == :begin && inner.children.size == 1 ? inner.children[0] : inner
    end

    # Renders a condition, fixing Ruby truthiness for nilable expressions.
    # `v = x.is_a?(K); v ? A : B`: inline the re-test so Crystal narrows
    # the branches. When the branches never read x but index another
    # lvar (the same-kind-sequences idiom `string ? seq2[j, 1] :
    # seq2[j]` with `string = seq1.is_a?(String)`), retarget the check
    # at that lvar: the sequences are the same kind by construction,
    # and only the re-test on the read variable narrows it.
    def pred_cond_str(cond, t, f)
      return nil unless cond && cond.type == :lvar
      pred = @inf.cond_pred(cond)
      return nil unless pred
      subj, _meth, klass = pred.children
      return ex(pred, 11) unless subj && subj.type == :lvar
      sname = subj.children[0].to_s
      return ex(pred, 11) if references_names?(t, [sname]) || references_names?(f, [sname])
      retarget = [t, f].find do |b|
        b && b.type == :send && b.children[1] == :[] &&
          b.children[0] && b.children[0].type == :lvar
      end
      return ex(pred, 11) unless retarget
      recv = retarget.children[0]
      return ex(pred, 11) unless recv.children[0].to_s != sname
      "#{ex(recv, 11)}.is_a?(#{ex(klass, 90)})"
    end

    def cond_expr(cond, t = nil, f = nil)
      if cond.type == :lvasgn
        # Assignment in a condition (`if i = arr.index(x)`): the caller
        # hoists the assignment; the condition tests the variable.
        name = cond.children[0]
        t = @inf.type(cond)
        return "!#{name}.nil?" if t.include?(:nil) && !t.include?(:bool)
        return "#{name} == true" if t.include?(:nil) && t.include?(:bool)
        return name.to_s
      end
      # `v = x.is_a?(K); if v ...`: re-test x.is_a?(K) inline so
      # Crystal narrows the branches (the mirrored variable cannot).
      if cond.type == :lvar && (pcs = pred_cond_str(cond, t, f))
        return pcs
      end
      if cond.type == :and && cond.children[0] &&
         cond.children[0].type == :lvar && @inf.nilable?(cond.children[0])
        return ex(cond)
      end
      if negation?(cond)
        inner = unwrap_negation(cond)
        t = @inf.type(inner)
        if t.include?(:nil) && !t.include?(:bool)
          return t.include?(:bool) ? "#{ex(inner)} == true" : "#{ex(inner)}.nil?"
        end
        # `if !v` with `v = x.is_a?(K)`: inline the re-test so the else
        # branch narrows.
        if inner.type == :lvar && (pred = @inf.cond_pred(inner))
          return "!#{ex(pred, 11)}"
        end
        return ex(inner)
      end
      # `if block` on the value-block Proc param
      if cond.type == :lvar && @current_block_param == cond.children[0].to_s
        return "!#{id(cond.children[0])}.nil?"
      end
      t = @inf.type(cond)
      if cond.type == :lvar && t.include?(:nil) && !t.include?(:bool)
        return "!#{id(cond.children[0])}.nil?"
      end
      if t.include?(:nil) && !t.include?(:bool)
        return "!#{ex(cond)}.nil?"
      end
      if t.include?(:nil) && t.include?(:bool)
        return "#{ex(cond)} == true"
      end
      ex(cond)
    end

    # String#=~ / regexp-on-left =~: conditional position needs a
    # boolean (Ruby's index-or-nil is truthy exactly when the regexp
    # matched, 0 included); value position needs the index-or-nil
    # itself (MatchData#begin(0)).
    def build_regex_match(recv, re_node)
      t = recv ? @inf.type(recv) : []
      # Unknown-typed receivers are allowed: Ruby's =~ needs a String-like
      # receiver at runtime, and the emitted .match call fails loudly in
      # Crystal when it isn't one.
      unless t.include?(:string) || t.include?(:unknown)
        raise UnsupportedError, "=~ matching needs a String receiver (line #{line_of(re_node)})"
      end
      recv_s = ex(recv, 90)
      re_s = ex(re_node, 90)
      if @cond_depth > 0
        ["!#{recv_s}.match(#{re_s}).nil?", 90]
      else
        ["#{recv_s}.match(#{re_s}).try(&.begin(0))", 90]
      end
    end

    # Assignment in a condition: `if (x = f)` or `if (x = f) && rest` --
    # hoist `x = f` above the branch and hand back a rewritten condition
    # that tests the variable, so Crystal narrows it in `x && rest`.
    def hoist_condition_assignment(cond)
      return cond unless cond.is_a?(Parser::AST::Node)
      if %i[and or].include?(cond.type)
        l = cond.children[0]
        # Parenthesized assignment: (x = f) parses as begin(lvasgn).
        l = l.children[0] if l.type == :begin && l.children.size == 1
        if l.type == :lvasgn && l.children[1]
          hoist_condition_assignment(l)
          left = Parser::AST::Node.new(:lvar, [l.children[0]])
          return Parser::AST::Node.new(cond.type, [left, *cond.children[1..-1]])
        end
        # Assignment on the right: `a and (y = f)` runs f only when a is
        # truthy -- hoist as a ternary so the call stays conditional, and
        # narrow on the variable: `y = a ? f : nil; a && y`.
        r = cond.children[1]
        r = r.children[0] if r && r.type == :begin && r.children.size == 1
        if r && r.type == :lvasgn && r.children[1] && r.children[0]
          name, value = r.children
          line("#{id(name)} = #{ex(l, 11)} ? #{cond.type == :and ? ex(value, 10) : "nil"} : #{cond.type == :and ? "nil" : ex(value, 10)}")
          left = l
          if l.type == :lvasgn
            left = Parser::AST::Node.new(:lvar, [l.children[0]])
          elsif l.type == :begin && l.children.size == 1 && l.children[0].type == :lvasgn
            left = Parser::AST::Node.new(:lvar, [l.children[0].children[0]])
          end
          return Parser::AST::Node.new(cond.type, [left, Parser::AST::Node.new(:lvar, [name])])
        end
      end
      if cond.type == :lvasgn
        name, value = *cond
        line("#{id(name)} = #{value ? ex(value) : "nil"}")
      end
      cond
    end

    def simple_stmt?(node)
      %i[send csend lvasgn ivasgn return break next yield super zsuper].include?(node.type)
    end

    def simple_value?(node)
      %i[int float str dstr sym true false nil lvar ivar const array hash send csend block begin].include?(node.type)
    end

    # A branch value is compact (ternary) only if it holds no statement
    # nodes; `begin` counts as simple, but only when every child is.
    def simple_branch?(node)
      return false unless node
      node.type == :begin ? node.children.all? { |c| c.is_a?(Parser::AST::Node) && simple_value?(c) } : simple_value?(node)
    end

    def single_expr_stmt?(body)
      body && body.type != :begin && body.children.size <= 3 && simple_value?(body)
    end

    def single_expression(body)
      return nil unless body
      node = body.type == :begin && body.children.size == 1 ? body.children[0] : body
      return nil unless %i[str dstr begin].include?(node.type) || (node.type == :send && node.children[1] == :+ && node.children[2].nil?)
      node.type == :begin ? single_expression(node) : node
    end

    def inline_stmt(node)
      case node.type
      when :lvasgn then "#{node.children[0]} = #{ex(node.children[1])}"
      when :ivasgn then "#{node.children[0]} = #{ex(node.children[1])}"
      when :return
        node.children[0] ? "return #{ex(node.children[0])}" : "return"
      when :break then "break"
      when :next then "next"
      else
        ex(node)
      end
    end

    # Переменные, маршрутизированные в Ruby::V2::DynArray: гетерогенный
    # массив присваивается переменной, и этой переменной позже присваивается
    # []= — авто-расширение Ruby с nil невыразимо union'ом Crystal (в
    # Array(Int32 | String) нельзя запушить nil).
    def dyn_routed_assign?(name, value)
      return false unless value && value.type == :array
      @inf.oob_write_name?(name) && het_array_node?(value)
    end

    def dyn_routed_recv?(recv)
      return false unless recv && %i[lvar ivar].include?(recv.type)
      @inf.oob_write_name?(recv.children[0].to_s) && het_array_node?(recv)
    end

    # Чисто гетерогенный тип массива: единственный член ArrayT, не
    # рекурсивный.
    def het_array_node?(node)
      t = @inf.type(node)
      t.size == 1 && t[0].is_a?(Inference::ArrayT) &&
        @inf.hetero_array?(t[0]) && !@inf.recursive_array_elem(t[0])
    end

    def emit_dyn_assign(target, value)
      ruby_compat!
      if value.children.empty?
        line("#{target} = #{SHARD_NS}::DynArray.new")
      elsif value.children.all? { |c| dyn_compatible?(c) }
        line("#{target} = #{SHARD_NS}::DynArray.new(#{dyn_array_expr(value)})")
      else
        # Дети вне Dyn (объекты, Hash, неизвестные типы) — боксинг
        # через <<: аннотированный литерал `[obj] of Dyn` не компилируется
        # (obj — не член union Dyn).
        line("#{target} = #{SHARD_NS}::DynArray.new")
        value.children.each { |c| line("#{target} << #{ex(c, 41)}") }
      end
    end

    # Dyn-совместим: скаляры из union Dyn и вложенные массивы, дети
    # которых рекурсивно совместимы.
    def dyn_compatible?(node)
      case node.type
      when :array
        node.children.all? { |c| dyn_compatible?(c) }
      when :int, :float, :str, :dstr, :true, :false, :nil
        true
      else
        t = @inf.type(node)
        t.size == 1 && %i[int int64 float string bool nil char].include?(t[0])
      end
    end

    # Литерал DynArray: вложенные массивы аннотируются `of Ruby::V2::Dyn`
    # (Array инвариантен относительно членов union — голый литерал в него
    # не влезет); гетерогенные вложенные литералы становятся вложенными
    # DynArray.
    def dyn_array_expr(node)
      "[#{dyn_array_parts(node).join(", ")}] of #{SHARD_NS}::Dyn"
    end

    def dyn_array_parts(node)
      node.children.map do |c|
        if c.type == :array
          if c.children.empty?
            "[] of #{SHARD_NS}::Dyn"
          else
            at = @inf.type(c).find { |x| x.is_a?(Inference::ArrayT) }
            if at && @inf.hetero_array?(at)
              "#{SHARD_NS}::DynArray.new(#{dyn_array_expr(c)})"
            else
              dyn_array_expr(c)
            end
          end
        else
          ex(c)
        end
      end
    end

    def emit_array(node)
      if node.children.empty?
        at = @inf.arr_typed[node]
        if at && @inf.recursive_array_elem(at)
          # Recursive arrays grow through Ruby-style auto-extending
          # writes: the nil-filled gaps make the element nilable.
          return "[] of #{link_class_name(at)}?"
        end
        collapse = at && !@inf.arr_multi_pusher?(at) && !@inf.arr_exact_instance_push?(at)
        t = at ? container_type_name(at.elem - [:unknown], collapse_instances: collapse) : nil
        unless t
          # A literal that never receives an element stays empty for good:
          # `[] of Nil` compiles and is indistinguishable in Ruby usage
          # (size, empty?, each -- nothing to iterate).
          return "[] of Nil" if at && at.elem.empty?
          raise UnsupportedError, "cannot infer the element type of an empty array literal (line #{line_of(node)})"
        end
        return "[] of #{t}"
      end
      # Tuple-returning method: emit a positional-type tuple literal so
      # `a, b = m()` destructuring gives each target its own type.
      return "{#{node.children.map { |c| ex(c) }.join(", ")}}" if @inf.tuple_array?(node)
      # Гетерогенный литерал: если последующие << добавили в union новый
      # тип — аннотируем полным union'ом, иначе Crystal выведет тип из
      # элементов самого литерала и отклонит push нового типа
      # ("expected (Int32 | Nil), not String").
      at = @inf.type(node).find { |x| x.is_a?(Inference::ArrayT) }
      if at && !@inf.recursive_array_elem(at) && @inf.hetero_array?(at)
        child_types = node.children.flat_map { |c| @inf.type(c) }
        if (at.elem - [:unknown] - child_types).any?
          collapse = !@inf.arr_multi_pusher?(at) && !@inf.arr_exact_instance_push?(at)
          t = container_type_name(at.elem - [:unknown], collapse_instances: collapse)
          return "[#{node.children.map { |c| ex(c) }.join(", ")}] of #{t}" if t
        end
      end
      "[#{node.children.map { |c| ex(c) }.join(", ")}]"
    end

    # A recursive array (Ruby's nested-array linked structures) becomes
    # a generated box class: Crystal can only reference itself through
    # a named type. links[k] = [links[k-1], i, j] ->
    # CrystalizeLink.new(links[k-1], i, j); link[0]/[1]/[2] ->
    # .a0/.a1/.a2.
    def link_class_name(at)
      @link_classes[at] ||= begin
        idx = @link_classes.size + 1
        name = idx == 1 ? "CrystalizeLink" : "CrystalizeLink#{idx}"
        positions = @inf.recursive_array_elem(at)
        lines = ["class #{name}"]
        positions.each_with_index do |pt, i|
          t = pt.any? { |x| x.is_a?(Inference::ArrayT) } ? "#{name}?" : (container_type_name(pt - [:unknown, :nil]) || "Nil")
          lines << "  property a#{i} : #{t}"
        end
        params = positions.each_with_index.map do |pt, i|
          t = pt.any? { |x| x.is_a?(Inference::ArrayT) } ? "#{name}?" : (container_type_name(pt - [:unknown, :nil]) || "Nil")
          "@a#{i} : #{t}"
        end.join(", ")
        lines << "  def initialize(#{params})"
        lines << "  end"
        lines << "end"
        @link_class_defs << lines.join("\n")
        name
      end
    end

    def emit_hash(node)
      if node.children.any? { |c| c.type == :kwsplat }
        raise UnsupportedError, "**splat inside a hash literal has no Crystal equivalent here (line #{line_of(node)})"
      end
      if node.children.empty?
        if (ht = @inf.hash_empty[node])
          keys = ht.key_types - [:unknown]
          key_t = union_type_name(keys.empty? ? [:symbol] : keys)
          vals = union(ht.values, [:nil]) - [:unknown]
          val_t = container_type_name(vals) || "Nil"
          return "{} of #{key_t} => #{val_t}"
        end
        raise UnsupportedError, "cannot infer the types of an empty hash literal (line #{line_of(node)})"
      end
      pairs = node.children.map do |pair|
        k, v = *pair.children
        "#{ex(k)} => #{ex(v)}"
      end
      "{#{pairs.join(", ")}}"
    end

    def emit_dstr(node)
      parts = node.children.map do |c|
        if c.type == :str
          escape_dstr_part(c.children[0])
        elsif c.type == :begin && c.children.size == 1
          "\#{#{ex(c.children[0])}}"
        else
          "\#{#{ex(c)}}"
        end
      end
      "\"#{parts.join}\""
    end

    def escape_dstr_part(s)
      s.to_s.gsub(/[\\"]/) { |m| "\\#{m}" }
    end

    def emit_regexp(node)
      # Regexp children: str parts, (begin) interpolation parts, and a
      # trailing (regopt) with flags. The Ruby-only "o" flag is dropped.
      parts = node.children[0...-1].map do |c|
        if c.type == :str
          c.children[0]
        elsif c.type == :begin && c.children.size == 1
          "\#{#{ex(c.children[0])}}"
        else
          "\#{#{ex(c)}}"
        end
      end
      regopt = node.children.last
      flags = regopt && regopt.type == :regopt ? regopt.children.map(&:to_s).join : ""
      flags = flags.delete("o")
      "/#{parts.join}/#{flags}"
    end

    def regexp_has_groups?(regexp_node)
      regexp_node.children[0...-1].any? do |c|
        c.type == :str && c.children[0].include?("(")
      end
    end

    def char_literal(ch)
      return "'\\''" if ch == "'"
      return "'\\\\'" if ch == "\\"
      "'" + ch + "'"
    end

    def emit_defined(node)
      "\#{(defined?...)" # not really reachable for supported programs
    end

    def const_str(node)
      case node.type
      when :const
        base, name = *node
        renamed = CONST_RENAME.fetch(name.to_s, name.to_s)
        ruby_compat! if renamed.start_with?("#{SHARD_NS}::")
        base ? "#{const_prefix(base)}#{renamed}" : renamed
      when :cbase
        "::"
      else
        const_str(node.children[0]) + "::" + node.children[1].to_s
      end
    end

    def const_prefix(base)
      case base.type
      when :cbase then "::"
      when :const then "#{const_str(base)}::"
      else "#{const_str(base)}::"
      end
    end

    def const_path(node)
      return "" unless node
      case node.type
      when :const
        base = node.children[0]
        base ? "#{const_path(base)}::#{node.children[1]}" : node.children[1].to_s
      when :cbase
        ""
      else
        const_path(node.children[0])
      end
    end

    def const_base_name(node)
      case node.type
      when :const then node.children[1].to_s
      when :cbase then ""
      else const_base_name(node.children[0])
      end
    end

    # seen (by identity) guards against self-referential element unions:
    # recursive arrays go through generated link classes, not through
    # an infinitely nested Array(...) type.
    def union_type_name(union, seen = {}.compare_by_identity)
      names = Array(union).map do |t|
        if t.is_a?(Symbol)
          TYPE_NAMES[t]
        elsif t.is_a?(Inference::ArrayT)
          next nil if seen[t]
          seen[t] = true
          "Array(#{union_type_name(t.elem, seen)})"
        elsif t.is_a?(Inference::HashT)
          next nil if seen[t]
          seen[t] = true
          "Hash(#{union_type_name(t.key_types, seen)}, #{union_type_name(union(t.values, t.default), seen)})"
        elsif t.is_a?(Inference::InstanceT)
          t.path
        else
          nil
        end
      end.compact.uniq
      names.empty? ? nil : names.join(" | ")
    end

    def union(a, b)
      Array(a) | Array(b)
    end

    # Int containers: plain Int arrays type as Int32 (Crystal literal
    # widening keeps writes working); arrays holding Int64 literals
    # (and mixed unions) type as Int64. String containers include Char:
    # Ruby's String#[i] produces 1-char Strings, Crystal's Char.
    # collapse_instances: instance-unions with subclass pairs fold to
    # the most derived class -- legitimate only when no other class
    # pushes into the container (a subclass sharing the ivar really
    # produces the union).
    def container_type_name(union, collapse_instances: true)
      return "Int32" if union == [:int]
      return "Int64" if union == [:int64] || union == [:int, :int64]
      return "String | Char" if union == [:string]
      inst = union.select { |t| t.is_a?(Inference::InstanceT) }
      if collapse_instances && inst.size > 1
        collapsed = collapse_instance_types(inst)
        union = collapsed + (union - inst) if collapsed.size < inst.size
        return union_type_name(union) unless union.any? { |t| t == :unknown || t == :nil }
      end
      # Crystal cannot use uninstantiated generics in unions: Array(T)
      # members fall back to the instance-or-string union.
      if union.any? { |t| t.is_a?(Inference::InstanceT) } &&
         union.any? { |t| t.is_a?(Symbol) && t != :unknown && t != :nil }
        inst2 = union.select { |t| t.is_a?(Inference::InstanceT) }
                     .map(&:path).uniq
        return inst2.join(" | ")
      end
      union_type_name(union)
    end

    # Drop superclass InstanceTs when a derived class is also present.
    def collapse_instance_types(insts)
      insts.reject do |a|
        aterm = a.path.split("::").last
        insts.any? do |b|
          next false if b.equal?(a)
          superclass_of?(b.path.split("::").last, aterm)
        end
      end
    end

    def superclass_of?(sub_term, super_term)
      s = @inf.class_super[sub_term]
      while s
        return true if s == super_term
        s = @inf.class_super[s]
      end
      false
    end

    def line_of(node)
      node.loc && node.loc.line ? node.loc.line : "?"
    end
  end
end

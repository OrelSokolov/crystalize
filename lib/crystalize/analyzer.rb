# frozen_string_literal: true

module Crystalize
  # Detects Ruby constructs that have no Crystal equivalent and reports
  # them with line numbers. The converter refuses to run when any are found.
  class Analyzer
    BUILTIN_CLASSES = %w[
      String Array Hash Integer Float Symbol NilClass TrueClass FalseClass
      Object BasicObject Comparable Enumerable Kernel Proc Range Regexp
      Exception Math Struct Time File IO Dir Thread Mutex Method
      UnboundMethod Binding Random Set
    ].freeze

    UNSUPPORTED_CALLS = %i[
      define_method eval instance_eval class_eval
      module_eval instance_variables remove_method undef_method remove_const
    ].freeze

    UNSUPPORTED_DEFS = %i[method_missing respond_to_missing?].freeze

    attr_reader :issues

    def initialize(ast)
      @issues = []
      @seen_classes = {}
      scan(ast)
    end

    private

    def scan(node)
      return unless node.is_a?(Parser::AST::Node)

      case node.type
      when :class
        name = const_path(node.children[0])
        if BUILTIN_CLASSES.include?(name) || @seen_classes[name]
          issue(node, "monkey patching: class #{name} is reopened (open classes are impossible in Crystal)")
        end
        @seen_classes[name] = true
      when :def
        method = node.children[0].to_s
        if UNSUPPORTED_DEFS.include?(method.to_sym)
          issue(node, "def #{method} relies on runtime metaprogramming, which Crystal does not have")
        end
      # kwsplat (**expr) is not rejected here anymore: inference
      # classifies **opts forwarding sites (expanded signatures), and
      # the emitter refuses the ones it cannot resolve.
      when :gvar
        # Globals with Crystal equivalents (IO streams, $0) map;
        # $LOAD_PATH statements are dropped by the emitter. Everything
        # else refuses.
        name = node.children[0].to_s
        unless %w[$stdout $stdin $stderr $LOAD_PATH $0].include?(name)
          issue(node, "global variable #{name} has no Crystal equivalent")
        end
      when :nth_ref, :back_ref
        # Match references ($1, $`, $&, $~) have no Crystal global: they
        # denote pieces of the last match and need that MatchData in
        # scope, which a straight rewrite cannot provide.
        name = node.type == :nth_ref ? "$#{node.children[0]}" : node.children[0].to_s
        issue(node, "match reference #{name} has no Crystal equivalent (capture/pre-match globals require MatchData restructuring)")
      when :dstr, :regexp
        # "x#{y unless cond}" interpolates nil when the branch is not
        # taken; Crystal has no nil interpolation.
        node.children.each do |c|
          next unless c.is_a?(Parser::AST::Node)
          inner = c.type == :begin && c.children.size == 1 ? c.children[0] : c
          next unless inner.is_a?(Parser::AST::Node)
          if inner.type == :if && (inner.children[1].nil? || inner.children[2].nil?)
            issue(c, "interpolation with a modifier if/unless (a missing branch interpolates nil, which Crystal rejects)")
          end
        end
      when :send
        method = node.children[1]
        recv = node.children[0]
        args = node.children[2..-1] || []
        if %i[send public_send].include?(method)
          # A literal method name converts to a direct call
          # (obj.send(:foo) -> obj.foo); dynamic dispatch does not.
          unless static_name?(args[0])
            issue(node, "call to ##{method} with a dynamic name (runtime dispatch is not available in Crystal)")
          end
        elsif %i[instance_variable_get instance_variable_set].include?(method)
          # Only static ivar access on self converts (@x); obj.@x is
          # not Crystal syntax, so anything else refuses.
          unless recv.nil? && static_ivar?(args[0])
            issue(node, "call to ##{method} (reflection is not available in Crystal; only static access on self converts)")
          end
        elsif UNSUPPORTED_CALLS.include?(method)
          issue(node, "call to ##{method} (runtime dispatch/reflection is not available in Crystal)")
        end
        if method == :new && node.children[0] &&
           node.children[0].type == :const && node.children[0].children[1] == :Struct &&
           node.children[0].children[0].nil? && node.children[2..-1].any? { |a| a.nil? || a.type != :sym }
          issue(node, "Struct.new with non-symbol members (only member lists convert to Ruby.struct_def)")
        end
      when :block
        call = node.children[0]
        if call.type == :send && call.children[1] == :new &&
           const_path_or_nil(call.children[0]) == "Class"
          issue(node, "Class.new with a body (dynamic class definition is not available in Crystal)")
        end
        if call.type == :send && call.children[1] == :new &&
           const_path_or_nil(call.children[0]) == "Struct"
          issue(node, "Struct.new with a block (define the struct methods explicitly after Ruby.struct_def)")
        end
        if call.type == :send && call.children[0].nil? &&
           %i[let subject before after around let! its described_class].include?(call.children[1])
          issue(node, "RSpec #{call.children[1]} has no equivalent in Crystal's spec framework")
        end
      end

      node.children.each { |child| scan(child) }
    end

    # A statically known name: :sym, "str", or an uninterpolated :"..."/"...".
    def static_name?(arg)
      return false unless arg.is_a?(Parser::AST::Node)
      return true if %i[sym str].include?(arg.type)
      %i[dsym dstr].include?(arg.type) && arg.children.all? { |c| c.type == :str }
    end

    def static_ivar?(arg)
      return false unless static_name?(arg)
      literal_string(arg).match?(/\A@[a-zA-Z_][a-zA-Z0-9_]*\z/)
    end

    def literal_string(arg)
      return arg.children[0].to_s if %i[sym str].include?(arg.type)
      arg.children.map { |c| c.children[0] }.join
    end

    def issue(node, message)
      line = node.loc && node.loc.line ? node.loc.line : "?"
      @issues << "line #{line}: #{message}"
    end

    def const_path_or_nil(node)
      const_path(node)
    rescue StandardError
      nil
    end

    def const_path(node)
      return "" unless node
      case node.type
      when :const
        base = node.children[0]
        name = node.children[1].to_s
        base ? "#{const_path(base)}::#{name}" : name
      when :cbase
        ""
      else
        raise ArgumentError, "not a const"
      end
    end
  end
end

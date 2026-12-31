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
      send public_send define_method eval instance_eval class_eval
      module_eval instance_variables instance_variable_get
      instance_variable_set remove_method undef_method remove_const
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
      when :send
        method = node.children[1]
        if UNSUPPORTED_CALLS.include?(method)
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

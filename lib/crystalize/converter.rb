# frozen_string_literal: true

module Crystalize
  # Raised when the input cannot be converted: unsupported constructs were
  # detected, or a required type/parameter could not be inferred.
  class UnsupportedError < StandardError
    attr_reader :issues

    def initialize(issues)
      issues = [issues.to_s] unless issues.is_a?(Array)
      @issues = issues
      super(issues.join("\n"))
    end
  end

  class Converter
    # Converts Ruby source to Crystal source.
    def self.convert(source, filename: nil)
      ast = Parser::CurrentRuby.parse(source)

      issues = Analyzer.new(ast).issues
      raise UnsupportedError, issues unless issues.empty?

      inference = Inference.new(ast)
      emitter = Emitter.new(inference)
      crystal = emitter.emit(ast)

      header = filename ? "# Crystalized from #{File.basename(filename)} by crystalize #{VERSION}\n" : ""
      req = emitter.needs_ruby? ? %(require "ruby"\n) : ""
      header + req + crystal
    end
  end
end

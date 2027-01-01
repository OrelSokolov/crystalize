# frozen_string_literal: true

require "pathname"

module Crystalize
  # Converts a whole Ruby project directory to Crystal: walks the tree,
  # parses every file, refuses files with unsupported constructs, rewrites
  # require/require_relative into Crystal's file-relative require syntax,
  # and runs ONE shared type inference over all files -- call sites in a
  # driver file refine parameter types inside the library files.
  class ProjectConverter
    Stats = Struct.new(:written, :refused, :issues) do
      def success?
        refused.empty?
      end
    end

    def self.convert_project(input_dir, output_dir)
      new(input_dir, output_dir).convert
    end

    # Dry run: parses, analyzes and emits every file but writes nothing.
    # Returns the same Stats: written lists convertible files, refused
    # the ones with unsupported constructs.
    def self.dry_run(input_dir)
      new(input_dir, nil).convert
    end

    def initialize(input_dir, output_dir)
      @input = File.expand_path(input_dir)
      @output = output_dir && File.expand_path(output_dir)
      @stats = Stats.new([], [], [])
    end

    def convert
      unless File.directory?(@input)
        raise ArgumentError, "not a directory: #{@input}"
      end

      rb_files = Dir[File.join(@input, "**", "*.rb")].sort
      raise ArgumentError, "no .rb files under #{@input}" if rb_files.empty?

      # Parse + analyze each file; refusals are reported but do not stop
      # the rest of the project from converting.
      parsed = {}
      rb_files.each do |path|
        rel = path[(@input.length + 1)..-1]
        source = File.read(path)
        begin
          ast = Parser::CurrentRuby.parse(source)
        rescue Parser::SyntaxError => e
          # A file the parser cannot read refuses on its own; the rest
          # of the project keeps converting.
          @stats.refused << rel
          @stats.issues << "#{rel}: syntax error: #{e.message.lines.first&.strip}"
          next
        end
        issues = Analyzer.new(ast).issues
        if issues.any?
          @stats.refused << rel
          @stats.issues.concat(issues.map { |i| "#{rel}:#{i}" })
        else
          parsed[rel] = ast
        end
      end

      require_map = build_require_map(parsed)
      inference = Inference.new(parsed.values)

      parsed.each do |rel, ast|
        emitter = Emitter.new(inference, require_map: require_map)
        begin
          crystal = emitter.emit(ast)
        rescue UnsupportedError => e
          @stats.refused << rel
          @stats.issues.concat(e.issues.map { |i| "#{rel}:#{i}" })
          next
        rescue StandardError => e
          # An emitter bug must not kill the whole run: refuse this file
          # with a diagnostic instead of crashing.
          @stats.refused << rel
          @stats.issues << "#{rel}: internal error: #{e.class}: #{e.message}"
          next
        end
        @stats.written << rel
        next unless @output # dry run: emit succeeded, nothing to write

        out_path = File.join(@output, rel.sub(/\.rb\z/, ".cr"))
        FileUtils.mkdir_p(File.dirname(out_path))
        header = "# Crystalized from #{rel} by crystalize #{VERSION}\n"
        req = emitter.needs_ruby? ? %(require "ruby"\n) : ""
        File.write(out_path, header + req + crystal)
      end

      return @stats unless @output

      # The output is a runnable Crystal project: shard.yml wires the
      # ruby.cr compat dependency (shards install && crystal run app.cr).
      write_shard_yml

      @stats
    end

    def write_shard_yml
      name = File.basename(@input).downcase.gsub(/[^a-z0-9_-]/, "_")
      name = "crystalized" if name.empty?
      File.write(File.join(@output, "shard.yml"), <<~YAML)
        name: #{name}
        version: 0.1.0
        crystal: ">= 1.21.0"
        dependencies:
          ruby_cr:
            github: OrelSokolov/ruby.cr
      YAML
    end

    private

    # require-node => Crystal require string
    def build_require_map(parsed)
      map = {}.compare_by_identity
      parsed.each do |rel, ast|
        from_dir = File.dirname(rel)
        collect_requires(ast) do |node, meth, arg|
          next unless arg && arg.type == :str && arg.children[0].is_a?(String)
          feature = arg.children[0]
          target = resolve_feature(feature, meth, from_dir, parsed)
          if target
            map[node] = crystal_require(from_dir, target.sub(/\.rb\z/, ""))
          end
          # unresolved require: external (stdlib/gem) -- passed through
          # untouched; Crystal will tell if it does not have it.
        end
      end
      map
    end

    def collect_requires(node)
      return unless node.is_a?(Parser::AST::Node)
      if node.type == :send
        recv, meth, *args = node.children
        if recv.nil? && %i[require require_relative].include?(meth) && args.size == 1
          yield(node, meth, args[0])
        end
      end
      node.children.each { |c| collect_requires(c) { |*a| yield(*a) } }
    end

    # Resolves a required feature to a project file (relative path).
    # require_relative resolves against the requiring file's directory;
    # require resolves against the project root, then falls back to a
    # suffix match anywhere in the tree (gem layouts keep code under
    # lib/ with lib/ on $LOAD_PATH).
    def resolve_feature(feature, meth, from_dir, parsed)
      base = meth == :require_relative ? File.join(from_dir, feature) : feature
      target = clean_path(base)
      candidates = [target, "#{target}.rb", File.join(target, "index.rb")]
      direct = candidates.find { |c| parsed.key?(c) }
      return direct if direct

      suffix = "#{target}.rb"
      parsed.keys.select { |k| k == suffix || k.end_with?("/#{suffix}") }
             .min_by { |k| k.length }
    end

    def clean_path(path)
      out = []
      path.split("/").each do |part|
        next if part == "." || part.empty?
        part == ".." ? (out.pop unless out.empty?) : (out << part)
      end
      out.join("/")
    end

    # Crystal requires are relative to the requiring file: "./text/x",
    # "../app". No extension.
    def crystal_require(from_dir, target_no_ext)
      from = Pathname.new(from_dir.empty? ? "." : from_dir)
      to = Pathname.new(target_no_ext)
      rel = to.relative_path_from(from).to_s
      rel.start_with?(".", "/") ? rel : "./#{rel}"
    end
  end
end

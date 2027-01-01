# frozen_string_literal: true

module Crystalize
  class CLI
    USAGE = "Usage: crystalize file.rb file.cr".freeze

    def self.run(argv)
      new.run(argv)
    end

    def run(argv)
      if argv.empty? || argv.first == "-h" || argv.first == "--help"
        puts "Usage: crystalize file.rb file.cr"
        puts "       crystalize project_dir/ output_dir/"
        puts "       crystalize --is-convertible file.rb | project_dir/   (dry run)"
        return 0
      end

      dry_run = argv.delete("--is-convertible")
      if dry_run
        unless argv.size == 1
          STDERR.puts "Usage: crystalize --is-convertible file.rb   |   crystalize --is-convertible project_dir/"
          return 2
        end
        return check_convertible(argv.first)
      end

      unless argv.size == 2
        STDERR.puts "Usage: crystalize file.rb file.cr   |   crystalize project_dir/ output_dir/"
        return 2
      end

      input, output = argv

      if File.directory?(input)
        return convert_project(input, output)
      end
      if File.directory?(output)
        STDERR.puts "crystalize: output must be a file path when input is a file"
        return 2
      end

      begin
        source = File.read(input)
      rescue Errno::ENOENT
        STDERR.puts "crystalize: no such file: #{input}"
        return 2
      end

      begin
        crystal = Converter.convert(source, filename: input)
      rescue UnsupportedError => e
        e.issues.each { |issue| STDERR.puts "#{input}:#{issue}" }
        STDERR.puts "#{input}: #{e.issues.size} unsupported construct(s); refusing to emit broken Crystal"
        return 1
      rescue Parser::SyntaxError => e
        STDERR.puts "#{input}: syntax error: #{e.message}"
        return 1
      end

      File.write(output, crystal)
      0
    end

    private

    def convert_project(input, output)
      stats = ProjectConverter.convert_project(input, output)
      stats.issues.each { |issue| STDERR.puts "#{input}/#{issue}" }
      unless stats.refused.empty?
        STDERR.puts "crystalize: refused #{stats.refused.size} file(s): #{stats.refused.join(", ")}"
      end
      puts "crystalize: wrote #{stats.written.size} file(s) and shard.yml to #{output}"
      puts "crystalize: run with: (cd #{output} && shards install && crystal run <entry>.cr)"
      stats.success? ? 0 : 1
    rescue ArgumentError, Parser::SyntaxError => e
      STDERR.puts "crystalize: #{e.message}"
      2
    end

    # --is-convertible: dry run. Single file: does it convert? Project:
    # tree report of every file, green = convertible, red = refused.
    def check_convertible(input)
      return check_project_convertible(input) if File.directory?(input)

      unless File.file?(input)
        STDERR.puts "crystalize: no such file: #{input}"
        return 2
      end

      source = File.read(input)
      Converter.convert(source, filename: input)
      puts green("#{input}: convertible")
      0
    rescue UnsupportedError => e
      e.issues.each { |issue| puts red("#{input}:#{issue}") }
      puts red("#{input}: NOT convertible (#{e.issues.size} unsupported construct(s))")
      1
    rescue Parser::SyntaxError => e
      puts red("#{input}: syntax error: #{e.message}")
      1
    rescue ArgumentError => e
      STDERR.puts "crystalize: #{e.message}"
      2
    rescue StandardError => e
      puts red("#{input}: internal error: #{e.class}: #{e.message}")
      1
    end

    def check_project_convertible(input)
      stats = ProjectConverter.dry_run(input)
      puts tree_report(input, stats)
      puts
      total = stats.written.size + stats.refused.size
      if stats.success?
        puts green("crystalize: all #{total} file(s) are convertible")
      else
        puts red("crystalize: #{stats.refused.size} of #{total} file(s) are NOT convertible")
      end
      stats.success? ? 0 : 1
    rescue ArgumentError => e
      STDERR.puts "crystalize: #{e.message}"
      2
    end

    # Tree of the project directory. .rb files are marked: green check =
    # convertible, red cross = refused (diagnostics listed under the file).
    def tree_report(root, stats)
      lines = ["#{File.basename(root)}/"]
      render_tree(root, "", stats, lines, root)
      lines.join("\n")
    end

    def render_tree(dir, prefix, stats, lines, root)
      entries = Dir.children(dir).sort_by { |e| [File.directory?(File.join(dir, e)) ? 0 : 1, e] }
      entries.each_with_index do |name, i|
        last = i == entries.size - 1
        branch = last ? "└── " : "├── "
        path = File.join(dir, name)
        if File.directory?(path)
          lines << plain("#{prefix}#{branch}#{name}/")
          render_tree(path, prefix + (last ? "    " : "│   "), stats, lines, root)
        elsif name.end_with?(".rb")
          rel = path[(root.length + 1)..-1]
          if stats.refused.include?(rel)
            lines << red("#{prefix}#{branch}#{name}  ✗")
            diag = /\A#{Regexp.escape(rel)}:/
            stats.issues.grep(diag).each do |issue|
              lines << plain("#{prefix}#{last ? "    " : "│   "}#{issue.sub(diag, "")}")
            end
          else
            lines << green("#{prefix}#{branch}#{name}  ✓")
          end
        else
          lines << plain("#{prefix}#{branch}#{name}")
        end
      end
    end

    def colorize(text, code)
      return text unless color?
      "#{code}#{text}\e[0m"
    end

    def green(text)
      colorize(text, "\e[32m")
    end

    def red(text)
      colorize(text, "\e[31m")
    end

    def plain(text)
      text
    end

    def color?
      $stdout.tty? && !ENV.key?("NO_COLOR")
    end
  end
end
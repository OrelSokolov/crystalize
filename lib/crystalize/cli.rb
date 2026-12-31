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
        return 0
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
  end
end

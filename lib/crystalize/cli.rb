# frozen_string_literal: true

module Crystalize
  class CLI
    USAGE = "Usage: crystalize file.rb file.cr".freeze

    def self.run(argv)
      new.run(argv)
    end

    def run(argv)
      if argv.empty? || argv.first == "-h" || argv.first == "--help"
        puts USAGE
        return 0
      end
      unless argv.size == 2
        STDERR.puts USAGE
        return 2
      end

      input, output = argv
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
  end
end

# 16 -- Dynamic Ruby (level 5): the hard wall.
#
# These features have no Crystal equivalent (compiled, statically
# typed, closed at compile time):
#   - open classes / monkey patching,
#   - define_method / Class.new,
#   - method_missing / respond_to_missing?,
#   - send / public_send (dispatch by symbol at runtime),
#   - eval / instance_eval / instance_variables.
# The converter must detect every one of these and report them loudly;
# only then can it attempt pattern-based rewrites (a reader/writer
# method_missing pair into real methods, dispatch tables, macros).

class String
  def shoutify
    "#{upcase}!!!"
  end
end

puts "hello".shoutify    # monkey patching: impossible in Crystal.

class Config
  def initialize
    @data = {}
  end

  def method_missing(name, *args)
    key = name.to_s

    if key.end_with?("=")
      @data[key.chomp("=")] = args.first
    else
      @data.fetch(key, "<unset>")
    end
  end

  def respond_to_missing?(_name, _include_private = false)
    true
  end
end

config = Config.new
config.theme = "dark"    # writer via method_missing.
config.mode = "strict"
puts config.theme        # reader via method_missing.
puts config.version      # "<unset>".

puts "dynamic".send(:upcase)          # runtime dispatch by symbol.
puts "dynamic".public_send(:reverse)

builder = Class.new do
  define_method(:generated) { "built at runtime" }
end
puts builder.new.generated

puts config.instance_variables.inspect   # reflection: macro territory.

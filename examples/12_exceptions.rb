# 12 -- Exceptions (level 3)
#
# begin/rescue/else/ensure/raise and method-level rescue exist in
# Crystal. Mapping notes:
#   - the StandardError hierarchy largely matches,
#   - Kernel#Integer(text) -> text.to_i in Crystal,
#   - raise Class, "msg" -> raise Class.new("msg") in Crystal.

class ValidationError < StandardError
  def initialize(field)
    @field = field
    super("invalid field: #{field}")
  end

  attr_reader :field
end

def validate_age(age)
  raise ValidationError.new("age") unless age > 0
  "ok"
end

begin
  puts validate_age(-1)
rescue ValidationError => e
  puts "caught: #{e.message} (#{e.field})"
rescue StandardError => e
  puts "unexpected: #{e.class}: #{e.message}"
ensure
  puts "validation finished"
end

def parse_int(text)
  Integer(text)
rescue ArgumentError
  0
end

puts parse_int("42")
puts parse_int("nope")

begin
  raise "boom"
rescue RuntimeError => e
  puts "runtime: #{e.message}"
end

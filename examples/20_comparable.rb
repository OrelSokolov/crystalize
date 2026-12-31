# 20 -- Comparable, class methods (level 3)
#
# Mappings:
# - `include Comparable` needs its type argument in Crystal:
#   include Comparable(Temperature),
# - integer division inside class methods needs parameter types
#   inferred from call sites,
# - `new(...)` inside a class method resolves to the class in both.

class Temperature
  include Comparable
  attr_reader :degrees

  def initialize(degrees)
    @degrees = degrees
  end

  def <=>(other)
    degrees <=> other.degrees
  end

  def to_s
    "#{degrees}C"
  end

  def self.from_fahrenheit(f)
    new((f - 32) * 5 / 9)
  end

  def self.from_string(text)
    new(Integer(text))
  end
end

t1 = Temperature.new(36)
t2 = Temperature.new(37)

puts t1 < t2
puts t1 == t1
puts t1.to_s
puts t2.to_s
puts Temperature.from_fahrenheit(100).to_s
puts Temperature.from_string("50").to_s
puts [t1, t2].max.to_s

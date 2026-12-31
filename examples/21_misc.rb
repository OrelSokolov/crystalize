# 21 -- Odds and ends (level 3)
#
# Heredocs, loop modifiers, subjectless case, Integer helpers and
# String#% all convert. Semantic fixes the converter applies:
# - Float#floor/ceil/round return Integer in Ruby but Float in Crystal,
# - between?(a, b) becomes paired comparisons,
# - subjectless `case` becomes an if/elsif chain,
# - each_with_object's memo parameter is typed from its argument.

s = <<~TEXT
  Hello,
  world
TEXT
puts s

x = 0
x += 1 while x < 5
puts x

y = 10
y -= 1 until y == 7
puts y

n = 42
puts n.abs
puts n.between?(40, 50)
puts n.clamp(10, 20)
puts n.to_s(16)
puts n.gcd(56)
puts n.divmod(5).inspect
puts 10.0.floor
puts 10.7.ceil
puts 3.5.round
puts "%d items" % 5
puts "%s-%s" % ["a", "b"]

r = [1, 2, 3].each_with_object([]) { |i, acc| acc << i * 2 }
puts r.inspect

case
when n > 100
  puts "big"
when n > 10
  puts "medium"
else
  puts "small"
end

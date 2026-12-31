# 03 -- Conditionals (level 1)
#
# if/elsif/else, unless, ternary and ?-predicates convert directly.
# Watch out: Ruby treats any non-nil/false value as truthy, Crystal
# requires a real Bool. This file keeps every condition boolean.

n = 15

if n > 10
  puts "big"
elsif n > 5
  puts "medium"
else
  puts "small"
end

unless n < 10
  puts "not small"
end

puts n.even? ? "even" : "odd"
puts n.zero? ? "zero" : "nonzero"

in_range = n > 10 && n < 20
puts in_range ? "in range" : "out of range"

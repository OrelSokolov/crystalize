# 07 -- Arrays (level 2)
#
# Single-type arrays convert 1:1. Problems start with:
# - empty literals: Crystal needs `[] of Int32`,
# - mixed types: Crystal makes a union (Int32 | String),
# - `map(&:sym)` block shorthand: Crystal spells it `map &.sym`.

nums = [1, 2, 3]
nums << 4
nums.push(5)

puts nums.size
puts nums[0]
puts nums[-1]
puts nums.first
puts nums.last
puts nums.inspect

puts nums.map { |n| n * 2 }.inspect
puts nums.select { |n| n.even? }.inspect
puts nums.reject { |n| n < 3 }.inspect
puts nums.reduce(0) { |sum, n| sum + n }
puts nums.sum
puts nums.max
puts nums.sort.reverse.inspect

# Mixed types -> Crystal union (Int32 | String): usually compiles fine.
mixed = [1, "two", 3]
puts mixed.inspect

# Empty literal -> Crystal cannot infer the type: needs `[] of Int32`.
empty = []
empty << 1
puts empty.inspect

words = %w[alpha beta gamma]
puts words.map(&:upcase).inspect

# 19 -- More Hash API (level 3)
#
# Renames: key? -> has_key?, member?/include? -> includes?.
# Hash#to_a returns tuples in Crystal; inspect parity needs the helper.
# merge with a keyword-shaped argument stays a hash literal in Crystal.

config = { a: 1, b: 2 }

puts config.merge(c: 3).inspect
puts config.key?(:a)
puts config.has_key?(:b)
puts config.values.inspect
puts config.keys.inspect
puts config.to_a.inspect
puts config.dig(:a)
puts config.invert.inspect
puts config.fetch(:missing, 99)
puts config.each_key.to_a.inspect
puts({ a: 1, b: 2 }.merge(b: 5).inspect)

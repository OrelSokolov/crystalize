# 02 -- Local variables and literals (level 1)
#
# Direct mappings: Integer -> Int32, Float -> Float64,
# String -> String, true/false -> Bool. One operator trap:
# Ruby's `/` on Ints is integer division, Crystal's `/` always
# returns a Float -- int division must be rewritten to `//`.

count = 42
price = 19.99
title = "crystalize"
enabled = true

puts count
puts price
puts title
puts enabled

puts count + 8
puts count * 2
puts price * 2
puts 7 / 2        # Ruby: 3 (integer division). Crystal: 3.5!
puts 7 % 3
puts 2 ** 10

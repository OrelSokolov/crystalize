# 04 -- Loops (level 1)
#
# while/until/Integer#times/#upto/#each exist in Crystal with the same
# semantics. Ruby's `for x in xs` does NOT exist in Crystal and must be
# rewritten to `xs.each do |x|` -- this file avoids `for` on purpose.

i = 0
while i < 3
  puts "while #{i}"
  i += 1
end

j = 3
until j == 0
  puts "until #{j}"
  j -= 1
end

3.times { |k| puts "times #{k}" }

1.upto(3) { |k| puts "upto #{k}" }

[10, 20, 30].each do |item|
  puts "each #{item}"
end

total = 0
(1..5).each { |n| total += n }
puts total

# 25 -- Enumerator, lazy chains, loop/StopIteration (level 4)
#
# Ruby's block-less each_slice/each_cons return Enumerators whose
# #next raises StopIteration at the end; Crystal's iterators return a
# Stop sentinel. Kernel#loop also stops on StopIteration in Ruby.
# Both differences route to Ruby::V2::Enumerator from ruby.cr;
# .lazy chains map/select/first onto it with identical results.

nums = [1, 2, 3, 4, 5, 6, 7]

slices = nums.each_slice(3)
puts slices.to_a.inspect

cons = nums.each_cons(2)
puts cons.first(3).inspect

e = nums.each_slice(2)
puts e.next.inspect
puts e.next.inspect
puts e.next.inspect
puts e.next.inspect

it = nums.each_slice(3)
loop do
  puts it.next.inspect
end

result = (1..10).lazy.map { |x| x * 2 }.select { |x| x % 3 == 0 }.first(2)
puts result.inspect

squares = nums.lazy.map { |x| x * x }.select { |x| x > 10 }.to_a
puts squares.inspect

sevens = (1..20).lazy.select { |x| x % 7 == 0 }.first(3)
puts sevens.inspect

peeks = nums.each_cons(3)
puts peeks.next.inspect
puts peeks.peek.inspect
puts peeks.next.inspect

i = 0
loop do
  i += 1
  break if i >= 5
end
puts i

# 11 -- Blocks, procs, lambdas (level 3)
#
# yield + block arguments are identical. Proc objects are where it
# gets hard: Crystal needs full type annotations:
#   ->(x) { x * x }     ->  ->(x : Int32) { x * x }
#   proc { |x| x * 2 }  ->  Proc(Int32, Int32).new { |x| x * 2 }
# The converter must infer parameter types from usage sites.

def twice
  yield
  yield
end

twice { puts "block!" }

def apply(n)
  result = yield(n)
  puts "applied -> #{result}"
  result
end

apply(5) { |n| n * n }

square = ->(x) { x * x }
puts square.call(4)

double = proc { |x| x * 2 }
puts double.call(21)

adder = lambda { |a, b| a + b }
puts adder.call(1, 2)

def transform(items, fn)
  items.map { |item| fn.call(item) }
end

puts transform([1, 2, 3], square).inspect

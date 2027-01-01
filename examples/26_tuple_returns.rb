# Methods whose returns are all fixed-size array literals, and whose every
# call site destructures them (`found, items = find_things(xs)`), convert
# to Crystal tuple literals: each target gets its own positional type
# instead of the merged element union.

def min_max(values)
  [values.min, values.max]
end

lo, hi = min_max([3, 1, 4, 1, 5, 9])
puts lo
puts hi
puts hi - lo

def name_and_age
  ["Ada", 36]
end

name, age = name_and_age
puts "#{name} is #{age + 1}"

# Early return + recursion: every return path is a 2-element array.
def normalize(items, depth = 0)
  raise "too deep" if depth > 1

  changed = false
  out = []

  items.each do |it|
    if it.is_a?(Array)
      sub_changed, sub = normalize(it, depth + 1)
      changed ||= sub_changed
      out.concat(sub)
    else
      changed ||= it > 2
      out << it * 10
    end
  end

  [changed, out]
end

ok, values = normalize([1, [2, 3], [4, 5]])
puts ok
puts values.inspect
puts values.size

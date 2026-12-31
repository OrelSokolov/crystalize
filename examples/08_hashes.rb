# 08 -- Hashes (level 2)
#
# Symbol-key literals {a: 1} / {:a => 1} work in both. Problems:
# - empty hash: Crystal needs `{} of K => V`,
# - Hash.new(0): Crystal needs explicit K/V types,
# - Hash#inspect output differs slightly ("a" => 1 vs "a"=>1),
# - reading a missing key: Ruby returns nil, Crystal raises.

config = { name: "crystalize", stars: 42, ruby: true }
puts config[:name]
puts config[:stars]
puts config.size

config[:stars] += 1
config[:lang] = "Ruby"
puts config.inspect

config.each do |key, value|
  puts "#{key} = #{value}"
end

puts config.map { |key, value| "#{key}:#{value}" }.join(" ")

# Counting with a default value.
counts = Hash.new(0)
words = %w[ruby crystal ruby crystal crystal]
words.each { |word| counts[word] += 1 }
puts counts.inspect

# Missing key: Ruby -> nil, Crystal -> raises by default.
missing = { a: 1 }
puts missing[:b].inspect

# Nested structures.
grid = { row: [1, 2, 3], col: [4, 5, 6] }
puts grid[:row].inspect

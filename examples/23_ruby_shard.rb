# 23 -- ruby.cr compat layer (level 3)
#
# Semantic differences are delegated to the ruby.cr shard
# (Ruby::V2 = Ruby 2.x semantics): inspect, Float#round, Integer(),
# format, catch/throw, Struct, Time/Date, MT19937 Random, scan,
# Base64, swapcase, succ. All deterministic cases.

require "set"
require "base64"
require "date"

puts({ "a" => 1, :b => [1, "x"] }.inspect)
puts Set.new([3, 1, 2]).inspect
puts 2.5.round
puts 0.25.round(1)
puts Integer("1_000")
puts format("%<a>05.1f", a: 3.14159)
puts sprintf("%05.2f", 3.14159)

t = Time.gm(2026, 1, 2, 3, 4, 5)
puts t.strftime("%^A %F %T")
puts t.year
puts Date.new(2026, 1, 2).cweek

r = Random.new(42)
puts r.rand
puts r.rand(10)
puts [1, 2, 3, 4, 5].shuffle(random: r).inspect

puts "aBc".swapcase
puts "zz".succ

Point = Struct.new(:x, :y)
pt = Point.new(1, 2)
puts pt.x
puts pt.y
pt.x = 10
puts pt.x
puts pt.to_s

value = catch(:done) do |tag|
  [1, 2].each { |x| throw(tag, x) if x > 1 }
end
puts value

puts Base64.encode64("hello")
puts "key = value".scan(/\w+/).first
puts "hello world hello".scan(/hello/).size

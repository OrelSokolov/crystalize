# Crystalize project fixture: a small multi-file Ruby "app".
#
# The point of this project: types must cross file boundaries.
# app.rb calls Stats.mean([1, 2, 3]) and Stats.mean([1.5, 2.5]) with
# literal arrays; that evidence has to type Stats' parameters inside
# lib/stats.rb (integer division becomes //) and the Shapes
# constructors inside lib/shapes.rb get typed from new calls here.

require_relative "lib/shapes"
require_relative "lib/stats"
require_relative "lib/textutil"

squares = [Shapes::Square.new(2), Shapes::Square.new(3)]
circles = [Shapes::Circle.new(1), Shapes::Circle.new(2)]
shapes = squares + circles

shapes.each do |shape|
  puts shape.name
  puts shape.area
end

puts Stats.mean([1, 2, 3, 4])
puts Stats.mean([1.5, 2.5])
puts Stats.median([3, 1, 4, 1, 5])
puts Stats.median([2, 7, 9])
puts Stats.frequency(%w[a b a c a]).inspect

counts = Hash.new(0)
%w[ruby crystal crystalize ruby].each do |word|
  counts[word] += 1
end
puts counts.inspect

puts TextUtil.titleize("the quick brown fox")
puts TextUtil.slug("Hello, World! 42")
puts TextUtil.truncate("crystalize converts ruby to crystal", 20)

puts TextUtil.banner("ready")

# 09 -- Classes (level 2)
#
# class/initialize/@ivar/instance methods convert structurally.
# Mapping table to remember:
#   attr_reader   :x   ->  getter x
#   attr_writer   :x   ->  setter x
#   attr_accessor :x   ->  property x
# Constraint: every @ivar needs one inferable type (or a union) in
# Crystal; a nil-then-value @ivar needs an explicit type annotation.

class Point
  attr_reader :x, :y

  def initialize(x, y)
    @x = x
    @y = y
  end

  def +(other)
    Point.new(x + other.x, y + other.y)
  end

  def to_s
    "(#{x}, #{y})"
  end
end

class Rectangle
  attr_accessor :width, :height

  def initialize(width, height)
    @width = width
    @height = height
  end

  def area
    width * height
  end
end

p1 = Point.new(1, 2)
p2 = Point.new(3, 4)
puts p1
puts p1 + p2

rect = Rectangle.new(6, 7)
puts rect.area
rect.width = 8
puts rect.area

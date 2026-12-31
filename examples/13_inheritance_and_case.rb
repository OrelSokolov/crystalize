# 13 -- Inheritance, super, polymorphism, case/when (level 3)
#
# Inheritance and super are identical. Dispatch over mixed child types
# becomes a Crystal union and works. case/when with ranges is fine in
# both; Ruby's `when` always dispatches to #===, Crystal's is more
# restricted -- custom === methods will not convert.

class Shape
  def initialize(name)
    @name = name
  end

  def area
    raise NotImplementedError, "#{@name} must implement #area"
  end
end

class Square < Shape
  def initialize(side)
    super("square")
    @side = side
  end

  def area
    @side * @side
  end
end

class Circle < Shape
  def initialize(radius)
    super("circle")
    @radius = radius
  end

  def area
    (Math::PI * @radius * @radius).round(2)
  end
end

shapes = [Square.new(3), Circle.new(2), Square.new(1)]
shapes.each do |shape|
  puts shape.area
end

score = 85

grade =
  case score
  when 90..100 then "A"
  when 80..89  then "B"
  when 70..79  then "C"
  else              "F"
  end

puts grade

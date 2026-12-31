module Shapes
  class Shape
    def initialize(name)
      @name = name
    end

    attr_reader :name

    def area
      raise NotImplementedError, "#{@name} must implement area"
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
end

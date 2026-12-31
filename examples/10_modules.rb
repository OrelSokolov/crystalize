# 10 -- Modules and mixins (level 2)
#
# module/include work the same in Crystal. Differences:
# - constants are NOT inherited through include in Crystal
#   (`Robot::PREFIX` fails there),
# - a module method reading the includer's @ivar compiles per-includer
#   in Crystal and needs a consistent type.

module Named
  PREFIX = "agent"

  def name
    @name
  end
end

module Greetable
  def greet
    "Hello, I am #{name}!"
  end
end

module Countable
  def self.total(items)
    items.size
  end
end

class Robot
  include Named
  include Greetable

  def initialize(name)
    @name = name
  end
end

robot = Robot.new("Bishop")
puts robot.greet
puts Robot::PREFIX
puts Countable.total([1, 2, 3])

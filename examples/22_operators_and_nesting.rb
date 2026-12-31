# 22 -- Operator methods, ivars, nesting, tap (level 3)
#
# def []/[]=/<</== convert as-is. An @ivar assigned an empty array
# gets its element type from later << pushes (needs call-site typing
# of push/<< parameters). Constants resolve lexically in nested
# modules in both languages. tap works in both.

class Stack
  def initialize
    @items = []
  end

  def push(item)
    @items << item
    self
  end

  def pop
    @items.pop
  end

  def size
    @items.size
  end

  def [](i)
    @items[i]
  end

  def []=(i, v)
    @items[i] = v
  end

  def <<(item)
    push(item)
  end

  def ==(other)
    other.is_a?(Stack) && size == other.size
  end

  def empty?
    @items.empty?
  end
end

stack = Stack.new
stack << 1
stack.push(2)
stack[0] = 10
puts stack[0]
puts stack.size
puts stack.pop
puts stack.size
puts stack.empty?

module Outer
  CONST = 7

  class Inner
    def value
      CONST
    end
  end
end

puts Outer::Inner.new.value
puts Outer::CONST

puts [1, 2, 3].map { |x| x * 2 }.tap { |r| puts r.inspect }.sum

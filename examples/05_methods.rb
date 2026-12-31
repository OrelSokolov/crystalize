# 05 -- Methods (level 1)
#
# def, positional args, default args, implicit return and an explicit
# `return` are the same in Crystal. Crystal infers the return type;
# an annotation is only needed when inference fails.

def greet(name)
  "Hello, #{name}!"
end

def area(width, height = 1)
  width * height
end

def classify(n)
  return "negative" if n < 0
  return "zero" if n == 0
  "positive"
end

puts greet("crystal")
puts area(3, 4)
puts area(5)
puts classify(-2)
puts classify(0)
puts classify(2)

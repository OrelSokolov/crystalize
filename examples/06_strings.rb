# 06 -- Strings (level 2)
#
# The common String API is nearly identical. First sharp edges:
# - String#[] returns a 1-char String in Ruby, a Char in Crystal
#   (both print the same, but the types differ),
# - String#chars gives Array(String) in Ruby, Array(Char) in Crystal,
# - Ruby start_with?/end_with? are spelled starts_with?/ends_with?
#   in Crystal (a direct compile error there),
# - a few other overloads differ between the stdlibs.

s = "crystalize"

puts s.upcase
puts s.capitalize
puts s.reverse
puts s.size
puts s + "-me"
puts s[0]
puts s * 2
puts "  padded  ".strip
puts "a,b,c".split(",")
puts "abc".chars.inspect
puts "It is #{s.size} letters long"
puts s.start_with?("cr")
puts s.end_with?("ize")
puts s.gsub("cry", "CRY")
puts s.include?("stal")

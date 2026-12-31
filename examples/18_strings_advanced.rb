# 18 -- More String API (level 3)
#
# Renames and arity changes:
# - swapcase does not exist in Crystal: rewritten to chars/map,
# - center/ljust/rjust take a Char in Crystal, not a String,
# - sub/gsub with String patterns work in both,
# - scan uses PCRE in Crystal vs Onigmo in Ruby (fine for simple patterns).

s = "The quick brown fox"

puts s.tr("q", "k")
puts "aBc".swapcase
puts s.center(23, ".")
puts "100%".sub("%", " percent")
puts "aaa".squeeze
puts "a-b-c".split("-").inspect
puts "5".to_i + 1
puts "3.14".to_f
puts s.start_with?("The")
puts s.upcase.reverse
puts s.scan(/\w+/).size
puts s.include?("brown")
puts "  padded  ".strip.empty?
puts "abc" * 2
puts s.length

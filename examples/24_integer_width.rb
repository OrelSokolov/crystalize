# 24 -- Integer width, String#%, scan with groups (level 4)
#
# Ruby integers are 64-bit; Crystal defaults to Int32 and overflows.
# The converter promotes high literals (>= 2^30) and ** bases with big
# exponents to Int64. String#% routes to ruby.cr's format; scan with
# capture groups returns arrays of captures like Ruby.

big = 1_000_000_000
puts big * 3
puts big * big
puts 2 ** 40
puts 2 ** 62
puts 10 ** 18
puts 2 ** 10

puts "%d items" % 5
puts "%s-%s" % ["a", "b"]
puts "%05.2f" % 3.14159
puts "%x" % 255
puts "%08.3f" % 3.14159

p "a=b c=d".scan(/(\w)=(\w)/)
p "1a2b".scan(/([a-z])(\d)?/)
p "hello world hello".scan(/hello/)

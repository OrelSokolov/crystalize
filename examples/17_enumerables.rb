# 17 -- Enumerable API (level 3)
#
# Most of Enumerable maps 1:1. Renames: detect -> find,
# include? -> includes?. zip/partition/group_by produce tuples and
# hashes in Crystal; inspect parity goes through the compat helper.

nums = [3, 1, 4, 1, 5, 9, 2, 6]

nums.each_with_index do |n, i|
  puts "#{i}: #{n}"
end

puts nums.sort.inspect
puts nums.select(&:even?).inspect
puts nums.reject(&:odd?).inspect
puts nums.take(3).inspect
puts nums.drop(5).inspect
puts nums.first(2).inspect
puts nums.last(2).inspect
puts nums.any? { |n| n > 8 }
puts nums.all? { |n| n > 0 }
puts nums.none? { |n| n < 0 }
puts nums.count { |n| n > 3 }
puts nums.include?(9)
puts nums.index(4)
puts nums.find { |n| n > 3 }
puts nums.detect { |n| n > 8 }
puts nums.uniq.inspect
puts nums.sum
puts nums.max
puts nums.zip([1, 2, 3, 4, 5, 6, 7, 8]).inspect
puts nums.group_by(&:even?).inspect
puts nums.partition(&:even?).inspect
puts nums.flat_map { |n| [n, n] }.inspect
puts nums.min_by { |n| -n }

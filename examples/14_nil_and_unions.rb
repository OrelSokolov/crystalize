# 14 -- nil, unions, truthiness (level 4): the first real wall.
#
# In Ruby "no value" is nil and everything except nil/false is truthy.
# In Crystal:
#   - a variable that may be nil gets type (T | Nil),
#   - using it without a nil-check is a COMPILE error,
#   - conditions must be Bool: `if name` -> `if !name.nil?`.
# The converter needs flow analysis to insert .not_nil!, restructure
# the code, or annotate types.

def find_user(id)
  return nil if id.negative?

  { id: id, name: "user-#{id}" }
end

user = find_user(1)
puts user[:name]           # Ruby: fine. Crystal: user may be nil.

nothing = find_user(-1)
puts nothing.inspect       # Ruby: nil. Crystal: must handle the case.

name = nil
name = "assigned later"
puts name.upcase if name   # truthiness: Crystal needs a Bool condition.

count = 0
count = nil
count = 3
puts count + 1             # Crystal: (Int32 | Nil) -- compile error.

maybe = nil
puts maybe&.to_s           # safe navigation: same syntax in Crystal.
puts(maybe || "fallback")

options = { timeout: nil, retries: 3 }
puts(options[:timeout] || 30)
puts options.fetch(:timeout, 60)
puts options[:retries] + 1  # Crystal: (Int32 | Nil) arithmetic.

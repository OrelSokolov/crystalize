# 15 -- Keyword arguments (level 4)
#
# Ruby kwargs have no exact Crystal equivalent. Crystal offers named
# arguments and overloads instead:
#   - required kwargs -> named args (external parameter names),
#   - optional kwargs -> overloads or named args with defaults,
#   - **options -> a named tuple or a typed Hash.
# This file stresses the cases the converter must choose between.

def create_user(name, email:, admin: false, tags: [])
  tags = tags.dup
  tags << "new" if tags.empty?

  { name: name, email: email, admin: admin, tags: tags }
end

puts create_user("ada", email: "ada@example.io").inspect
puts create_user("bob",
                 email: "bob@example.io",
                 admin: true,
                 tags: ["beta"]).inspect

def render(template, **options)
  size = options.fetch(:size, 12)
  bold = options.fetch(:bold, false)
  "#{template} [size=#{size}, bold=#{bold}]"
end

puts render("invoice.txt")
puts render("invoice.txt", size: 14, bold: true)

def configure(key, value: nil, lock: false)
  [key, value, lock].inspect
end

puts configure(:db)
puts configure(:db, value: "postgres", lock: true)

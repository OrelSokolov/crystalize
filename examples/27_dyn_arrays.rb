# 27 -- Heterogeneous arrays (level 3)
#
# Массивы смешанных типов конвертируются через shard ruby.cr
# (Ruby::V2::DynArray): отрицательные индексы, чтение вне границ — nil,
# авто-расширение []=, join/inspect в Ruby-стиле. Объекты, не влезающие
# в union типов, хранятся забонсированными (боксинг Wrap).

mixed = [1, "two", 3.0, nil, true]
puts mixed.inspect
puts mixed.size
puts mixed[-1].inspect
puts mixed[10].inspect

mixed[7] = "seven"
puts mixed.inspect
puts mixed.join("|")

class Point
  def initialize(x)
    @x = x
  end

  def to_s
    "Point(#{@x})"
  end
end

pts = [Point.new(1), "meta"]
pts[3] = Point.new(2)
puts pts[0].to_s
puts pts.size
puts pts.map { |p| p.to_s }.join(", ")
module Stats
  # Integer division below only stays correct because app.rb calls mean
  # with literal arrays: the converter types `values` from those call
  # sites and rewrites / to //.
  def mean(values)
    return 0 if values.empty?
    values.sum / values.size
  end

  def median(values)
    sorted = values.sort
    n = sorted.size
    if n.even?
      (sorted[n / 2 - 1] + sorted[n / 2]) / 2
    else
      sorted[n / 2]
    end
  end

  def frequency(items)
    counts = Hash.new(0)
    items.each { |item| counts[item] += 1 }
    counts
  end

  extend self
end

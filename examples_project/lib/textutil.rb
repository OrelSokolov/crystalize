module TextUtil
  SMALL_WORDS = %w[a an the and or of to in]
  SLUG_STRIP = /[^a-z0-9\s-]/
  MAX_BANNER_WIDTH = 40

  def titleize(phrase)
    phrase.split(" ").map do |word|
      if SMALL_WORDS.include?(word.downcase)
        word.downcase
      else
        word.capitalize
      end
    end.join(" ")
  end

  def slug(phrase)
    phrase.downcase.gsub(SLUG_STRIP, "").strip.tr(" ", "-")
  end

  def truncate(text, max)
    return text if text.size <= max
    text[0, max - 3] + "..."
  end

  def banner(text)
    width = [text.size, MAX_BANNER_WIDTH].min
    "=" * (width + 4)
  end

  extend self
end

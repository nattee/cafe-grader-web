module CafeJudge
  # The two String helpers of ActiveSupport the engine used before it moved
  # into the library, with the same results, so that a checker comment or a
  # langcheck line reads exactly as before without Rails.
  module Text
    BLANK = /\A[[:space:]]*\z/

    module_function

    # String#blank?: empty, or only whitespace (Unicode whitespace included).
    def blank_string?(text)
      text.empty? ||
        begin
          BLANK.match?(text)
        rescue Encoding::CompatibilityError
          Regexp.new(BLANK.source.encode(text.encoding), Regexp::FIXEDENCODING).match?(text)
        end
    end

    # String#truncate(limit): a copy of text when it has at most limit
    # characters; otherwise its first limit - 3 characters and "...".
    def cut(text, limit)
      return text.dup unless text.length > limit

      +"#{text[0, limit - 3]}..."
    end
  end
end

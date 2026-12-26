# Whether a CSV cell prints a given date, however it is written: in figures, run together, or with
# the month's name in any language Sure has. Figures that read as two dates (03/04/24) count only
# in the order the file's own format uses.
class Import::PrintedDate
  FIGURES = %r{(\d{1,4})[\s./,'\-年月]{1,3}(\d{1,2})[\s./,'\-年月]{1,3}(\d{1,4})}
  TIME = /\d{1,2}:\d{2}(:\d{2})?/

  class << self
    def month_names(month)
      @month_names ||= {}
      @month_names[month] ||= I18n.available_locales.flat_map { |locale|
        %w[month_names abbr_month_names].filter_map { |set| I18n.t("date.#{set}", locale:, default: nil)&.at(month) }
      }.map { normalize(_1) }.uniq
    end

    # Without accents, which capitals often drop (AOUT).
    def normalize(name) = name.to_s.unicode_normalize(:nfd).gsub(/\p{Mn}/, "").downcase.delete(".")
  end

  def initialize(cell, date_format:)
    @cell, @date_format = cell.to_s.unicode_normalize(:nfc).gsub(TIME, " "), date_format
  end

  def prints?(date)
    @cell.include?(date.strftime("%Y%m%d")) || figures?(date) || named_month?(date)
  end

  private
    def figures?(date)
      @cell.scan(FIGURES).any? do |parts|
        first, second, third = parts.map(&:to_i)
        next [ first, second, third ] == [ date.year, date.month, date.day ] if parts.first.size == 4
        next false unless year?(third, date)

        orders = []
        orders << [ date.day, date.month ] if day_first? || date.day > 12 || date.day == date.month
        orders << [ date.month, date.day ] if month_first? || date.day > 12
        orders.include?([ first, second ])
      end
    end

    def named_month?(date)
      words = @cell.scan(/\p{L}+/).map { self.class.normalize(_1) }
      return false unless words.any? { |word| self.class.month_names(date.month).any? { _1 == word || (word.size >= 3 && _1.start_with?(word)) } }

      numbers = @cell.scan(/\d+/).map(&:to_i)
      day = numbers.index(date.day) or return false
      numbers.delete_at(day)
      numbers.any? { year?(_1, date) }
    end

    def year?(number, date) = [ date.year, date.year % 100 ].include?(number)

    def day_first? = @date_format.match?(/\A%[de].*%[mb]/)
    def month_first? = @date_format.match?(/\A%[mb].*%[de]/)
end

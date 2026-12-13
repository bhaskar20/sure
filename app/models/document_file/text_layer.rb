# The text of each page of a PDF, in order. Callers decide how to join the
# pages and how to handle a PDF the reader cannot open; errors propagate.
# This reads the text layer only; DocumentFile#text_pages adds local OCR for
# a file opened with ocr: true.
module DocumentFile::TextLayer
  # Characters per page below which the text layer is only page furniture.
  MIN_TEXT_PER_PAGE = 50

  def self.pages(content, max_pages: nil)
    pages = PDF::Reader.new(StringIO.new(content.to_s)).pages
    pages = pages.first(max_pages) if max_pages
    pages.map(&:text)
  end

  # True for a PDF without a real text layer: a scan, or an app export saved
  # as images with only a "Page 1 of 17" footer as text.
  def self.image_only?(pages)
    pages.sum { |text| text.gsub(/\s/, "").length } < MIN_TEXT_PER_PAGE * [ pages.size, 1 ].max
  end

  # The text of the last page, or nil when the PDF has no more than `after`
  # pages. Only that page is read.
  def self.last_page(content, after: 0)
    pages = PDF::Reader.new(StringIO.new(content.to_s)).pages
    pages.last.text if pages.size > after
  end
end

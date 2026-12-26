# One uploaded document's bytes, a PDF or a photo, and what can be read from them without AI:
# its page count, its text layer, and its pages as images. A PDF's pages are rendered by the
# hardened pdftoppm (DocumentFile::PageImages); a photo is one page, cleaned before anything
# sends it (DocumentFile::ImageCleaner).
class DocumentFile
  # `code` is what the admin's AI status shows (#3275): :missing_binary, :timeout, :failed,
  # :too_large, :unreadable, :blank_page, or :unsupported for a file that's neither a PDF nor an
  # image Sure takes, or whose bytes aren't what it claims to be.
  class Error < StandardError
    attr_reader :code

    def initialize(message, code:)
      @code = code
      super(message)
    end
  end

  # A page as an image: a PDF's page as a PNG, or a photo as a JPEG.
  Page = Data.define(:number, :data, :content_type) do
    def filename = "page-#{number}.#{content_type == "image/png" ? "png" : "jpg"}"
  end

  PDF = "application/pdf".freeze
  # Types that say nothing about the file: mobile image pickers upload photos without one.
  GENERIC_CONTENT_TYPES = [ "", "application/octet-stream", "binary/octet-stream" ].freeze

  attr_reader :data, :content_type, :filename

  # ocr: true lets #text_pages read an image-only PDF with local OCR (DocumentFile::Ocr) when
  # it is configured. OCR takes seconds a page, so only background jobs open files that way.
  def initialize(data, content_type: PDF, filename: "document.pdf", ocr: false)
    @data, @filename, @ocr = data.to_s, filename.to_s, ocr
    @content_type = resolve_content_type(content_type.to_s.downcase)
  end

  def pdf? = content_type == PDF
  def image? = ImageCleaner.accepts?(content_type)
  def bytesize = data.bytesize

  # A photo is one page. Raises Error for a PDF that can't be opened.
  def page_count
    @page_count ||=
      if pdf? then PageImages.page_count(data)
      elsif image? then 1
      else raise unsupported
      end
  end

  # The text layer, page by page ("" for a page without one). A photo has none, and nor does a
  # PDF the reader can't open. With local OCR, an image-only PDF's pages are its OCR text
  # instead; when OCR fails, the text layer is kept. Never raises.
  def text_pages
    return [] unless pdf?

    @text_pages ||= with_local_ocr(layer_pages)
  end

  # Pages with nothing on them, which are no loss when no text is found there. Never raises.
  def empty_page_numbers
    return [] unless pdf?

    @empty_page_numbers ||= TextLayer.empty_page_numbers(data)
  rescue StandardError
    @empty_page_numbers = []
  end

  # Whether #text_pages has text to read. It never runs OCR: with local OCR on, any PDF counts.
  def text_layer? = layer_pages.any? { _1.strip.present? } || local_ocr?

  def local_ocr? = @ocr.present? && pdf? && Ocr.available?

  # The pages as images, in page order (every page by default; numbers past the last page are
  # left out). A PDF's are rendered for the pages asked for only; a photo's one page is its
  # cleaned copy.
  def page_images(pages: nil)
    numbers = Array(pages || (1..page_count)).uniq.sort.select { _1.between?(1, page_count) }
    raise Error.new("no pages #{pages.inspect} in a #{page_count}-page document", code: :unreadable) if numbers.empty?

    if pdf?
      PageImages.render(data, pages: numbers).zip(numbers).map { |png, number| Page.new(number:, data: png, content_type: "image/png") }
    else
      [ Page.new(number: 1, data: clean_image, content_type: ImageCleaner::CONTENT_TYPE) ]
    end
  end

  # The photo upright, resized and without its metadata (GPS location included), as a JPEG.
  def clean_image
    raise unsupported unless image?

    @clean_image ||= ImageCleaner.call(data, content_type:)
  end

  private
    def layer_pages
      return [] unless pdf?

      @layer_pages ||= TextLayer.pages(data)
    rescue StandardError => error
      Rails.logger.warn("[DocumentFile] no text layer: #{error.class}: #{error.message}")
      @layer_pages = []
    end

    def with_local_ocr(pages)
      return pages unless local_ocr? && TextLayer.image_only?(pages)

      Ocr.pages(data) || pages
    rescue StandardError => error
      Rails.logger.warn("[DocumentFile] local OCR failed, keeping the text layer: #{error.class}: #{error.message}")
      pages
    end

    def unsupported = Error.new("not a PDF or an image Sure takes: #{content_type.presence || "unknown"}", code: :unsupported)

    # The loader check in ImageCleaner still decides whether the bytes are what they claim.
    def resolve_content_type(declared)
      return declared unless declared.in?(GENERIC_CONTENT_TYPES)

      Marcel::MimeType.for(StringIO.new(data), name: filename).to_s.downcase
    end
end

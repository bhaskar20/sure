require "test_helper"

class DocumentFileTest < ActiveSupport::TestCase
  test "a PDF with a text layer" do
    file = DocumentFile.new(file_fixture("account_statements/trade_republic_it_2026_04.pdf").binread, filename: "statement.pdf")

    assert file.pdf?
    assert_not file.image?
    assert_operator file.page_count, :>, 0
    assert file.text_layer?
    assert_match(/Trade Republic/i, file.text_pages.join("\n"))
  end

  test "a scanned PDF has pages but no text layer" do
    file = DocumentFile.new(file_fixture("statements/impact_scanned.pdf").binread)

    assert_operator file.page_count, :>, 0
    assert_not file.text_layer?
  end

  test "a photo is one page with no text layer, sent as its cleaned copy" do
    file = DocumentFile.new(photo("rotated.jpg"), content_type: "image/jpeg", filename: "receipt.jpg")

    assert file.image?
    assert_equal 1, file.page_count
    assert_equal [], file.text_pages

    page = file.page_images.sole
    assert_equal [ 1, "image/jpeg", "page-1.jpg" ], [ page.number, page.content_type, page.filename ]
    assert_equal file.clean_image, page.data
  end

  test "a photo uploaded without a usable content type is sniffed" do
    [ "", "application/octet-stream" ].each do |declared|
      assert_equal "image/jpeg", DocumentFile.new(photo("rotated.jpg"), content_type: declared, filename: "receipt.jpg").content_type
    end
    assert DocumentFile.new(file_fixture("statements/impact_scanned.pdf").binread, content_type: "application/octet-stream").pdf?
  end

  test "a PDF renders only the pages asked for, as numbered PNGs" do
    DocumentFile::PageImages.expects(:render).with("%PDF", pages: [ 2, 4 ]).returns(%w[png2 png4])
    file = DocumentFile.new("%PDF")
    file.stubs(:page_count).returns(5)

    pages = file.page_images(pages: [ 4, 2 ])

    assert_equal [ [ 2, "png2", "page-2.png" ], [ 4, "png4", "page-4.png" ] ], pages.map { [ _1.number, _1.data, _1.filename ] }
  end

  test "a file that's neither a PDF nor a photo Sure takes is unsupported" do
    file = DocumentFile.new("hello", content_type: "text/plain", filename: "a.txt")

    assert_not file.pdf?
    assert_not file.image?
    assert_equal :unsupported, assert_raises(DocumentFile::Error) { file.page_count }.code
    assert_equal :unsupported, assert_raises(DocumentFile::Error) { file.clean_image }.code
  end

  test "pages past the last aren't rendered, so each image keeps its own page number" do
    DocumentFile::PageImages.expects(:render).with("%PDF", pages: [ 2 ]).returns(%w[png2])
    file = DocumentFile.new("%PDF")
    file.stubs(:page_count).returns(2)

    assert_equal [ [ 2, "png2" ] ], file.page_images(pages: [ 0, 2, 3 ]).map { [ _1.number, _1.data ] }
    assert_equal :unreadable, assert_raises(DocumentFile::Error) { file.page_images(pages: [ 3 ]) }.code
  end

  test "a photo has only page 1" do
    file = DocumentFile.new(photo("rotated.jpg"), content_type: "image/jpeg")

    assert_equal :unreadable, assert_raises(DocumentFile::Error) { file.page_images(pages: [ 2 ]) }.code
  end

  test "a PDF the reader can't open has no text layer and an unreadable page count" do
    file = DocumentFile.new("not a pdf")

    assert_not file.text_layer?
    assert_equal :unreadable, assert_raises(DocumentFile::Error) { file.page_count }.code
  end

  test "with local OCR, a PDF whose only text is page numbers is read by OCR" do
    content = statement_pdf
    PDF::Reader.any_instance.stubs(:pages).returns([ stub(text: "Page 1 of 2"), stub(text: " Page 2 of 2") ])
    DocumentFile::Ocr.stubs(:available?).returns(true)
    DocumentFile::Ocr.expects(:pages).with(content).returns([ "scanned one", "scanned two" ])

    assert_equal [ "scanned one", "scanned two" ], DocumentFile.new(content, ocr: true).text_pages
  end

  test "with local OCR, a real text layer is kept and OCR isn't run" do
    DocumentFile::Ocr.stubs(:available?).returns(true)
    DocumentFile::Ocr.expects(:pages).never

    assert_match(/Trade Republic/i, DocumentFile.new(statement_pdf, ocr: true).text_pages.join("\n"))
  end

  test "with local OCR, a failed or unconfigured run keeps the text layer" do
    content = statement_pdf
    PDF::Reader.any_instance.stubs(:pages).returns([ stub(text: "Page 1 of 1") ])
    DocumentFile::Ocr.stubs(:available?).returns(true)

    DocumentFile::Ocr.stubs(:pages).returns(nil)
    assert_equal [ "Page 1 of 1" ], DocumentFile.new(content, ocr: true).text_pages

    DocumentFile::Ocr.stubs(:pages).raises(DocumentFile::Ocr::Error, "OCR failed")
    assert_equal [ "Page 1 of 1" ], DocumentFile.new(content, ocr: true).text_pages
  end

  test "without ocr: true, OCR is never run" do
    PDF::Reader.any_instance.stubs(:pages).returns([ stub(text: "Page 1 of 1") ])
    DocumentFile::Ocr.stubs(:available?).returns(true)
    DocumentFile::Ocr.expects(:pages).never

    file = DocumentFile.new(statement_pdf)

    assert_equal [ "Page 1 of 1" ], file.text_pages
    assert_not file.local_ocr?
  end

  test "text_layer? never runs OCR, and counts a PDF OCR can read" do
    PDF::Reader.any_instance.stubs(:pages).returns([ stub(text: "") ])
    DocumentFile::Ocr.stubs(:available?).returns(true)
    DocumentFile::Ocr.expects(:pages).never

    assert DocumentFile.new(statement_pdf, ocr: true).text_layer?
    assert_not DocumentFile.new(statement_pdf).text_layer?
  end

  private
    def statement_pdf = file_fixture("account_statements/trade_republic_it_2026_04.pdf").binread

    def photo(name) = file_fixture("photos/#{name}").binread
end

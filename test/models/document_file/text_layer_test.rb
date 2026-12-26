require "test_helper"

class DocumentFile::TextLayerTest < ActiveSupport::TestCase
  setup do
    @content = file_fixture("account_statements/trade_republic_it_2026_04.pdf").binread
  end

  test "returns the text of each page" do
    pages = DocumentFile::TextLayer.pages(@content)

    assert pages.any?
    assert_match(/Trade Republic/i, pages.join("\n"))
  end

  test "stops after max_pages" do
    PDF::Reader.any_instance.stubs(:pages).returns(%w[one two three].map { |text| stub(text: text) })

    assert_equal %w[one two], DocumentFile::TextLayer.pages(@content, max_pages: 2)
  end

  test "reads only the last page, when there are more than after pages" do
    first, second, third = mock("page 1"), mock("page 2"), mock("page 3")
    first.expects(:text).never
    second.expects(:text).never
    third.expects(:text).once.returns("three")
    PDF::Reader.any_instance.stubs(:pages).returns([ first, second, third ])

    assert_equal "three", DocumentFile::TextLayer.last_page(@content, after: 2)
  end

  test "returns no last page when the PDF has no more than after pages" do
    second = mock("page 2")
    second.expects(:text).never
    PDF::Reader.any_instance.stubs(:pages).returns([ stub, second ])

    assert_nil DocumentFile::TextLayer.last_page(@content, after: 2)
  end

  test "raises for content that is not a PDF" do
    assert_raises(PDF::Reader::MalformedPDFError) { DocumentFile::TextLayer.pages("not a pdf") }
  end

  test "a text layer of page numbers only is image-only" do
    assert DocumentFile::TextLayer.image_only?([ "Page 1 of 2", " Page 2 of 2" ])
    assert DocumentFile::TextLayer.image_only?([])
    assert_not DocumentFile::TextLayer.image_only?(DocumentFile::TextLayer.pages(@content))
  end

  test "tells a page with nothing on it from one that draws something" do
    assert_equal [ 1, 3 ], DocumentFile::TextLayer.empty_page_numbers(pdf([ nil, "q 612 0 0 792 0 0 cm /Im0 Do Q", "q Q", "BT (x) Tj ET", "q BI/W 1/H 1/BPC 1/IM true ID x EI Q" ]))
  end

  private
    # A PDF with one page per content stream; nil is a page without one.
    def pdf(streams)
      kids = streams.each_index.map { "#{3 + _1 * 2} 0 R" }.join(" ")
      objects = [ "<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [#{kids}] /Count #{streams.size} >>" ]
      streams.each_with_index do |stream, i|
        objects << "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792]#{" /Contents #{4 + i * 2} 0 R" if stream} >>"
        objects << "<< /Length #{stream.to_s.length} >>\nstream\n#{stream}\nendstream"
      end
      out = +"%PDF-1.4\n"
      offsets = objects.each_with_index.map { |object, i| out.bytesize.tap { out << "#{i + 1} 0 obj\n#{object}\nendobj\n" } }
      xref = out.bytesize
      out << "xref\n0 #{objects.size + 1}\n0000000000 65535 f \n" << offsets.map { format("%010d 00000 n \n", _1) }.join
      out << "trailer\n<< /Size #{objects.size + 1} /Root 1 0 R >>\nstartxref\n#{xref}\n%%EOF\n"
    end
end

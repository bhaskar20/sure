require "test_helper"

class PdfImports::DocumentAttachmentsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    @entry = accounts(:depository).entries.create!(date: Date.new(2024, 3, 12), name: "HARDWARE STORE", amount: 42.5, currency: "USD", entryable: Transaction.new)
    @import = imports(:pdf)
    @import.pdf_file.attach(io: StringIO.new("%PDF-1.4 receipt"), filename: "receipt.pdf", content_type: "application/pdf")
    @import.update!(document_type: "receipt", status: :complete, account: @entry.account, ai_summary: "A receipt")
    @import.send(:reconcile_entries!, [ @entry ])
  end

  test "the import page offers the match, and attaching it ends the offer" do
    get import_path(@import)
    assert_select "form[action=?]", pdf_import_document_attachment_path(@import)

    post pdf_import_document_attachment_path(@import)

    assert_redirected_to import_path(@import)
    assert_equal [ "receipt.pdf" ], @entry.entryable.reload.attachments.map { _1.filename.to_s }
    get import_path(@import)
    assert_select "form[action=?]", pdf_import_document_attachment_path(@import), count: 0
  end

  test "a name Active Storage changes is attached once" do
    PdfImport.any_instance.stubs(:pdf_filename).returns("Receipt $42.50.pdf")

    2.times { post pdf_import_document_attachment_path(@import) }

    assert_equal 1, @entry.entryable.reload.attachments.size
  end

  test "a statement that matches the transaction later doesn't end the offer" do
    @entry.update_columns(reconciled_by_import_id: imports(:pdf_with_rows).id)

    post pdf_import_document_attachment_path(@import)

    assert_equal 1, @entry.entryable.reload.attachments.size
  end

  test "someone who may not annotate the account can't attach to it" do
    AccountPolicy.any_instance.stubs(:annotate?).returns(false)

    post pdf_import_document_attachment_path(@import)

    assert_empty @entry.entryable.reload.attachments
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
  end

  test "says so when the PDF can't be attached" do
    PdfImport.any_instance.stubs(:pdf_file_content).returns(nil)

    post pdf_import_document_attachment_path(@import)

    assert_equal I18n.t("pdf_imports.document_attachments.create.not_attached"), flash[:alert]
  end

  test "another family's import isn't found" do
    sign_in users(:empty)

    post pdf_import_document_attachment_path(@import)

    assert_response :not_found
  end
end

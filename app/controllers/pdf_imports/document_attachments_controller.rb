# Puts a receipt's or payslip's PDF on the transaction it matched, once the user confirms the match.
class PdfImports::DocumentAttachmentsController < ApplicationController
  def create
    import = Current.family.imports.find(params[:pdf_import_id])
    raise ActiveRecord::RecordNotFound unless import.is_a?(PdfImport) && import.viewable_by?(Current.user)

    match = import.match_awaiting_document
    if match && !AccountPolicy.new(Current.user, match.account).annotate?
      redirect_to import_path(import), alert: t("accounts.not_authorized")
    elsif import.attach_document_to_match!
      redirect_to import_path(import), notice: t(".attached", name: match.name)
    else
      redirect_to import_path(import), alert: t(".not_attached")
    end
  end
end

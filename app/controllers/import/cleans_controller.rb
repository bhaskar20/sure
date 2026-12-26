class Import::CleansController < ApplicationController
  include ViewableImports
  layout "imports"

  before_action :set_import

  def show
    # A poll for the banner alone: the page around it validates and renders every row.
    if turbo_frame_request_id == helpers.dom_id(@import, :row_fill)
      return render partial: "import/cleans/row_fill", locals: { import: @import }
    end

    unless @import.configured?
      redirect_path = @import.is_a?(PdfImport) ? import_path(@import) : import_configuration_path(@import)
      return redirect_to redirect_path, alert: t(".not_configured")
    end

    rows = params[:view] == "excluded" ? @import.excluded_rows.ordered.to_a : @import.rows_ordered

    if params[:view] == "errors"
      rows = rows.reject { |row| row.valid? }
      if rows.empty?   # the last one was fixed or left out
        flash.keep
        return redirect_to(import_clean_path(@import, per_page: params[:per_page]))
      end
    elsif params[:view] == "excluded"
      return redirect_to(import_clean_path(@import)) if rows.empty?   # the last one was put back
    elsif params[:view] == "filled"
      # Editing a filled cell unmarks it, so a reload can find none left.
      return redirect_to(import_clean_path(@import)) if rows.none? { |row| row.ai_filled.any? }

      rows = rows.select { |row| row.ai_filled.any? }
    end

    @pagy, @rows = pagy_array(rows, limit: params[:per_page] || "10")
  end

  private
    def set_import
      @import = viewable_imports.find(params[:import_id])
    end
end

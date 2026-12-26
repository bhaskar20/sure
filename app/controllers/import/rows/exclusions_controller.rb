# Leaves a row out of its import, or puts it back.
class Import::Rows::ExclusionsController < ApplicationController
  include ViewableImports
  include ImportGuestGuardable

  before_action :set_import
  before_action :require_import_editable!

  def create = update_exclusion(true)

  def destroy = update_exclusion(false)

  private
    def update_exclusion(excluded)
      result = @import.exclude_row!(@import.all_rows.find(params[:row_id]), excluded)
      return redirect_to(import_path(@import), alert: t("imports.configuration_locked")) if result == :locked

      alert = t("import.cleans.show.last_row") if result == :last_row
      redirect_back_or_to import_clean_path(@import), alert:, status: :see_other
    end

    def set_import
      @import = viewable_imports.find(params[:import_id])
    end
end

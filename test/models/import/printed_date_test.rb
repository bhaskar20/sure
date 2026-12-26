require "test_helper"

class Import::PrintedDateTest < ActiveSupport::TestCase
  test "a date is found however it is written" do
    [ "2024-03-01", "20240301", "1 March 2024", "1st Mar 24", "Mar 1, 2024 10:12", "1. März 2024", "1 de marzo de 2024", "2024年3月1日", "2024/3/1 00:00:00" ].each do |cell|
      assert prints?(cell, "2024-03-01"), cell
    end
  end

  test "another month, a time and a lone number aren't the date" do
    assert_not prints?("15 Mar 2024", "2024-05-15")
    assert_not prints?("2024-03-05 10:12:33", "2024-03-12")
    assert_not prints?("2024-03-05 10:12:33", "2033-10-12")
    assert_not prints?("24 December", "2024-12-24")
    assert_not prints?("March 2024", "2024-03-01")
  end

  test "figures that read two ways follow the file's own order" do
    assert prints?("03/04/24", "2024-04-03", "%d/%m/%Y")
    assert_not prints?("03/04/24", "2024-03-04", "%d/%m/%Y")
    assert prints?("03/04/24", "2024-03-04", "%m/%d/%Y")
    assert_not prints?("03/04/24", "2024-03-04", "%Y-%m-%d")
    assert prints?("25/04/24", "2024-04-25", "%Y-%m-%d")
  end

  test "a D/MM/YYYY file is day-first, and a month in capitals may lack its accent" do
    assert prints?("03-04-2024", "2024-04-03", "%e/%m/%Y")
    assert prints?("01 AOUT 2024", "2024-08-01", "%d/%m/%Y")
  end

  private
    def prints?(cell, date, format = "%Y-%m-%d") = Import::PrintedDate.new(cell, date_format: format).prints?(Date.iso8601(date))
end

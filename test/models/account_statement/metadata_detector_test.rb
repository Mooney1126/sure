# frozen_string_literal: true

require "test_helper"

class AccountStatement::MetadataDetectorTest < ActiveSupport::TestCase
  test "the filename name hint drops dates joined by underscores" do
    assert_equal "Empower LockheedMartinCorporationSalariedSavingsPlan",
                 AccountStatement::MetadataDetector.filename_name_hint("20211001_20211231_Empower_LockheedMartinCorporationSalariedSavingsPlan.pdf")
    assert_equal "Chase Bank", AccountStatement::MetadataDetector.filename_name_hint("Chase_Bank_2024-01_account_6789.pdf")
  end

  test "filename name hints include the guess made before separators were handled" do
    hints = AccountStatement::MetadataDetector.filename_name_hints("20211001_20211231_Empower_Plan.pdf")
    assert_includes hints, "Empower Plan"
    assert_includes hints, "20211001 20211231 Empower Plan"
  end
end

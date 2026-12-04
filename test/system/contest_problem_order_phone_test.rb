require "application_system_test_case"

# On a phone the contest problem table collapses its columns behind a ▶
# expand control. That control used to share the first cell with the ⠿ drag
# handle, so a tap there started a drag and the row never opened — the
# Enable / Allow LLM switches and the ↑↓ arrows were out of reach
# (design 2026-12-04-phone-exam-ops). The control now has its own column.
class ContestProblemOrderPhoneTest < ApplicationSystemTestCase
  # The browser is shared by every system test: put the window back to the
  # suite's size (ApplicationSystemTestCase, 1400 x 1400) or the next test
  # runs at phone width.
  teardown { page.current_window.resize_to(1400, 1400) }

  test "on a phone-width window the expand control opens the row instead of starting a drag" do
    login("admin", "admin")
    page.current_window.resize_to(390, 844)
    visit contest_path(contests(:contest_a))
    find("button[data-bs-target='#tab-contest-problem']").click

    find("#problem_table tbody tr:first-child td.dtr-control", wait: 10).click
    assert_selector "#problem_table tr.child", wait: 5
    assert_selector "#problem_table tr.child", text: "Allow LLM"
    assert_selector "#problem_table tbody tr:first-child td.reorder-handle"
  end

  private

  def login(username, password)
    visit root_path
    fill_in "Login", with: username
    fill_in "Password", with: password
    click_on "Login"
    assert_current_path list_main_path, wait: 5
  end
end

require "application_system_test_case"

# The contest page's Users and Problems tables are built while their tab may
# be hidden, and a table measured while hidden lays out wrongly, so the first
# showing of the tab re-measures it (contest_controller#tabChange). Its
# first-time-only guard never closed — it compared instead of assigning — so
# every tab switch redrew the table (2026-12-04). With the guard closing,
# the table must still fit after the window changed size while its tab was
# hidden (a phone turned sideways); DataTables handles that itself.
class ContestTabResizeTest < ApplicationSystemTestCase
  teardown { page.current_window.resize_to(1400, 1400) }

  test "the Problems table fits again after the window changed size while its tab was hidden" do
    login("admin", "admin")
    visit contest_path(contests(:contest_a))
    problems_tab = find("button[data-bs-target='#tab-contest-problem']")
    users_tab = find("button[data-bs-target='#tab-contest-user']")

    problems_tab.click
    assert_selector "#problem_table tbody tr", minimum: 1, wait: 10
    assert_equal "yes", problems_tab["data-table-init"], "the first showing re-measures the table once"
    users_tab.click
    page.current_window.resize_to(390, 844)     # turned while Problems is hidden
    sleep 0.5
    find("button[data-bs-target='#tab-contest-problem']").click
    sleep 0.5

    widths = page.evaluate_script(<<~JS)
      (() => { const t = document.querySelector('#problem_table');
               return [t.getBoundingClientRect().width, t.parentElement.getBoundingClientRect().width]; })()
    JS
    assert_operator widths[0], :<=, widths[1] + 1, "table #{widths[0]} px wider than its box #{widths[1]} px"
    assert_selector "#problem_table tbody tr:first-child td.dtr-control", visible: true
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

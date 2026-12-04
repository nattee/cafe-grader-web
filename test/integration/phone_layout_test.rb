require "test_helper"

# Pages staff use from a phone during an exam must fit the phone's width.
# A button row that did not wrap, or a wide table, used to widen the whole
# page; the fixed nav bar stretched with it and pushed its menu button
# off-screen (design 2026-12-04-phone-exam-ops). The rendered width is
# checked with a phone-emulation probe; these pin the markup that keeps it.
class PhoneLayoutTest < ActionDispatch::IntegrationTest
  setup { sign_in_as("admin", "admin") }

  test "contest Manage, Watch and Viva check title rows wrap on narrow screens" do
    contest = contests(:contest_a)
    [contest_path(contest), view_contest_path(contest), viva_check_contest_path(contest)].each do |path|
      get path
      assert_response :success
      assert_select ".d-flex.flex-wrap.justify-content-between", { minimum: 1 }, "title row on #{path} must wrap"
    end
  end

  test "wide admin tables sit in a horizontal scroll box" do
    {
      user_admin_index_path => ".table-responsive table#main-table",
      problems_path => ".table-responsive table#main_table",
      groups_path => ".table-responsive table#group-table",
      announcements_path => ".table-responsive table",
      audit_logs_path => ".table-responsive table",
      view_contest_path(contests(:contest_a)) => ".table-responsive table#table",
    }.each do |path, selector|
      get path
      assert_response :success
      assert_select selector, { minimum: 1 }, "#{selector} missing on #{path}"
    end
  end

  test "contest Users and Problems tables are not wrapped, so their drop-downs are not clipped" do
    get contest_path(contests(:contest_a))
    assert_response :success
    assert_select "table#user_table", 1
    assert_select "table#problem_table", 1
    assert_select ".table-responsive table#user_table", 0
    assert_select ".table-responsive table#problem_table", 0
  end
end

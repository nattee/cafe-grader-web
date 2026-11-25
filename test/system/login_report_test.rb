require "application_system_test_case"

# /report/login in a real browser. The three tables are JSON-fed DataTables;
# the User cell is server-built HTML (a link to the user's stat page), so its
# column opts out of the default escaping. Until this test the link showed as
# literal "<a href=…>" text (the escape-by-default change, rev 2079, covered
# these columns too). Everything a person typed must still arrive escaped.
class LoginReportTest < ApplicationSystemTestCase
  test "the User cell is a link in all three tables and markup in a name stays text" do
    john = users(:john)
    john.update_columns(full_name: "John <b id='xss-name'>Bold</b>")
    Login.create!(user: john, ip_address: "203.0.113.1", cookie: "<i id='xss-cookie'>c</i>", success: true)
    Login.create!(user: john, attempted_login: "<u id='xss-attempt'>a&b</u>", ip_address: "203.0.113.2", success: false)

    login("admin", "admin")
    visit login_report_path
    stat = stat_user_admin_path(john)

    within("#detail-table") do
      assert_selector "a[href='#{stat}']", text: "(john)", wait: 10
      assert_text "John <b id='xss-name'>Bold</b>"
      assert_text "<i id='xss-cookie'>c</i>"
    end

    click_button "Summary"
    within("#summary-table") do
      assert_selector "a[href='#{stat}']", text: "(john)", wait: 10
      assert_text "John <b id='xss-name'>Bold</b>"
      assert_text "<i id='xss-cookie'>c</i>"
      assert_no_text "<br"
    end

    click_button "Failed attempts"
    within("#failure-table") do
      assert_selector "a[href='#{stat}']", text: "(john)", wait: 10
      assert_text "<u id='xss-attempt'>a&b</u>"   # shown once-escaped, not "&amp;"
    end

    assert_no_selector "#xss-name, #xss-cookie, #xss-attempt"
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

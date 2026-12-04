require "application_system_test_case"

# With right.bypass_agreement off, the login form has a usage-agreement
# checkbox. It used to rely on the browser's `required` bubble; a phone
# browser showed none, so Login silently did nothing. The page now says it
# itself, under the checkbox (design 2026-12-04-phone-exam-ops).
class LoginAgreementTest < ApplicationSystemTestCase
  MESSAGE = "กรุณาติ๊กยอมรับข้อตกลงการใช้งานก่อนเข้าสู่ระบบ"

  setup { set_grader_config("right.bypass_agreement", "false") }

  def fill_login
    visit root_path
    fill_in "Login", with: "admin"
    fill_in "Password", with: "admin"
  end

  test "login without ticking the agreement shows a message and stays on the login page" do
    fill_login
    assert_no_selector ".invalid-feedback", text: MESSAGE, visible: true
    click_on "Login"
    assert_selector ".invalid-feedback", text: MESSAGE, visible: true, wait: 5
    assert_equal root_path, URI(current_url).path, "the form must not have been submitted"
    assert_selector "input[type=submit][value=Login]:not([disabled])"
  end

  test "ticking the agreement clears the message and logs in" do
    fill_login
    click_on "Login"
    assert_selector ".invalid-feedback", text: MESSAGE, visible: true, wait: 5
    check "accept-agree"
    assert_no_selector ".invalid-feedback", text: MESSAGE, visible: true
    click_on "Login"
    assert_current_path list_main_path, wait: 5
  end
end

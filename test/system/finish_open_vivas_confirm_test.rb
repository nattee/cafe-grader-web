require "application_system_test_case"

# While a contest still runs for some student, "Finish open vivas" would cut
# students off mid-interview, so its confirm dialog asks for the contest name
# and the server checks it too (design 2026-12-04-phone-exam-ops). The typed
# name travels in the request body that Turbo had already built before the
# dialog opened — this test proves it arrives.
class FinishOpenVivasConfirmTest < ApplicationSystemTestCase
  setup do
    viva = Language.find_or_create_by!(name: "viva") { |l| l.pretty_name = "Viva Exam" }
    ContestProblem.create!(contest: contests(:contest_a), problem: problems(:prob_viva), number: 3, enabled: true)
    @session = Submission.create!(user: users(:james), problem: problems(:prob_viva), language: viva,
                                  status: :submitted, submitted_at: 30.minutes.ago)
    @session.viva_turns.create!(role: :assistant, status: :ok, content: "hello")
    @session.viva_turns.create!(role: :student, status: :ok, content: "answer")
  end

  test "the running-contest dialog enables Finish only for the exact contest name" do
    login("admin", "admin")
    visit contest_path(contests(:contest_a))
    click_on "Finish open vivas"
    assert_selector ".modal.show", text: "Contest contest_a is still running", wait: 5
    sleep 0.7 # fade-in

    within(".modal.show") do
      accept = find("[data-behavior=confirm-accept]")
      assert_equal "Finish now", accept.text
      assert accept.disabled?
      field = find("input.form-control")
      assert_includes %w[off none], field[:autocapitalize], "a phone keyboard must not capitalise the name"
      field.fill_in(with: "Contest_a")
      assert accept.disabled?, "the name is case-sensitive"
      field.fill_in(with: "contest_a ")
      assert_not accept.disabled?, "surrounding spaces from a phone keyboard are ignored"
    end
    page.execute_script("document.querySelector('.modal.show [data-behavior=\"confirm-accept\"]').click()")

    assert_text "Sent 1 session to grading", wait: 10
    assert_predicate @session.reload, :evaluating?
  end

  # A tap in the name box used up the dialog's one-shot backdrop listener, so
  # a later tap outside closed the dialog through Bootstrap alone: the hidden
  # dialog stayed in the page, its promise never settled and its Escape
  # listener stayed on the document (review of 2026-12-04).
  test "closing the dialog by tapping outside after typing removes it from the page" do
    login("admin", "admin")
    visit contest_path(contests(:contest_a))
    click_on "Finish open vivas"
    assert_selector ".modal.show", wait: 5
    sleep 0.7 # fade-in
    find(".modal.show input.form-control").click
    page.driver.browser.action.move_to_location(10, 700).click.perform   # the backdrop, left of the dialog
    assert_no_selector "#customConfirmModalLabel", visible: :all, wait: 5
    assert_predicate @session.reload, :submitted?

    click_on "Finish open vivas"
    assert_selector ".modal.show", wait: 5
    assert_selector "#customConfirmModalLabel", count: 1, visible: :all
    sleep 0.7 # fade-in
    find(".modal.show input.form-control").send_keys(:escape)
    assert_no_selector "#customConfirmModalLabel", visible: :all, wait: 5
    assert_predicate @session.reload, :submitted?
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

require "application_system_test_case"

# The Judge Workers card of the Graders page: register a worker, see its token
# once, pause it with a reason through the modal. (System tests run inside the
# test transaction here, so nothing is left behind.)
class JudgeWorkersSystemTest < ApplicationSystemTestCase
  test "an admin adds a worker, sees the token once, and pauses it with a reason" do
    login("admin", "admin")
    visit grader_processes_path
    within("#judge-workers") do
      fill_in "Worker name", with: "sys-worker"
      click_on "New worker"
    end
    assert_selector "#judge-worker-token code", text: /\Acjw_/, wait: 10
    assert_selector "#judge-workers tr", text: /sys-worker/, wait: 10

    visit grader_processes_path
    assert_no_selector "#judge-worker-token code", wait: 5
    assert_selector "#judge-workers tr", text: /sys-worker/, wait: 10

    within("#judge-workers tbody tr", text: "sys-worker") do
      find("button[title='Actions for this worker']").click
      click_on "Pause..."
    end
    modal = find(".modal.show", text: "Pause sys-worker", wait: 5)
    assert_selector ".modal.show", wait: 5
    within(modal) do
      assert_selector "input[name=reason]", visible: true, wait: 5
      fill_in "Reason", with: "disk replacement"
      click_on "Pause"
    end
    assert_selector "#judge-workers .judge-paused-manual", text: "Paused by admin: disk replacement", wait: 10
    assert_no_selector ".modal-backdrop", wait: 5
    assert_selector ".toast", text: "sys-worker paused", wait: 10
    assert JudgeWorker.find_by!(name: "sys-worker").paused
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

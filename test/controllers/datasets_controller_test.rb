require "test_helper"

class DatasetsControllerTest < ActionDispatch::IntegrationTest
  # `viva` Language isn't in fixtures — find_or_create_by! so this works
  # whether or not another test already seeded it within this run.
  def viva_language
    Language.find_or_create_by!(name: "viva") { |l| l.pretty_name = "Viva Exam" }
  end

  test "bulk rejudge on a mixed dataset skips viva submissions" do
    sign_in_as("admin", "admin")

    problem = problems(:prob_viva)
    dataset = Dataset.create!(problem: problem, name: "VivaMixedDS",
                               time_limit: 1.0, memory_limit: 256,
                               score_type: 0, evaluation_type: 0)

    viva_sub = Submission.create!(user: users(:john), problem: problem, language: viva_language,
                                   status: :done, points: 100, grader_comment: "viva-graded",
                                   submitted_at: Time.zone.now)

    normal_sub = Submission.create!(user: users(:james), problem: problem, language: languages(:Language_c),
                                     source: "int main(){}", status: :done, points: 50,
                                     grader_comment: "P-", submitted_at: Time.zone.now)

    assert_difference "Job.count", 1 do
      post rejudge_dataset_path(dataset)
    end
    assert_response :success

    viva_sub.reload
    assert_equal 100, viva_sub.points.to_i
    assert_equal "viva-graded", viva_sub.grader_comment
    assert_not Job.exists?(arg: viva_sub.id)

    normal_sub.reload
    assert_nil normal_sub.points
    assert_nil normal_sub.grader_comment
    assert Job.exists?(arg: normal_sub.id)
  end

  # --- network_access (admin-only) ---------------------------------------

  # A dataset on a problem that a group editor (mary) can edit.
  def editor_dataset(network_access: false)
    set_grader_config("system.use_problem_group", "true")
    group = Group.create!(name: "net_editors", enabled: true)
    GroupUser.create!(group: group, user: users(:mary), role: :editor)
    problem = problems(:prob_add)
    group.problems << problem
    problem.datasets.create!(name: "net_ds", time_limit: 1.0, memory_limit: 256,
                             score_type: 0, evaluation_type: 0, network_access: network_access)
  end

  test "admin can turn network_access on and it is audited" do
    ds = editor_dataset
    sign_in_as("admin", "admin")
    assert_difference -> { AuditLog.where(auditable: ds).count }, 1 do
      patch dataset_path(ds), params: { dataset: { network_access: "1" } }, as: :turbo_stream
    end
    assert_response :success
    assert ds.reload.network_access?
    assert AuditLog.where(auditable: ds).order(:id).last.object_changes.key?("network_access")
  end

  test "group editor cannot turn network_access on but other settings save" do
    ds = editor_dataset
    sign_in_as("mary", "mary")
    patch dataset_path(ds), params: { dataset: { network_access: "1", name: "renamed_ds" } }, as: :turbo_stream
    assert_response :success
    ds.reload
    assert_equal "renamed_ds", ds.name
    assert_not ds.network_access?
  end

  test "admin can turn network_access off" do
    ds = editor_dataset(network_access: true)
    sign_in_as("admin", "admin")
    patch dataset_path(ds), params: { dataset: { network_access: "0" } }, as: :turbo_stream
    assert_response :success
    assert_not ds.reload.network_access?
  end

  test "group editor saving other settings leaves a network dataset on" do
    ds = editor_dataset(network_access: true)
    sign_in_as("mary", "mary")
    patch dataset_path(ds), params: { dataset: { memory_limit: 128 } }, as: :turbo_stream
    assert_response :success
    ds.reload
    assert_equal 128, ds.memory_limit
    assert ds.network_access?
  end

  test "group editor cannot turn network_access off either" do
    ds = editor_dataset(network_access: true)
    sign_in_as("mary", "mary")
    patch dataset_path(ds), params: { dataset: { network_access: "0" } }, as: :turbo_stream
    assert ds.reload.network_access?
  end

  test "settings form: admin sees the checkbox, group editor only a badge when on" do
    ds = editor_dataset(network_access: true)

    sign_in_as("admin", "admin")
    get settings_dataset_path(ds), as: :turbo_stream
    assert_response :success
    assert_select "input[type=checkbox][name='dataset[network_access]']", 1
    assert_select ".hint, .form-text", text: 'Programs can make TCP/IP connections only to the addresses listed on the judge host.'
    assert_select ".badge.text-bg-warning", 0

    sign_in_as("mary", "mary")
    get settings_dataset_path(ds), as: :turbo_stream
    assert_response :success
    assert_select "input[name='dataset[network_access]']", 0
    assert_select ".badge.text-bg-warning", text: /network/

    ds.update!(network_access: false)
    get settings_dataset_path(ds), as: :turbo_stream
    assert_select ".badge.text-bg-warning", 0
  end

  test "deleting a dataset file detaches it but keeps the blob for the 24-hour hold" do
    ds = datasets(:ds_add)
    ds.data_files.attach(io: StringIO.new("data"), filename: "d.txt")
    att = ds.data_files.attachments.last
    blob = att.blob
    sign_in_as("admin", "admin")
    post file_delete_dataset_path(ds, att_id: att.id), as: :turbo_stream
    assert_response :success
    assert_not ActiveStorage::Attachment.exists?(att.id)
    assert ActiveStorage::Blob.exists?(blob.id)
    assert_equal "data", blob.download
  end
end

require 'test_helper'

class JudgePoolEnvelopeStoreTest < ActiveSupport::TestCase
  test 'every sha256 of the envelope is the file content digest and has a blob_digests row' do
    sub, ds = poolable_submission
    ds.checker.attach(io: StringIO.new("#!/bin/sh\n"), filename: 'chk')
    env = JudgePool::EnvelopeStore.build(sub, ds, priority: 3)
    refs = env.dig('dataset', 'testcases').flat_map { |t| [t['input'], t['answer']] }
    refs << env.dig('dataset', 'files', 'checker')
    assert_equal 3, env.dig('job', 'priority')
    assert_operator refs.size, :>=, 3
    refs.each do |ref|
      row = BlobDigest.find_by!(sha256: ref['sha256'])
      assert_equal Digest::SHA256.hexdigest(row.blob.download), ref['sha256']
    end
  end

  test 'a testcase without an answer file is not poolable' do
    sub, ds = poolable_submission
    ds.testcases.first.ans_file.purge
    assert_raises(JudgePool::NotPoolable) { JudgePool::EnvelopeStore.build(sub, ds.reload, priority: 0) }
  end

  test 'a dataset with no testcases builds an empty list' do
    sub, ds = poolable_submission
    ds.testcases.destroy_all
    env = JudgePool::EnvelopeStore.build(sub, ds.reload, priority: 0)
    assert_equal [], env.dig('dataset', 'testcases')
  end

  def sql_count
    n = 0
    counter = ->(*, payload) { n += 1 unless %w[SCHEMA TRANSACTION].include?(payload[:name]) || payload[:cached] }
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') { yield }
    n
  end

  test 'the number of queries does not grow with the testcases' do
    sub, ds = poolable_submission
    JudgePool::EnvelopeStore.build(sub, ds, priority: 0) # digests now exist
    before = sql_count { JudgePool::EnvelopeStore.build(sub, Dataset.find(ds.id), priority: 0) }
    3.times do |i|
      tc = ds.testcases.first.dup
      tc.num = 900 + i
      tc.code_name = "extra#{i}"
      tc.save!(validate: false)
      tc.inp_file.attach(io: StringIO.new("in#{i}"), filename: 'in.txt')
      tc.ans_file.attach(io: StringIO.new("ans#{i}"), filename: 'ans.txt')
    end
    JudgePool::EnvelopeStore.build(sub, Dataset.find(ds.id), priority: 0)
    after = sql_count { JudgePool::EnvelopeStore.build(sub, Dataset.find(ds.id), priority: 0) }
    assert_equal before, after
  end
end

module CafeJudge
  # Outcome of running one testcase. `fields` is exactly the Hash handed to
  # Evaluation#update (keys among time, memory, isolate_message, result, score,
  # result_text).
  TestcaseResult = Struct.new(:testcase_id, :isolate_status, :fields, :cpu_ms, :wall_ms, keyword_init: true)
end

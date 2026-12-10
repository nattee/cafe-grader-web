module CafeJudge
  # The directories and files of one testcase on the judge host.
  TestcasePaths = Struct.new(:input_dir, :input_file, :answer_file, :case_dir,
                             :output_dir, :output_file, :meta_file, :stderr_file,
                             keyword_init: true)
end

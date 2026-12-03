module CafeJudge
  # Where the files of one grading live on the judge host. The caller creates
  # and fills the directories; the library only reads and writes inside them.
  # `testcases` is a Hash{testcase_id => TestcasePaths}.
  Workspace = Struct.new(:source_dir, :manager_dir, :compile_dir, :compile_result_dir,
                         :run_bin_dir, :data_dir, :checker_file, :problem_dir,
                         :init_dir, :init_file, :init_config_file, :init_work_dir,
                         :testcases,
                         keyword_init: true)
end

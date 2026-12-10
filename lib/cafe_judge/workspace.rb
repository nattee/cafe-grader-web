# The directory layout the evaluator, the checker and the initializer assume
# (the legacy adapter, JudgeBase, builds it; any other host must too):
#
#   <problem_dir>/<testcase id>/input/input.txt   input_file: the input sits in a directory of
#                                                 its own (input_dir), which the evaluator
#                                                 mounts read-only as /input
#   <problem_dir>/<testcase id>/answer.txt        answer_file: beside input_dir, so the
#                                                 checker mounts that one testcase directory
#                                                 (answer_file's directory) for input and
#                                                 answer alike
#   every testcase's input_file and answer_file lie under problem_dir: the initializer
#                                                 mounts problem_dir and names them by their
#                                                 path under it
#   <submission dir>/<code name>/output/stdout.txt  output_file in output_dir, a directory the
#                                                 box's user can write; the evaluator mounts
#                                                 it as /output, the checker reads it there
#   <submission dir>/<code name>/                 case_dir: meta and stderr files, and the
#                                                 checker's own meta file
#   compile_dir, compile_result_dir, source_dir, manager_dir, run_bin_dir: one directory each,
#                                                 compile_dir writable by the box's user
#   init_dir (init_file and init_config_file in it) and init_work_dir: the dataset's own
#                                                 directories; the initializer's meta file
#                                                 goes in init_dir's parent
#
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

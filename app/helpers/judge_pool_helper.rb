module JudgePoolHelper
  # Link target of a job's timeline page.
  def job_grader_process_path_for(id)
    job_grader_processes_path(id: id.to_i)
  end
end

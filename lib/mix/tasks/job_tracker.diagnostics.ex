defmodule Mix.Tasks.JobTracker.Diagnostics do
  @moduledoc """
  Runs `job_tracker.check_env` then `job_tracker.check_schema` with the same arguments.

  Use after cloning or before deploy: validates `.env` coverage (without printing secrets)
  and audits migrations / `information_schema` columns.
  """

  use Mix.Task

  @shortdoc "Runs check_env then check_schema"

  @impl Mix.Task
  def run(args) do
    Mix.shell().info("=== job_tracker.diagnostics ===\n")
    Mix.Task.run("job_tracker.check_env", args)
    Mix.Task.run("job_tracker.check_schema", args)
    Mix.shell().info("job_tracker.diagnostics: all steps completed.\n")
  end
end

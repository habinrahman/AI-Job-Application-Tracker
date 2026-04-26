defmodule Mix.Tasks.JobTracker.SetupEnv do
  @moduledoc """
  Creates `.env` from `.env.example` when `.env` is missing.
  """

  use Mix.Task

  @shortdoc "Copies .env.example to .env if .env does not exist"

  @impl Mix.Task
  def run(_args) do
    root = File.cwd!()
    example = Path.join(root, ".env.example")
    target = Path.join(root, ".env")

    cond do
      not File.exists?(example) ->
        Mix.raise("Missing #{example}; add it from version control.")

      File.exists?(target) ->
        Mix.shell().info("#{target} already exists; leaving it unchanged.")

      true ->
        File.cp!(example, target)
        Mix.shell().info("Created #{target} from .env.example — edit DATABASE_URL and secrets.")
    end
  end
end

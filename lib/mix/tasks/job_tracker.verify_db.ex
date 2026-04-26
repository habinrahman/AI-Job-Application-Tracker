defmodule Mix.Tasks.JobTracker.VerifyDb do
  @moduledoc false
  use Mix.Task

  @shortdoc "Runs sample SQL against JobTracker.Repo to verify the database connection"

  @requirements ["app.config", "app.start"]

  @impl Mix.Task
  def run(_args) do
    case Ecto.Adapters.SQL.query(JobTracker.Repo, "select current_database(), version()", []) do
      {:ok, %{rows: [[db, version]]}} ->
        Mix.shell().info("Database OK.")
        Mix.shell().info("  current_database(): #{db}")
        Mix.shell().info("  version(): #{version}")

      other ->
        Mix.raise("Unexpected query result: #{inspect(other)}")
    end
  end
end

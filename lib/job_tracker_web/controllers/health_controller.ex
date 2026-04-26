defmodule JobTrackerWeb.HealthController do
  use JobTrackerWeb, :controller

  alias Ecto.Adapters.SQL

  def show(conn, _params) do
    repo = JobTracker.Repo

    postgres_ok =
      try do
        case SQL.query(repo, "select 1", []) do
          {:ok, %{rows: [[1]]}} -> true
          {:ok, _} -> true
          _ -> false
        end
      rescue
        _ -> false
      end

    checks = %{postgres: postgres_ok}
    ok? = Enum.all?(Map.values(checks), & &1)

    status = if(ok?, do: "ok", else: "degraded")
    code = if(ok?, do: 200, else: 503)

    conn
    |> put_status(code)
    |> json(%{
      status: status,
      service: "job_tracker",
      checks: checks
    })
  end
end

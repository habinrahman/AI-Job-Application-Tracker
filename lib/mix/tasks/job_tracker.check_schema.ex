defmodule Mix.Tasks.JobTracker.CheckSchema do
  @moduledoc """
  Audits migration files vs `schema_migrations`, Ecto migration status, and `information_schema` columns.

  Exits with status 1 if any migration is `:down`, duplicate migration versions exist on disk,
  or a required column is missing from PostgreSQL.

  Run from the project root with a working `DATABASE_URL` (same as `mix ecto.migrate`).
  """

  use Mix.Task
  import Mix.Ecto

  alias Ecto.Adapters.SQL

  @shortdoc "Compares DB schema + schema_migrations to migration files and Ecto schemas"

  @expected_columns %{
    "applications" => ~w(
      id user_id company role status applied_date source email_id inserted_at updated_at
      gmail_thread_id last_email_subject last_email_snippet job_source confidence_score
      application_type last_email_from interview_confidence_score notes
    ),
    "users" =>
      ~w(
        id email inserted_at gmail_access_token gmail_refresh_token gmail_token_expires_at
        gmail_last_synced_at
      ),
    "application_events" => ~w(id application_id event_type source created_at)
  }

  @impl true
  def run(args) do
    Mix.Task.run("app.config", args)
    load_local_dotenv()

    repos = parse_repo(args)
    repo = repos |> List.first() || Mix.raise("No Ecto repo configured")

    ensure_repo(repo, args)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)

    case Ecto.Migrator.with_repo(repo, &audit/1, mode: :temporary, pool_size: 2) do
      {:ok, :ok, _} ->
        Mix.shell().info("\njob_tracker.check_schema: OK\n")
        :ok

      {:ok, {:error, msg}, _} ->
        Mix.shell().error("\njob_tracker.check_schema: FAILED — #{msg}\n")
        exit({:shutdown, 1})

      {:error, err} ->
        Mix.raise("Could not start repo: #{inspect(err)}")
    end
  end

  defp audit(r) do
    Mix.shell().info("=== JobTracker schema / migration audit ===\n")

    with :ok <- check_duplicate_migration_versions(),
         :ok <- check_migrator_status(r),
         :ok <- check_schema_migrations_vs_files(r),
         :ok <- check_oban_table(r),
         :ok <- check_expected_columns(r) do
      :ok
    else
      {:error, msg} -> {:error, msg}
    end
  end

  defp check_duplicate_migration_versions do
    dir = Path.join(File.cwd!(), "priv/repo/migrations")

    versions =
      dir
      |> File.ls!()
      |> Enum.filter(&String.ends_with?(&1, ".exs"))
      |> Enum.reject(&(&1 == ".formatter.exs"))
      |> Enum.map(fn name ->
        case Regex.run(~r/^(\d+)_.*\.exs$/, name) do
          [_, v] -> {String.to_integer(v), name}
          _ -> nil
        end
      end)
      |> Enum.reject(&is_nil/1)

    by_v = Enum.group_by(versions, fn {v, _} -> v end, fn {_, n} -> n end)
    dups = Enum.filter(by_v, fn {_, names} -> length(names) > 1 end)

    if dups == [] do
      Mix.shell().info("Migration filenames: no duplicate version prefixes.\n")
      :ok
    else
      Mix.shell().error("DUPLICATE migration version prefixes:")
      Enum.each(dups, fn {v, names} -> Mix.shell().error("  #{v}: #{inspect(names)}") end)
      Mix.shell().info("")
      {:error, "duplicate migration version prefixes on disk"}
    end
  end

  defp check_migrator_status(r) do
    dirs = [Ecto.Migrator.migrations_path(r)]
    rows = Ecto.Migrator.migrations(r, dirs, migration_lock: false)
    {down, up} = Enum.split_with(rows, fn {st, _, _} -> st == :down end)

    Mix.shell().info("Ecto.Migrator status (#{length(up)} up, #{length(down)} down):")

    Enum.each(rows, fn {st, v, name} ->
      Mix.shell().info("  #{st}\t#{v}\t#{name}")
    end)

    Mix.shell().info("")

    if down == [] do
      :ok
    else
      Mix.shell().error("Pending migrations (run `mix ecto.migrate` or `mix dev`):")
      Enum.each(down, fn {:down, v, n} -> Mix.shell().error("  #{v}  #{n}") end)
      Mix.shell().info("")
      {:error, "pending Ecto migrations"}
    end
  end

  defp check_schema_migrations_vs_files(r) do
    {:ok, %{rows: rows}} =
      SQL.query(r, "SELECT version FROM schema_migrations ORDER BY version", [])

    db_versions =
      rows
      |> Enum.map(fn [v] -> normalize_version(v) end)
      |> MapSet.new()

    file_versions = migration_file_versions()

    pending_on_disk = MapSet.difference(file_versions, db_versions)
    orphans = MapSet.difference(db_versions, file_versions)

    if MapSet.size(pending_on_disk) > 0 do
      Mix.shell().error(
        "Versions on disk not in schema_migrations: #{inspect(Enum.sort(MapSet.to_list(pending_on_disk)))}"
      )
    end

    if MapSet.size(orphans) > 0 do
      Mix.shell().error(
        "schema_migrations rows with no local file: #{inspect(Enum.sort(MapSet.to_list(orphans)))}"
      )
    end

    cond do
      MapSet.size(pending_on_disk) > 0 ->
        {:error, "schema_migrations table is behind migration files"}

      MapSet.size(orphans) > 0 ->
        Mix.shell().error(
          "WARNING: orphan schema_migrations — resolve manually before editing migration history."
        )

        Mix.shell().info(
          "schema_migrations vs files: compared (#{MapSet.size(db_versions)} DB rows).\n"
        )

        :ok

      true ->
        Mix.shell().info("schema_migrations vs priv/repo/migrations: in sync.\n")
        :ok
    end
  end

  defp check_oban_table(r) do
    case SQL.query(
           r,
           "SELECT EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'oban_jobs')",
           []
         ) do
      {:ok, %{rows: [[true]]}} ->
        Mix.shell().info("Oban: `oban_jobs` table present.\n")
        :ok

      {:ok, %{rows: [[false]]}} ->
        Mix.shell().error(
          "Oban: `oban_jobs` table MISSING — run migrations (see 20260420150000_add_oban_jobs_table)."
        )

        {:error, "oban_jobs table missing"}

      other ->
        Mix.shell().error("Oban: could not verify oban_jobs (#{inspect(other)})")
        {:error, "oban table check failed"}
    end
  end

  defp check_expected_columns(r) do
    tables = Map.keys(@expected_columns)

    {:ok, %{rows: rows}} =
      SQL.query(
        r,
        """
        SELECT table_name, column_name
        FROM information_schema.columns
        WHERE table_schema = 'public'
          AND table_name = ANY($1::text[])
        """,
        [tables]
      )

    actual =
      rows
      |> Enum.group_by(fn [t, _] -> t end, fn [_, c] -> c end)
      |> Map.new(fn {t, cols} -> {t, MapSet.new(cols)} end)

    ok =
      Enum.reduce(@expected_columns, true, fn {table, expected}, acc ->
        got = Map.get(actual, table, MapSet.new())
        exp = MapSet.new(expected)
        missing = MapSet.difference(exp, got)
        extra = MapSet.difference(got, exp)

        if MapSet.size(missing) > 0 do
          Mix.shell().error(
            "Table `#{table}` MISSING columns: #{inspect(MapSet.to_list(missing) |> Enum.sort())}"
          )
        end

        if MapSet.size(extra) > 0 do
          Mix.shell().info(
            "Table `#{table}` extra columns (informational): #{inspect(MapSet.to_list(extra) |> Enum.sort())}"
          )
        end

        acc and MapSet.size(missing) == 0
      end)

    if ok do
      Mix.shell().info("information_schema: required columns present.\n")
      :ok
    else
      {:error, "missing required columns (see above)"}
    end
  end

  defp migration_file_versions do
    "priv/repo/migrations"
    |> Path.expand(File.cwd!())
    |> File.ls!()
    |> Enum.filter(&String.ends_with?(&1, ".exs"))
    |> Enum.reject(&(&1 == ".formatter.exs"))
    |> Enum.map(fn name ->
      case Regex.run(~r/^(\d+)_.*\.exs$/, name) do
        [_, v] -> String.to_integer(v)
        _ -> nil
      end
    end)
    |> Enum.reject(&is_nil/1)
    |> MapSet.new()
  end

  defp normalize_version(v) when is_integer(v), do: v

  defp normalize_version(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, _} -> n
      :error -> 0
    end
  end

  defp normalize_version(v) do
    cond do
      is_integer(v) ->
        v

      match?(%Decimal{}, v) ->
        Decimal.to_integer(v)

      true ->
        case Integer.parse(to_string(v)) do
          {n, _} -> n
          :error -> 0
        end
    end
  end

  defp load_local_dotenv do
    if Mix.env() in [:dev, :test] do
      root = Mix.Project.project_file() |> Path.dirname()

      vars =
        Dotenvy.source!([
          Path.join(root, ".env"),
          Path.join(root, ".env.#{Mix.env()}"),
          Path.join(root, ".env.local"),
          System.get_env()
        ])

      JobTracker.DotenvExport.put_os_env(vars)
    end
  end
end

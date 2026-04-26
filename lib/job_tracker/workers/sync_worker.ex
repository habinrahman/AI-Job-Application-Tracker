defmodule JobTracker.Workers.SyncWorker do
  @moduledoc """
  Periodically syncs Gmail-derived job applications for users with Gmail OAuth.

  Scheduled every **30 minutes** via `Oban.Plugins.Cron` (see `config/config.exs`).

  * With **no args** (cron): loads all users with `gmail_refresh_token` and runs
    `JobTracker.Applications.sync_applications/1` for each.
  * With `%{"user_id" => id}`: syncs a single user (manual enqueue / testing).
  """

  use Oban.Worker, queue: :default, max_attempts: 3

  import Ecto.Query

  alias JobTracker.Applications
  alias JobTracker.Repo
  alias JobTracker.Users.User

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    case user_id_arg(args) do
      nil -> sync_all_with_gmail()
      uid -> sync_one(uid)
    end

    :ok
  end

  defp user_id_arg(args) when is_map(args) do
    args["user_id"] || args[:user_id]
  end

  defp sync_one(user_id) do
    case Repo.get(User, user_id) do
      %User{} = user ->
        run_sync(user)

      nil ->
        Logger.warning("[SyncWorker] unknown user_id=#{inspect(user_id)}")
    end
  end

  defp sync_all_with_gmail do
    from(u in User, where: not is_nil(u.gmail_refresh_token), select: u)
    |> Repo.all()
    |> Enum.each(&run_sync/1)
  end

  defp run_sync(%User{id: id} = user) do
    case Applications.sync_applications(user) do
      {:ok, stats} ->
        Logger.info("[SyncWorker] user=#{id} #{inspect(stats)}")

      {:error, reason} ->
        Logger.warning("[SyncWorker] user=#{id} sync failed: #{inspect(reason)}")
    end
  end
end

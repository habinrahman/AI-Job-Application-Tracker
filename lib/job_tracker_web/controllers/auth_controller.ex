defmodule JobTrackerWeb.AuthController do
  use JobTrackerWeb, :controller

  plug Ueberauth

  alias JobTracker.Accounts
  alias JobTracker.Applications

  require Logger

  def delete(conn, _params) do
    conn
    |> configure_session(drop: true)
    |> put_flash(:info, "Signed out.")
    |> redirect(to: ~p"/")
  end

  @doc """
  Visited after Ueberauth runs the request phase (redirect to Google).
  """
  def request(conn, _params), do: conn

  def callback(conn, _params) do
    case {conn.assigns[:ueberauth_failure], conn.assigns[:ueberauth_auth]} do
      {%Ueberauth.Failure{} = failure, _} ->
        message =
          failure.errors
          |> Enum.map_join("; ", fn e -> "#{e.message_key}: #{e.message}" end)

        conn
        |> put_flash(:error, "Google sign-in failed: #{message}")
        |> redirect(to: ~p"/")

      {_, %Ueberauth.Auth{} = auth} ->
        case auth.info.email do
          email when is_binary(email) and email != "" ->
            with {:ok, user} <- Accounts.get_or_create_user_by_email(email),
                 {:ok, user} <- Accounts.update_user_google_oauth(user, auth) do
              return_to = safe_return_path(get_session(conn, :return_to))

              conn =
                conn
                |> configure_session(renew: true)
                |> put_session(:user_id, user.id)
                |> put_session(:user_email, user.email)
                |> delete_session(:return_to)

              Logger.info("[auth] triggering gmail sync user_id=#{user.id}")

              Task.start(fn ->
                case Applications.sync_applications(user) do
                  {:ok, stats} ->
                    Logger.info("[auth] gmail sync ok user_id=#{user.id} stats=#{inspect(stats)}")

                  {:error, reason} ->
                    Logger.warning(
                      "[auth] gmail sync failed user_id=#{user.id} reason=#{inspect(reason)}"
                    )
                end
              end)

              conn =
                put_flash(conn, :info, "Signed in. Syncing your job applications from Gmail…")

              redirect(conn, to: return_to)
            else
              {:error, %Ecto.Changeset{} = changeset} ->
                conn
                |> put_flash(:error, format_changeset_errors(changeset))
                |> redirect(to: ~p"/")

              other ->
                conn
                |> put_flash(:error, "Sign-in could not be completed (#{inspect(other)}).")
                |> redirect(to: ~p"/")
            end

          _ ->
            conn
            |> put_flash(:error, "Google did not return an email for this account.")
            |> redirect(to: ~p"/")
        end

      _ ->
        conn
        |> put_flash(:error, "Unexpected authentication response.")
        |> redirect(to: ~p"/")
    end
  end

  defp safe_return_path(nil), do: ~p"/dashboard"

  defp safe_return_path(path) when is_binary(path) do
    if String.starts_with?(path, "/") and not String.starts_with?(path, "//") do
      path
    else
      ~p"/dashboard"
    end
  end

  defp safe_return_path(_), do: ~p"/dashboard"

  defp format_changeset_errors(changeset) do
    Enum.map_join(changeset.errors, "; ", fn {field, {msg, _}} -> "#{field}: #{msg}" end)
  end
end

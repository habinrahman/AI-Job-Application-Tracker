defmodule JobTracker.Accounts do
  @moduledoc false

  alias Ecto.Changeset
  alias JobTracker.Repo
  alias JobTracker.Users.User

  def get_user!(id), do: Repo.get!(User, id)

  def get_user_by_email(email) when is_binary(email) do
    Repo.get_by(User, email: email)
  end

  def create_user(attrs \\ %{}) do
    %User{}
    |> User.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Returns an existing user or inserts one by email (e.g. after Google OAuth).
  """
  def get_or_create_user_by_email(email) when is_binary(email) do
    case get_user_by_email(email) do
      %User{} = user ->
        {:ok, user}

      nil ->
        create_user(%{email: email})
    end
  end

  @doc """
  Persists Gmail-related OAuth tokens from Überauth. Keeps an existing refresh
  token when Google omits it on subsequent logins.
  """
  def update_user_google_oauth(%User{} = user, %Ueberauth.Auth{credentials: creds}) do
    attrs = %{
      gmail_access_token: creds.token,
      gmail_token_expires_at: credentials_expires_at(creds)
    }

    attrs =
      if creds.refresh_token do
        Map.put(attrs, :gmail_refresh_token, creds.refresh_token)
      else
        attrs
      end

    user
    |> User.google_oauth_changeset(attrs)
    |> Repo.update()
  end

  defp credentials_expires_at(%Ueberauth.Auth.Credentials{expires_at: ts})
       when is_integer(ts) and ts > 0 do
    DateTime.from_unix!(ts)
  end

  defp credentials_expires_at(_), do: nil

  @doc false
  def persist_gmail_token_refresh(%User{} = user, access_token, %DateTime{} = expires_at) do
    user
    |> User.gmail_access_refresh_changeset(%{
      gmail_access_token: access_token,
      gmail_token_expires_at: expires_at
    })
    |> Repo.update()
  end

  @doc """
  Records when a full Gmail → applications sync finished successfully for `user`.
  """
  def touch_gmail_last_synced_at(%User{} = user) do
    user
    |> Changeset.change(%{gmail_last_synced_at: DateTime.utc_now() |> DateTime.truncate(:second)})
    |> Repo.update()
  end
end

defmodule JobTracker.Users.User do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "users" do
    field :email, :string
    field :gmail_access_token, :string
    field :gmail_refresh_token, :string
    field :gmail_token_expires_at, :utc_datetime
    field :gmail_last_synced_at, :utc_datetime

    has_many :applications, JobTracker.Applications.Application

    timestamps(updated_at: false, type: :utc_datetime)
  end

  @doc false
  def changeset(user, attrs) do
    user
    |> cast(attrs, [:email])
    |> validate_required([:email])
    |> validate_format(:email, ~r/^[^\s]+@[^\s]+$/, message: "must be a valid email")
    |> unique_constraint(:email)
  end

  @doc false
  def google_oauth_changeset(user, attrs) do
    user
    |> cast(attrs, [:gmail_access_token, :gmail_refresh_token, :gmail_token_expires_at])
    |> validate_required([:gmail_access_token])
  end

  @doc false
  def gmail_access_refresh_changeset(user, attrs) do
    user
    |> cast(attrs, [:gmail_access_token, :gmail_token_expires_at])
    |> validate_required([:gmail_access_token, :gmail_token_expires_at])
  end
end

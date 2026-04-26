defmodule JobTracker.Applications.ApplicationEvent do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @sources ~w(gmail manual)

  schema "application_events" do
    field :event_type, :string
    field :source, :string

    belongs_to :application, JobTracker.Applications.Application

    timestamps(inserted_at: :created_at, updated_at: false, type: :utc_datetime)
  end

  def changeset(event, attrs) do
    event
    |> cast(attrs, [:application_id, :event_type, :source, :created_at])
    |> validate_required([:application_id, :event_type, :source, :created_at])
    |> validate_inclusion(:source, @sources)
    |> foreign_key_constraint(:application_id)
    |> unique_constraint([:application_id, :event_type, :source, :created_at],
      name: :application_events_dedupe_unique
    )
  end
end

defmodule JobTracker.Applications.Application do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @sources ~w(gmail sent manual)

  @application_types ~w(real_application maybe_application job_alert newsletter noise)

  @manual_statuses ~w(
    applied
    screening
    interview
    assessment
    take_home
    offer
    accepted
    rejected
    withdrawn
  )

  def manual_status_options, do: @manual_statuses

  @doc "Pairs `{label, value}` for HTML selects."
  def manual_status_select_options do
    Enum.map(@manual_statuses, fn value ->
      {human_status_label(value), value}
    end)
  end

  defp human_status_label("take_home"), do: "Take home"
  defp human_status_label("screening"), do: "Screening"

  defp human_status_label(other) do
    other
    |> String.replace("_", " ")
    |> String.split(" ")
    |> Enum.map(&String.capitalize/1)
    |> Enum.join(" ")
  end

  schema "applications" do
    field :company, :string
    field :role, :string
    field :status, :string, default: "applied"
    field :applied_date, :date
    field :source, :string
    field :job_source, :string
    field :email_id, :string
    field :gmail_thread_id, :string
    field :last_email_from, :string
    field :last_email_subject, :string
    field :last_email_snippet, :string
    field :confidence_score, :integer
    field :interview_confidence_score, :integer
    field :application_type, :string
    field :notes, :string

    belongs_to :user, JobTracker.Users.User
    has_many :events, JobTracker.Applications.ApplicationEvent

    timestamps(type: :utc_datetime)
  end

  @doc false
  def notes_changeset(application, attrs) do
    application
    |> cast(attrs, [:notes])
    |> validate_length(:notes, max: 10_000)
  end

  @doc false
  def changeset(application, attrs) do
    application
    |> cast(attrs, [
      :user_id,
      :company,
      :role,
      :status,
      :applied_date,
      :source,
      :job_source,
      :email_id,
      :gmail_thread_id,
      :last_email_from,
      :last_email_subject,
      :last_email_snippet,
      :confidence_score,
      :interview_confidence_score,
      :application_type,
      :notes
    ])
    |> validate_required([:user_id, :company, :role, :source])
    |> validate_inclusion(:source, @sources)
    |> validate_inclusion(:application_type, @application_types)
    |> foreign_key_constraint(:user_id)
    |> unique_constraint(:email_id, name: :applications_email_id_unique)
    |> unique_constraint([:user_id, :gmail_thread_id],
      name: :applications_user_gmail_thread_unique
    )
  end

  @doc """
  Changeset for user-entered rows (`source: "manual"`). Omits `email_id` (optional for Gmail only).
  """
  def manual_changeset(application, attrs) do
    application
    |> cast(attrs, [:user_id, :company, :role, :status, :applied_date, :job_source])
    |> put_change(:application_type, "real_application")
    |> validate_required([:user_id, :company, :role, :status])
    |> validate_length(:company, min: 1, max: 200)
    |> validate_length(:role, min: 1, max: 200)
    |> validate_inclusion(:status, @manual_statuses)
    |> put_change(:source, "manual")
    |> foreign_key_constraint(:user_id)
  end
end

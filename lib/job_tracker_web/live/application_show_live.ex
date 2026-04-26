defmodule JobTrackerWeb.ApplicationShowLive do
  use JobTrackerWeb, :live_view

  import Ecto.Query

  alias JobTracker.Applications
  alias JobTracker.Applications.Application, as: JobApplication
  alias JobTracker.Applications.ApplicationEvent
  alias JobTracker.Repo

  @event_type_options [
    {"Applied", "applied"},
    {"Sent", "sent"},
    {"Called HR", "called_hr"},
    {"Referral", "referral"},
    {"Applied offline", "applied_offline"},
    {"Assessment", "assessment"},
    {"Interview", "interview"},
    {"Offer", "offer"},
    {"Rejected", "rejected"}
  ]

  @impl true
  def mount(%{"id" => id}, session, socket) do
    user_id = session_user_id(session)
    user_email = session["user_email"] || session[:user_email]

    socket =
      socket
      |> assign(:page_title, "Application")
      |> assign(:current_user_id, user_id)
      |> assign(:current_user_email, user_email)
      |> assign(:application, nil)
      |> assign(:events, [])
      |> assign(:event_form, fresh_event_form())
      |> assign(:event_type_options, @event_type_options)
      |> assign(:app_id, id)
      |> assign(:notes_form, to_form(%{"notes" => ""}, as: :notes))

    {:ok, load(socket)}
  end

  @impl true
  def handle_event("notes:save", params, socket) do
    body =
      params
      |> Map.get("notes", %{})
      |> Map.get("notes", "")
      |> to_string()

    user_id = socket.assigns.current_user_id
    app_id = socket.assigns.app_id

    case Applications.update_application_notes(user_id, app_id, body) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "Notes saved.")
         |> load()}

      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, assign(socket, :notes_form, to_form(cs, as: :notes))}

      _ ->
        {:noreply, put_flash(socket, :error, "Could not save notes.")}
    end
  end

  @impl true
  def handle_event("add_event", %{"event" => params}, socket) do
    user_id = socket.assigns.current_user_id
    app_id = socket.assigns.app_id

    case Applications.create_manual_event(user_id, app_id, params) do
      {:ok, _ev} ->
        {:noreply,
         socket
         |> put_flash(:info, "Event added.")
         |> assign(:event_form, fresh_event_form())
         |> load()}

      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, assign(socket, :event_form, to_form(cs, as: :event))}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Application not found.")}

      _ ->
        {:noreply, put_flash(socket, :error, "Could not add event.")}
    end
  end

  defp load(socket) do
    user_id = socket.assigns.current_user_id
    app_id = socket.assigns.app_id

    app =
      Repo.get_by(JobApplication, id: app_id, user_id: user_id)

    events =
      from(e in ApplicationEvent,
        where: e.application_id == ^app_id,
        order_by: [desc: e.created_at]
      )
      |> Repo.all()

    notes = if(app, do: app.notes || "", else: "")

    socket
    |> assign(:application, app)
    |> assign(:events, events)
    |> assign(:notes_form, to_form(%{"notes" => notes}, as: :notes))
  end

  defp fresh_event_form do
    to_form(%{"event_type" => "called_hr"}, as: :event)
  end

  defp session_user_id(session) do
    id = Map.get(session, "user_id") || Map.get(session, :user_id)
    if is_binary(id) and id != "", do: id, else: nil
  end

  defp human_event_type(type) do
    type
    |> to_string()
    |> String.replace("_", " ")
    |> String.split(" ")
    |> Enum.map(&String.capitalize/1)
    |> Enum.join(" ")
  end

  defp format_dt(nil), do: "—"
  defp format_dt(%DateTime{} = dt), do: Calendar.strftime(dt, "%b %-d, %Y · %H:%M")

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.flash_group flash={@flash} />
    <div class="min-h-screen bg-base-200/40">
      <div class="border-b border-base-300 bg-base-100 shadow-sm">
        <div class="mx-auto max-w-3xl px-4 py-4 flex items-center justify-between gap-3">
          <div class="flex items-center gap-3 min-w-0">
            <.link navigate={~p"/dashboard"} class="btn btn-ghost btn-sm">← Dashboard</.link>
            <div class="min-w-0">
              <h1 class="text-lg font-semibold tracking-tight truncate">
                {if @application,
                  do: "#{@application.company} · #{@application.role}",
                  else: "Application"}
              </h1>
              
              <p :if={@application} class="text-xs text-base-content/60 mt-0.5">
                Current status:
                <span class="font-medium text-base-content">{@application.status}</span>
              </p>
            </div>
          </div>
          
          <span :if={@current_user_email} class="text-sm text-base-content/70 truncate max-w-[14rem]">
            {@current_user_email}
          </span>
        </div>
      </div>
      
      <div class="mx-auto max-w-3xl px-4 py-8 space-y-6">
        <div :if={@application == nil} class="alert alert-warning shadow-sm">
          <.icon name="hero-exclamation-triangle" class="size-5 shrink-0" />
          <div>
            <p class="font-medium">Application not found</p>
            
            <p class="text-sm opacity-90 mt-1">It may have been deleted or you don’t have access.</p>
          </div>
        </div>
        
        <div :if={@application} class="grid gap-6">
          <div class="card bg-base-100 border border-base-300 shadow-sm">
            <div class="card-body gap-4">
              <h2 class="card-title text-base">Notes</h2>
              
              <.form for={@notes_form} id="notes-form" phx-submit="notes:save" class="space-y-3">
                <.input
                  field={@notes_form[:notes]}
                  type="textarea"
                  label="Private notes"
                  placeholder="Follow-ups, recruiter names, links…"
                />
                <div class="card-actions justify-end">
                  <.button type="submit" class="btn btn-primary btn-sm">Save notes</.button>
                </div>
              </.form>
            </div>
          </div>
          
          <div class="card bg-base-100 border border-base-300 shadow-sm">
            <div class="card-body gap-4">
              <h2 class="card-title text-base">Add event</h2>
              
              <.form for={@event_form} id="event-form" phx-submit="add_event" class="space-y-4">
                <.input
                  field={@event_form[:event_type]}
                  type="select"
                  label="Event type"
                  options={@event_type_options}
                  required
                />
                <div class="card-actions justify-end pt-2">
                  <.button type="submit" class="btn btn-primary">Add</.button>
                </div>
              </.form>
            </div>
          </div>
          
          <div class="card bg-base-100 border border-base-300 shadow-sm">
            <div class="card-body gap-3">
              <h2 class="card-title text-base">Timeline</h2>
              
              <div :if={@events == []} class="text-sm text-base-content/60">No events yet.</div>
              
              <ul :if={@events != []} class="space-y-2">
                <li :for={e <- @events} id={"event-#{e.id}"} class="flex items-start gap-3">
                  <span class="mt-1 size-2 rounded-full bg-primary/60" />
                  <div class="min-w-0">
                    <p class="text-sm font-medium">{human_event_type(e.event_type)}</p>
                    
                    <p class="text-xs text-base-content/60">{format_dt(e.created_at)} · {e.source}</p>
                  </div>
                </li>
              </ul>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end
end

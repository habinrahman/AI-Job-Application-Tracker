defmodule JobTrackerWeb.ApplicationNewLive do
  use JobTrackerWeb, :live_view

  alias JobTracker.Applications
  alias JobTracker.Applications.Application, as: JobApplication

  @job_source_options ["LinkedIn", "Naukri", "Referral", "Other"]

  @impl true
  def mount(_params, session, socket) do
    user_id = session_user_id(session)
    user_email = session["user_email"] || session[:user_email]

    {:ok,
     socket
     |> assign(:page_title, "Add application")
     |> assign(:current_user_id, user_id)
     |> assign(:current_user_email, user_email)
     |> assign(:manual_form, fresh_manual_form())
     |> assign(:job_source_options, @job_source_options)
     |> assign(:status_select_options, JobApplication.manual_status_select_options())}
  end

  @impl true
  def handle_event("save_application", %{"manual" => manual_params}, socket) do
    user_id = socket.assigns.current_user_id

    if is_nil(user_id) do
      {:noreply,
       socket
       |> put_flash(:error, "Sign in with Google to add applications.")
       |> push_navigate(to: ~p"/")}
    else
      case Applications.create_manual_application(user_id, manual_params) do
        {:ok, _app} ->
          {:noreply,
           socket
           |> put_flash(:info, "Application added.")
           |> push_navigate(to: ~p"/dashboard")}

        {:error, %Ecto.Changeset{} = cs} ->
          {:noreply, assign(socket, :manual_form, to_form(cs, as: :manual))}
      end
    end
  end

  def handle_event("save_application", _, socket) do
    {:noreply, put_flash(socket, :error, "Something went wrong with the form. Please try again.")}
  end

  defp session_user_id(session) do
    id = Map.get(session, "user_id") || Map.get(session, :user_id)
    if is_binary(id) and id != "", do: id, else: nil
  end

  defp fresh_manual_form do
    to_form(
      %{
        "company" => "",
        "role" => "",
        "job_source" => "LinkedIn",
        "applied_date" => "",
        "status" => "applied"
      },
      as: :manual
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.flash_group flash={@flash} />
    <div class="min-h-screen bg-base-200/40">
      <div class="border-b border-base-300 bg-base-100 shadow-sm">
        <div class="mx-auto max-w-2xl px-4 py-4 flex items-center justify-between gap-3">
          <div class="flex items-center gap-3">
            <.link navigate={~p"/dashboard"} class="btn btn-ghost btn-sm">← Dashboard</.link>
            <h1 class="text-lg font-semibold tracking-tight">Add application</h1>
          </div>
          
          <span :if={@current_user_email} class="text-sm text-base-content/70 truncate max-w-[14rem]">
            {@current_user_email}
          </span>
        </div>
      </div>
      
      <div class="mx-auto max-w-2xl px-4 py-8">
        <div :if={@current_user_id == nil} class="alert alert-warning shadow-sm">
          <.icon name="hero-exclamation-triangle" class="size-5 shrink-0" />
          <div>
            <p class="font-medium">Sign in to add applications</p>
            
            <p class="text-sm opacity-90 mt-1">Use Google sign-in, then come back here.</p>
             <.link navigate={~p"/"} class="btn btn-primary btn-sm mt-3">Go to sign in</.link>
          </div>
        </div>
        
        <div :if={@current_user_id} class="card bg-base-100 border border-base-300 shadow-sm">
          <div class="card-body gap-4">
            <.form
              for={@manual_form}
              id="manual-application-form"
              phx-submit="save_application"
              class="space-y-4"
            >
              <.input field={@manual_form[:company]} type="text" label="Company" required />
              <.input field={@manual_form[:role]} type="text" label="Role" required />
              <.input
                field={@manual_form[:job_source]}
                type="select"
                label="Source"
                options={Enum.map(@job_source_options, &{&1, &1})}
              /> <.input field={@manual_form[:applied_date]} type="date" label="Applied date" />
              <.input
                field={@manual_form[:status]}
                type="select"
                label="Status"
                options={@status_select_options}
                required
              />
              <div class="card-actions justify-end pt-2">
                <.button type="submit" class="btn btn-primary w-full sm:w-auto">Save</.button>
              </div>
            </.form>
          </div>
        </div>
      </div>
    </div>
    """
  end
end

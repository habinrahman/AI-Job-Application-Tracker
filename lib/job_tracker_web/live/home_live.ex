defmodule JobTrackerWeb.HomeLive do
  use JobTrackerWeb, :live_view

  @impl true
  def mount(_params, session, socket) do
    user_id = Map.get(session, "user_id") || Map.get(session, :user_id)
    user_email = Map.get(session, "user_email") || Map.get(session, :user_email)

    user_id = if is_binary(user_id) and user_id != "", do: user_id, else: nil

    {:ok,
     socket
     |> assign(:page_title, "Job Tracker")
     |> assign(:current_user_id, user_id)
     |> assign(:current_user_email, user_email)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.flash_group flash={@flash} />
    <div class="min-h-screen bg-base-200/30">
      <header class="border-b border-base-300 bg-base-100 shadow-sm">
        <div class="mx-auto max-w-2xl px-4 py-3 flex flex-wrap items-center justify-between gap-3">
          <span class="text-sm font-semibold text-base-content/80">Job Tracker</span>
          <nav class="flex flex-wrap items-center gap-2">
            <.link navigate={~p"/dashboard"} class="btn btn-ghost btn-sm">Dashboard</.link>
            <.link
              :if={@current_user_id}
              href={~p"/auth/logout"}
              method="delete"
              class="btn btn-outline btn-sm"
            >
              Log out
            </.link>
          </nav>
        </div>
      </header>
      
      <div class="mx-auto max-w-2xl px-4 py-14 sm:py-20">
        <h1 class="text-3xl font-bold tracking-tight">Job Tracker</h1>
        
        <p :if={@current_user_email} class="mt-3 text-sm text-base-content/70">
          Signed in as <span class="font-medium text-base-content">{@current_user_email}</span>
        </p>
        
        <p class="mt-4 text-base-content/80">
          Track applications and interviews in one place. Open the dashboard to add entries or review synced Gmail applications.
        </p>
        
        <p class="mt-6 text-sm text-base-content/60">
          PostgreSQL is configured via Ecto; point <code class="text-sm">DATABASE_URL</code>
          at Supabase when you are ready.
        </p>
        
        <div class="mt-8 flex flex-wrap gap-3">
          <.link navigate={~p"/dashboard"} class="btn btn-primary">Open dashboard</.link>
          <a :if={@current_user_id == nil} href="/auth/google" class="btn btn-outline btn-primary">
            Sign in with Google
          </a>
        </div>
      </div>
    </div>
    """
  end
end

defmodule JobTrackerWeb.DashboardLive do
  use JobTrackerWeb, :live_view

  alias JobTracker.Applications
  alias JobTracker.Applications.ApplicationGrouping
  alias JobTracker.Repo
  alias JobTracker.Users.User

  alias Phoenix.LiveView.JS

  @filters [
    {"All", nil},
    {"Applied", "applied"},
    {"Interview", "interview"},
    {"Rejected", "rejected"}
  ]

  @status_options [
    {"Applied", "applied"},
    {"Assessment", "assessment"},
    {"Interview", "interview"},
    {"Offer", "offer"},
    {"Rejected", "rejected"}
  ]

  @impl true
  def mount(_params, session, socket) do
    user_id = session_user_id(session)
    user_email = session["user_email"] || session[:user_email]

    socket =
      socket
      |> assign(:page_title, "Applications")
      |> assign(:current_user_id, user_id)
      |> assign(:current_user_email, user_email)
      |> assign(:filters, @filters)
      |> assign(:status_options, @status_options)
      |> assign(:filter_status, nil)
      |> assign(:show_all_types, false)
      |> assign(:debug_types, false)
      |> assign(:high_only, false)
      |> assign(:total_count, 0)
      |> assign(:summary_counts, %{
        total: 0,
        interviews: 0,
        offers: 0,
        rejections: 0,
        assessments: 0
      })
      |> assign(:coverage_counts, %{gmail: 0, manual: 0})
      |> assign(:applications, [])
      |> assign(:application_groups, [])
      |> assign(:dashboard_view, :grouped)
      |> assign(:expanded_group_ids, MapSet.new())
      |> assign(:raw_row_count, 0)
      |> assign(:has_any_rows, false)
      |> assign(:editing_id, nil)
      |> assign(:edit_form, to_form(%{"company" => "", "role" => ""}, as: :edit))
      |> assign(:gmail_last_synced_at, nil)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    user_id = socket.assigns.current_user_id
    filter = normalize_filter(params["status"])
    high_only = truthy?(params["high_only"])
    show_all_types = params["app_type"] == "all"
    debug_types = params["debug_types"] == "1"
    dashboard_view = parse_dashboard_view(params["view"])
    min_confidence = if high_only, do: 80, else: nil

    type_opt =
      cond do
        show_all_types -> :all
        debug_types -> :seeker_debug
        true -> :seeker
      end

    apps =
      Applications.list_applications(
        user_id: user_id,
        status: filter,
        min_confidence: min_confidence,
        application_type: type_opt
      )

    total =
      Applications.count_applications(
        user_id: user_id,
        status: filter,
        min_confidence: min_confidence,
        application_type: type_opt
      )

    groups =
      if dashboard_view == :grouped do
        Applications.visible_application_groups(apps)
      else
        []
      end

    table_total =
      if dashboard_view == :grouped, do: length(groups), else: total

    summary =
      if dashboard_view == :grouped do
        ApplicationGrouping.dashboard_summary_counts(groups)
      else
        Applications.dashboard_summary_counts(user_id, application_type: type_opt)
      end

    coverage =
      Applications.dashboard_coverage_counts(user_id,
        status: filter,
        min_confidence: min_confidence,
        application_type: type_opt
      )

    has_any_rows = Applications.count_applications(user_id: user_id, application_type: :all) > 0

    last_sync = gmail_last_synced_at_for(user_id)

    {:noreply,
     socket
     |> assign(:filter_status, filter)
     |> assign(:show_all_types, show_all_types)
     |> assign(:debug_types, debug_types)
     |> assign(:high_only, high_only)
     |> assign(:dashboard_view, dashboard_view)
     |> assign(:applications, apps)
     |> assign(:application_groups, groups)
     |> assign(:raw_row_count, length(apps))
     |> assign(:total_count, table_total)
     |> assign(:summary_counts, summary)
     |> assign(:coverage_counts, coverage)
     |> assign(:has_any_rows, has_any_rows)
     |> assign(:expanded_group_ids, MapSet.new())
     |> assign(:editing_id, nil)
     |> assign(:gmail_last_synced_at, last_sync)}
  end

  @impl true
  def handle_event("edit:start", %{"id" => id}, socket) do
    app = Enum.find(socket.assigns.applications, &(&1.id == id))

    form =
      to_form(
        %{
          "company" => if(app, do: app.company, else: ""),
          "role" => if(app, do: app.role, else: "")
        },
        as: :edit
      )

    {:noreply, socket |> assign(:editing_id, id) |> assign(:edit_form, form)}
  end

  def handle_event("edit:cancel", _params, socket) do
    {:noreply, assign(socket, :editing_id, nil)}
  end

  def handle_event("edit:save", %{"id" => id, "edit" => params}, socket) do
    user_id = socket.assigns.current_user_id

    case Applications.update_application_details(user_id, id, params) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "Saved.")
         |> assign(:editing_id, nil)
         |> reload_table()}

      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, assign(socket, :edit_form, to_form(cs, as: :edit))}

      _ ->
        {:noreply, put_flash(socket, :error, "Could not save changes.")}
    end
  end

  def handle_event("edit:save", %{"_id" => id, "edit" => params}, socket) do
    handle_event("edit:save", %{"id" => id, "edit" => params}, socket)
  end

  def handle_event("gmail:sync_now", _params, socket) do
    user_id = socket.assigns.current_user_id

    case user_id do
      id when is_binary(id) and id != "" ->
        case Repo.get(User, id) do
          %User{} = user ->
            _ =
              Task.start(fn ->
                _ = Applications.sync_applications(user)
              end)

            {:noreply,
             put_flash(
               socket,
               :info,
               "Gmail sync started in the background. Refresh in a minute for new rows; last sync time updates when it finishes."
             )}

          _ ->
            {:noreply, put_flash(socket, :error, "Could not load your profile.")}
        end

      _ ->
        {:noreply, put_flash(socket, :error, "Sign in to sync.")}
    end
  end

  def handle_event("status:change", %{"id" => id, "status" => status}, socket) do
    user_id = socket.assigns.current_user_id

    case Applications.update_application_status(user_id, id, status) do
      {:ok, _} -> {:noreply, socket |> put_flash(:info, "Status updated.") |> reload_table()}
      _ -> {:noreply, put_flash(socket, :error, "Could not update status.")}
    end
  end

  def handle_event("group:toggle", %{"id" => id}, socket) do
    expanded = socket.assigns.expanded_group_ids

    expanded =
      if MapSet.member?(expanded, id) do
        MapSet.delete(expanded, id)
      else
        MapSet.put(expanded, id)
      end

    {:noreply, assign(socket, :expanded_group_ids, expanded)}
  end

  defp reload_table(socket) do
    user_id = socket.assigns.current_user_id
    filter = socket.assigns.filter_status
    min_confidence = if socket.assigns.high_only, do: 80, else: nil

    type_opt =
      cond do
        socket.assigns.show_all_types -> :all
        socket.assigns.debug_types -> :seeker_debug
        true -> :seeker
      end

    dashboard_view = socket.assigns.dashboard_view

    apps =
      Applications.list_applications(
        user_id: user_id,
        status: filter,
        min_confidence: min_confidence,
        application_type: type_opt
      )

    total =
      Applications.count_applications(
        user_id: user_id,
        status: filter,
        min_confidence: min_confidence,
        application_type: type_opt
      )

    groups =
      if dashboard_view == :grouped do
        Applications.visible_application_groups(apps)
      else
        []
      end

    table_total =
      if dashboard_view == :grouped, do: length(groups), else: total

    coverage =
      Applications.dashboard_coverage_counts(user_id,
        status: filter,
        min_confidence: min_confidence,
        application_type: type_opt
      )

    summary =
      if dashboard_view == :grouped do
        ApplicationGrouping.dashboard_summary_counts(groups)
      else
        Applications.dashboard_summary_counts(user_id, application_type: type_opt)
      end

    has_any_rows = Applications.count_applications(user_id: user_id, application_type: :all) > 0

    last_sync = gmail_last_synced_at_for(user_id)

    socket
    |> assign(:applications, apps)
    |> assign(:application_groups, groups)
    |> assign(:raw_row_count, length(apps))
    |> assign(:total_count, table_total)
    |> assign(:summary_counts, summary)
    |> assign(:coverage_counts, coverage)
    |> assign(:has_any_rows, has_any_rows)
    |> assign(:gmail_last_synced_at, last_sync)
  end

  defp gmail_last_synced_at_for(nil), do: nil

  defp gmail_last_synced_at_for(user_id) when is_binary(user_id) and user_id != "" do
    case Repo.get(User, user_id) do
      %User{gmail_last_synced_at: at} -> at
      _ -> nil
    end
  end

  defp gmail_last_synced_at_for(_), do: nil

  defp session_user_id(session) do
    id = Map.get(session, "user_id") || Map.get(session, :user_id)
    if is_binary(id) and id != "", do: id, else: nil
  end

  defp normalize_filter(nil), do: nil
  defp normalize_filter(""), do: nil
  defp normalize_filter("all"), do: nil
  defp normalize_filter(s) when s in ["applied", "interview", "rejected"], do: s
  defp normalize_filter(_), do: nil

  defp truthy?(v) when v in ["1", "true", true, 1], do: true
  defp truthy?(_), do: false

  defp dashboard_patch(status, high_only, show_all_types, view, debug_types) do
    params =
      []
      |> maybe_put(:status, status)
      |> maybe_put(:high_only, if(high_only, do: "1", else: nil))
      |> maybe_put(:app_type, if(show_all_types, do: "all", else: nil))
      |> maybe_put(:debug_types, if(debug_types, do: "1", else: nil))
      |> maybe_put(:view, if(view == :raw, do: "raw", else: nil))

    case params do
      [] -> ~p"/dashboard"
      _ -> ~p"/dashboard?#{params}"
    end
  end

  defp parse_dashboard_view("raw"), do: :raw
  defp parse_dashboard_view(_), do: :grouped

  defp maybe_put(params, _k, nil), do: params
  defp maybe_put(params, k, v), do: Keyword.put(params, k, v)

  defp status_badge_class(status) do
    case String.downcase(to_string(status || "")) |> String.trim() do
      "applied" -> "badge-ghost"
      "interview" -> "badge-info"
      "assessment" -> "badge-warning"
      "offer" -> "badge-success"
      "rejected" -> "badge-error"
      _ -> "badge-neutral"
    end
  end

  defp last_update_date(app) do
    cond do
      is_struct(app.updated_at, DateTime) -> app.updated_at
      is_struct(app.inserted_at, DateTime) -> app.inserted_at
      true -> nil
    end
  end

  defp format_last_update(nil), do: "—"
  defp format_last_update(%DateTime{} = dt), do: Calendar.strftime(dt, "%b %-d, %Y")

  defp format_gmail_sync(nil), do: "Never completed"
  defp format_gmail_sync(%DateTime{} = dt), do: Calendar.strftime(dt, "%b %-d, %Y · %H:%M UTC")

  defp rate(_n, d) when not is_integer(d) or d <= 0, do: 0.0
  defp rate(n, d) when is_integer(n) and is_integer(d), do: n / d
  defp rate(_, _), do: 0.0

  defp percent(r) when is_float(r) do
    (r * 100)
    |> Float.round(1)
    |> then(&"#{&1}%")
  end

  defp display_source(app) do
    (Map.get(app, :job_source) || Map.get(app, :source) || "")
    |> to_string()
    |> String.trim()
    |> case do
      "" -> "—"
      s -> s
    end
  end

  defp display_group_source(group) when is_map(group) do
    display_source(%{
      job_source: Map.get(group, :representative_job_source),
      source: Map.get(group, :representative_source)
    })
  end

  defp group_last_update(group) when is_map(group) do
    Map.get(group, :primary_updated_at)
  end

  defp snippet_preview(nil), do: "—"

  defp snippet_preview(text) do
    text
    |> to_string()
    |> String.trim()
    |> case do
      "" -> "—"
      s -> String.slice(s, 0, 140) <> if(String.length(s) > 140, do: "…", else: "")
    end
  end

  defp confidence_score(app), do: Map.get(app, :confidence_score)

  defp confidence_label(score) when is_integer(score) and score >= 80, do: "High confidence"
  defp confidence_label(score) when is_integer(score) and score >= 50, do: "Medium"
  defp confidence_label(score) when is_integer(score) and score >= 0, do: "Low"
  defp confidence_label(_), do: "—"

  defp confidence_badge_class(score) when is_integer(score) and score >= 80, do: "badge-success"
  defp confidence_badge_class(score) when is_integer(score) and score >= 50, do: "badge-warning"
  defp confidence_badge_class(score) when is_integer(score) and score >= 0, do: "badge-ghost"
  defp confidence_badge_class(_), do: "badge-neutral"

  defp row_highlight_class(score) when is_integer(score) and score >= 80, do: "bg-success/10"
  defp row_highlight_class(_), do: nil

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.flash_group flash={@flash} />
    <div class="min-h-screen bg-base-200/40">
      <div class="border-b border-base-300 bg-base-100 shadow-sm">
        <div class="mx-auto max-w-7xl px-4 py-4 flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <div class="flex flex-wrap items-center gap-3">
            <.link navigate={~p"/"} class="btn btn-ghost btn-sm">Home</.link>
            <span class="hidden sm:inline text-base-content/30">|</span>
            <h1 class="text-lg font-semibold tracking-tight">Applications</h1>
            
            <.link
              :if={@current_user_id}
              navigate={~p"/applications/new"}
              class="btn btn-primary btn-sm"
            >
              + Add application
            </.link>
          </div>
          
          <div class="flex flex-wrap items-center gap-2 justify-end">
            <span
              :if={@current_user_email}
              class="text-sm text-base-content/70 truncate max-w-[14rem] sm:max-w-xs"
            >
              {@current_user_email}
            </span>
            <.link
              :if={@current_user_id}
              href={~p"/auth/logout"}
              method="delete"
              class="btn btn-outline btn-sm"
            >
              Log out
            </.link>
          </div>
        </div>
      </div>
      
      <div class="mx-auto max-w-7xl px-4 py-8 sm:py-10">
        <div :if={@current_user_id == nil} class="alert alert-warning mb-8 shadow-sm">
          <.icon name="hero-exclamation-triangle" class="size-5 shrink-0" />
          <div>
            <p class="font-medium">Sign in to use the dashboard</p>
            
            <p class="text-sm opacity-90 mt-1">Your applications live under your account.</p>
             <.link navigate={~p"/"} class="btn btn-primary btn-sm mt-3">Go to sign in</.link>
          </div>
        </div>
        
        <div :if={@current_user_id} class="space-y-4">
          <div class="card bg-base-100 border border-base-300 shadow-sm">
            <div class="card-body gap-4">
              <div class="flex items-center justify-between gap-3">
                <h2 class="card-title text-base">Insights</h2>
                 <span class="text-xs text-base-content/50">Overall pipeline</span>
              </div>
              
              <div class="grid grid-cols-1 gap-3 sm:grid-cols-4">
                <div class="stat rounded-xl border border-base-300 bg-base-200/40 px-4 py-3">
                  <div class="stat-title text-xs font-medium uppercase tracking-wide text-base-content/60">
                    Total
                  </div>
                  
                  <div class="stat-value text-2xl tabular-nums text-base-content">
                    {@summary_counts.total}
                  </div>
                </div>
                
                <div class="stat rounded-xl border border-base-300 bg-base-200/40 px-4 py-3">
                  <div class="stat-title text-xs font-medium uppercase tracking-wide text-base-content/60">
                    Interviews
                  </div>
                  
                  <div class="stat-value text-2xl tabular-nums text-info">
                    {@summary_counts.interviews}
                  </div>
                </div>
                
                <div class="stat rounded-xl border border-base-300 bg-base-200/40 px-4 py-3">
                  <div class="stat-title text-xs font-medium uppercase tracking-wide text-base-content/60">
                    Offers
                  </div>
                  
                  <div class="stat-value text-2xl tabular-nums text-success">
                    {@summary_counts.offers}
                  </div>
                </div>
                
                <div class="stat rounded-xl border border-base-300 bg-base-200/40 px-4 py-3">
                  <div class="stat-title text-xs font-medium uppercase tracking-wide text-base-content/60">
                    Rejections
                  </div>
                  
                  <div class="stat-value text-2xl tabular-nums text-error">
                    {@summary_counts.rejections}
                  </div>
                </div>
              </div>
              
              <div class="grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-4">
                <div class="rounded-lg bg-base-200/40 border border-base-300 px-4 py-3">
                  <p class="text-xs font-medium uppercase tracking-wide text-base-content/60">
                    Interview rate
                  </p>
                  
                  <p class="mt-1 text-lg font-semibold tabular-nums">
                    {percent(rate(@summary_counts.interviews, @summary_counts.total))}
                  </p>
                </div>
                
                <div class="rounded-lg bg-base-200/40 border border-base-300 px-4 py-3">
                  <p class="text-xs font-medium uppercase tracking-wide text-base-content/60">
                    Offer rate
                  </p>
                  
                  <p class="mt-1 text-lg font-semibold tabular-nums">
                    {percent(rate(@summary_counts.offers, @summary_counts.total))}
                  </p>
                </div>
                
                <div class="rounded-lg bg-base-200/40 border border-base-300 px-4 py-3">
                  <p class="text-xs font-medium uppercase tracking-wide text-base-content/60">
                    Rejection rate
                  </p>
                  
                  <p class="mt-1 text-lg font-semibold tabular-nums">
                    {percent(rate(@summary_counts.rejections, @summary_counts.total))}
                  </p>
                </div>
                
                <div class="rounded-lg bg-base-200/40 border border-base-300 px-4 py-3">
                  <p class="text-xs font-medium uppercase tracking-wide text-base-content/60">
                    Heard back (I+O+R)
                  </p>
                  
                  <p class="mt-1 text-lg font-semibold tabular-nums">
                    {percent(
                      rate(
                        @summary_counts.interviews + @summary_counts.offers +
                          @summary_counts.rejections,
                        @summary_counts.total
                      )
                    )}
                  </p>
                </div>
              </div>
            </div>
          </div>
          
          <div class="card bg-base-100 border border-base-300 shadow-sm">
            <div class="card-body gap-3">
              <div class="flex items-start justify-between gap-4">
                <div class="min-w-0">
                  <h2 class="card-title text-base">Data Coverage</h2>
                  
                  <p class="mt-1 text-sm text-base-content/70">
                    Showing
                    <span class="font-semibold tabular-nums text-base-content">
                      {@coverage_counts.gmail}
                    </span>
                    applications detected from Gmail
                  </p>
                  
                  <p class="mt-1 text-xs text-base-content/50">
                    Some applications (LinkedIn, portals, referrals) may not appear.
                  </p>
                </div>
                
                <.link navigate={~p"/applications/new"} class="btn btn-sm btn-outline shrink-0">
                  Add missing application
                </.link>
              </div>
              
              <div class="grid grid-cols-1 gap-3 sm:grid-cols-2">
                <div class="rounded-lg bg-base-200/40 border border-base-300 px-4 py-3">
                  <p class="text-xs font-medium uppercase tracking-wide text-base-content/60">
                    Gmail detected
                  </p>
                  
                  <p class="mt-1 text-lg font-semibold tabular-nums">{@coverage_counts.gmail}</p>
                </div>
                
                <div class="rounded-lg bg-base-200/40 border border-base-300 px-4 py-3">
                  <p class="text-xs font-medium uppercase tracking-wide text-base-content/60">
                    Manual added
                  </p>
                  
                  <p class="mt-1 text-lg font-semibold tabular-nums">{@coverage_counts.manual}</p>
                </div>
              </div>
            </div>
          </div>
          
          <div class="card bg-base-100 border border-base-300 shadow-sm">
            <div class="card-body gap-3">
              <h2 class="card-title text-base">Gmail pipeline</h2>
              
              <p class="text-sm text-base-content/70">
                Last full sync:
                <span class="font-medium text-base-content">{format_gmail_sync(@gmail_last_synced_at)}</span>
              </p>
              
              <p class="text-xs text-base-content/50">
                Oban runs a background sync about every 30 minutes when Gmail OAuth is connected. “Sync now” runs the same pipeline in the background (may take a minute for large mailboxes).
              </p>
              
              <div class="card-actions flex-wrap gap-2 justify-start">
                <button type="button" phx-click="gmail:sync_now" class="btn btn-primary btn-sm">
                  Sync now
                </button>
                <.link href={~p"/export/applications.csv"} class="btn btn-outline btn-sm">
                  Export CSV
                </.link>
              </div>
            </div>
          </div>
          
          <div class="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
            <p class="text-sm text-base-content/70">
              <span class="font-semibold tabular-nums text-base-content">{@total_count}</span>
              <%= if @dashboard_view == :grouped do %>
                <span> application groups</span>
                <span class="text-base-content/50">
                  {" · "} <span class="tabular-nums">{@raw_row_count}</span> email rows loaded
                </span>
              <% else %>
                <span> applications (raw rows)</span>
              <% end %>
               {if @filter_status, do: " (#{@filter_status})", else: ""}
            </p>
            
            <div class="flex flex-wrap items-center gap-2">
              <.link
                patch={
                  dashboard_patch(
                    @filter_status,
                    @high_only,
                    @show_all_types,
                    if(@dashboard_view == :grouped, do: :raw, else: :grouped),
                    @debug_types
                  )
                }
                class={[
                  "btn btn-xs sm:btn-sm",
                  "btn-outline"
                ]}
              >
                {if @dashboard_view == :grouped,
                  do: "All email rows (raw)",
                  else: "Grouped applications"}
              </.link>
              <.link
                patch={
                  dashboard_patch(
                    @filter_status,
                    not @high_only,
                    @show_all_types,
                    @dashboard_view,
                    @debug_types
                  )
                }
                class={[
                  "btn btn-xs sm:btn-sm",
                  @high_only && "btn-primary",
                  not @high_only && "btn-outline"
                ]}
              >
                {if @high_only, do: "Showing only high confidence", else: "Show only high confidence"}
              </.link>
              <.link
                patch={
                  dashboard_patch(
                    @filter_status,
                    @high_only,
                    not @show_all_types,
                    @dashboard_view,
                    @debug_types
                  )
                }
                class={[
                  "btn btn-xs sm:btn-sm",
                  @show_all_types && "btn-primary",
                  not @show_all_types && "btn-outline"
                ]}
              >
                {if @show_all_types,
                  do: "Showing all capture types",
                  else: "Job applications (real + maybe)"}
              </.link>
              <.link
                patch={
                  dashboard_patch(
                    @filter_status,
                    @high_only,
                    @show_all_types,
                    @dashboard_view,
                    not @debug_types
                  )
                }
                class={[
                  "btn btn-xs sm:btn-sm",
                  @debug_types && "btn-secondary",
                  not @debug_types && "btn-outline"
                ]}
                title="Adds noise to the seeker filter (real + maybe + noise). Use ?debug_types=1 in the URL."
              >
                {if @debug_types, do: "Debug: +noise", else: "Include noise (debug)"}
              </.link>
              <span class="text-xs font-semibold uppercase tracking-wide text-base-content/50">
                Filter
              </span>
              <.link
                :for={{label, status} <- @filters}
                patch={
                  dashboard_patch(status, @high_only, @show_all_types, @dashboard_view, @debug_types)
                }
                class={[
                  "btn btn-xs sm:btn-sm",
                  @filter_status == status && "btn-primary",
                  @filter_status != status && "btn-ghost"
                ]}
              >
                {label}
              </.link>
            </div>
          </div>
          
          <div class="overflow-x-auto rounded-xl border border-base-300 bg-base-100 shadow-sm">
            <%= if @dashboard_view == :grouped do %>
              <table class="table table-zebra table-sm sm:table-md">
                <thead>
                  <tr class="bg-base-200/80">
                    <th class="w-10" aria-hidden="true"></th>
                    
                    <th>Company</th>
                    
                    <th>Role</th>
                    
                    <th>Latest status</th>
                    
                    <th class="whitespace-nowrap">Emails</th>
                    
                    <th>Confidence</th>
                    
                    <th>Source</th>
                    
                    <th class="whitespace-nowrap">Last activity</th>
                    
                    <th class="whitespace-nowrap text-right">Actions</th>
                  </tr>
                </thead>
                
                <tbody>
                  <tr :if={@applications == []}>
                    <td colspan="9" class="text-center text-base-content/60 py-12 px-4">
                      <%= if @has_any_rows do %>
                        <p class="font-medium text-base-content">
                          No job applications match this view.
                        </p>
                        
                        <p class="text-sm mt-2 opacity-80 max-w-xl mx-auto">
                          The table lists <span class="font-medium">real + maybe</span>
                          types only. Most inbox mail is often alerts or noise, which is expected.
                        </p>
                        
                        <p class="text-sm mt-3 opacity-80 max-w-xl mx-auto">
                          Try
                          <.link
                            patch={
                              dashboard_patch(
                                @filter_status,
                                @high_only,
                                @show_all_types,
                                @dashboard_view,
                                true
                              )
                            }
                            class="link link-primary"
                          >
                            Include noise (debug)
                          </.link>
                          ,
                          <.link
                            patch={
                              dashboard_patch(
                                @filter_status,
                                @high_only,
                                true,
                                @dashboard_view,
                                @debug_types
                              )
                            }
                            class="link link-primary"
                          >
                            all capture types
                          </.link>
                          , or
                          <.link
                            patch={
                              dashboard_patch(
                                @filter_status,
                                @high_only,
                                @show_all_types,
                                :raw,
                                @debug_types
                              )
                            }
                            class="link link-primary"
                          >
                            raw rows
                          </.link>
                          .
                        </p>
                        
                        <p :if={@high_only} class="text-sm mt-2 opacity-80 max-w-xl mx-auto">
                          <.link
                            patch={
                              dashboard_patch(
                                @filter_status,
                                false,
                                @show_all_types,
                                @dashboard_view,
                                @debug_types
                              )
                            }
                            class="link link-primary"
                          >
                            Turn off high confidence
                          </.link>
                          to include rows without a score or with unknown confidence.
                        </p>
                      <% else %>
                        <p>No applications yet.</p>
                        
                        <p class="text-sm mt-2 opacity-80">Sync Gmail or add a manual application.</p>
                      <% end %>
                    </td>
                  </tr>
                  
                  <tr :if={@applications != [] and @application_groups == []}>
                    <td colspan="9" class="text-center text-base-content/60 py-10 px-4">
                      <p class="font-medium">No groups to show after view filters</p>
                      
                      <p class="text-sm mt-2 opacity-80">
                        Unknown company and digest-like roles are hidden in grouped view. Raw data is unchanged —
                        <.link
                          patch={
                            dashboard_patch(
                              @filter_status,
                              @high_only,
                              @show_all_types,
                              :raw,
                              @debug_types
                            )
                          }
                          class="link link-primary"
                        >
                          open raw rows
                        </.link>
                        .
                      </p>
                    </td>
                  </tr>
                </tbody>
                
                <tbody
                  :for={group <- @application_groups}
                  class="border-b border-base-300 last:border-b-0"
                >
                  <tr
                    id={"group-row-#{group.group_id}"}
                    class={[
                      "hover cursor-pointer",
                      row_highlight_class(Map.get(group, :max_confidence))
                    ]}
                    phx-click={JS.navigate(~p"/applications/#{group.representative_id}")}
                  >
                    <td phx-stop-propagation>
                      <button
                        type="button"
                        class="btn btn-ghost btn-xs btn-square"
                        phx-click="group:toggle"
                        phx-value-id={group.group_id}
                        aria-expanded={to_string(MapSet.member?(@expanded_group_ids, group.group_id))}
                        title="Show email timeline"
                      >
                        <.icon
                          name={
                            if MapSet.member?(@expanded_group_ids, group.group_id),
                              do: "hero-chevron-down",
                              else: "hero-chevron-right"
                          }
                          class="size-4"
                        />
                      </button>
                    </td>
                    
                    <td class="font-medium">{group.company}</td>
                    
                    <td>{group.role}</td>
                    
                    <td>
                      <span class={"badge #{status_badge_class(group.latest_status)} badge-sm"}>
                        {group.latest_status}
                      </span>
                    </td>
                    
                    <td>
                      <span class="badge badge-ghost badge-sm tabular-nums">
                        {group.emails_count}
                      </span>
                    </td>
                    
                    <td>
                      <span class={"badge #{confidence_badge_class(Map.get(group, :max_confidence))} badge-sm"}>
                        {confidence_label(Map.get(group, :max_confidence))}
                      </span>
                      <span
                        :if={is_integer(Map.get(group, :max_confidence))}
                        class="ml-2 text-xs text-base-content/50 tabular-nums"
                      >
                        {Map.get(group, :max_confidence)}
                      </span>
                    </td>
                    
                    <td class="text-base-content/70">{display_group_source(group)}</td>
                    
                    <td class="whitespace-nowrap text-base-content/80 tabular-nums">
                      {format_last_update(group_last_update(group))}
                    </td>
                    
                    <td class="whitespace-nowrap text-right" phx-stop-propagation>
                      <div class="flex items-center justify-end gap-2">
                        <.link
                          navigate={~p"/applications/#{group.representative_id}"}
                          class="btn btn-ghost btn-xs"
                          phx-stop-propagation
                        >
                          Open
                        </.link>
                      </div>
                    </td>
                  </tr>
                  
                  <tr
                    :if={MapSet.member?(@expanded_group_ids, group.group_id)}
                    id={"group-expand-#{group.group_id}"}
                    class="bg-base-200/40"
                  >
                    <td colspan="9" class="align-top p-0">
                      <div class="px-4 py-3 border-t border-base-300">
                        <p class="text-xs font-semibold uppercase tracking-wide text-base-content/50 mb-2">
                          Email timeline (newest first)
                        </p>
                        
                        <ul class="space-y-2">
                          <li
                            :for={ev <- group.timeline}
                            class="text-sm border-l-2 border-primary/40 pl-3"
                          >
                            <div class="flex flex-wrap items-center gap-2">
                              <span class={"badge #{status_badge_class(ev.status)} badge-xs"}>
                                {ev.status}
                              </span>
                              <span class="text-xs text-base-content/50 tabular-nums">
                                {format_last_update(ev.updated_at || ev.inserted_at)}
                              </span>
                              <.link
                                navigate={~p"/applications/#{ev.id}"}
                                class="link link-primary link-hover text-xs"
                                phx-stop-propagation
                              >
                                View
                              </.link>
                            </div>
                            
                            <p class="font-medium text-base-content/90 mt-1">
                              {snippet_preview(ev.subject)}
                            </p>
                            
                            <p class="text-base-content/60 mt-0.5">{snippet_preview(ev.snippet)}</p>
                          </li>
                        </ul>
                      </div>
                    </td>
                  </tr>
                </tbody>
              </table>
            <% else %>
              <table class="table table-zebra table-sm sm:table-md">
                <thead>
                  <tr class="bg-base-200/80">
                    <th>Company</th>
                    
                    <th>Role</th>
                    
                    <th>Status</th>
                    
                    <th>Confidence</th>
                    
                    <th>Source</th>
                    
                    <th class="whitespace-nowrap">Last updated</th>
                    
                    <th class="whitespace-nowrap text-right">Actions</th>
                  </tr>
                </thead>
                
                <tbody>
                  <tr :if={@applications == []}>
                    <td colspan="7" class="text-center text-base-content/60 py-12 px-4">
                      <%= if @has_any_rows do %>
                        <p class="font-medium text-base-content">
                          No job applications match this view.
                        </p>
                        
                        <p class="text-sm mt-2 opacity-80 max-w-xl mx-auto">
                          The table lists <span class="font-medium">real + maybe</span>
                          types only. Most inbox mail is often alerts or noise, which is expected.
                        </p>
                        
                        <p class="text-sm mt-3 opacity-80 max-w-xl mx-auto">
                          Try
                          <.link
                            patch={
                              dashboard_patch(
                                @filter_status,
                                @high_only,
                                @show_all_types,
                                @dashboard_view,
                                true
                              )
                            }
                            class="link link-primary"
                          >
                            Include noise (debug)
                          </.link>
                          ,
                          <.link
                            patch={
                              dashboard_patch(
                                @filter_status,
                                @high_only,
                                true,
                                @dashboard_view,
                                @debug_types
                              )
                            }
                            class="link link-primary"
                          >
                            all capture types
                          </.link>
                          , or
                          <.link
                            patch={
                              dashboard_patch(
                                @filter_status,
                                @high_only,
                                @show_all_types,
                                :grouped,
                                @debug_types
                              )
                            }
                            class="link link-primary"
                          >
                            grouped view
                          </.link>
                          .
                        </p>
                        
                        <p :if={@high_only} class="text-sm mt-2 opacity-80 max-w-xl mx-auto">
                          <.link
                            patch={
                              dashboard_patch(
                                @filter_status,
                                false,
                                @show_all_types,
                                @dashboard_view,
                                @debug_types
                              )
                            }
                            class="link link-primary"
                          >
                            Turn off high confidence
                          </.link>
                          to include rows without a score or with unknown confidence.
                        </p>
                      <% else %>
                        <p>No applications yet.</p>
                        
                        <p class="text-sm mt-2 opacity-80">Sync Gmail or add a manual application.</p>
                      <% end %>
                    </td>
                  </tr>
                  
                  <tr
                    :for={app <- @applications}
                    id={"app-row-#{app.id}"}
                    class={[
                      "hover cursor-pointer",
                      row_highlight_class(confidence_score(app))
                    ]}
                    phx-click={
                      if @editing_id == app.id,
                        do: nil,
                        else: JS.navigate(~p"/applications/#{app.id}")
                    }
                  >
                    <td class="font-medium">
                      <span :if={@editing_id != app.id}>{app.company}</span>
                      <.input
                        :if={@editing_id == app.id}
                        field={@edit_form[:company]}
                        type="text"
                        label=""
                        phx-stop-propagation
                      />
                    </td>
                    
                    <td>
                      <span :if={@editing_id != app.id}>{app.role}</span>
                      <.input
                        :if={@editing_id == app.id}
                        field={@edit_form[:role]}
                        type="text"
                        label=""
                        phx-stop-propagation
                      />
                    </td>
                    
                    <td>
                      <span class={"badge #{status_badge_class(app.status)} badge-sm"}>
                        {app.status}
                      </span>
                      <div class="mt-1">
                        <select
                          class="select select-bordered select-xs w-full max-w-[12rem]"
                          name="status"
                          value={app.status}
                          phx-change="status:change"
                          phx-value-id={app.id}
                          phx-stop-propagation
                        >
                          <option
                            :for={{label, value} <- @status_options}
                            value={value}
                            selected={to_string(app.status) == value}
                          >
                            {label}
                          </option>
                        </select>
                      </div>
                    </td>
                    
                    <td>
                      <span class={"badge #{confidence_badge_class(confidence_score(app))} badge-sm"}>
                        {confidence_label(confidence_score(app))}
                      </span>
                      <span
                        :if={is_integer(confidence_score(app))}
                        class="ml-2 text-xs text-base-content/50 tabular-nums"
                      >
                        {confidence_score(app)}
                      </span>
                    </td>
                    
                    <td class="text-base-content/70">{display_source(app)}</td>
                    
                    <td class="whitespace-nowrap text-base-content/80 tabular-nums">
                      {format_last_update(last_update_date(app))}
                    </td>
                    
                    <td class="whitespace-nowrap text-right" phx-stop-propagation>
                      <div class="flex items-center justify-end gap-2">
                        <button
                          :if={@editing_id != app.id}
                          type="button"
                          class="btn btn-ghost btn-xs"
                          phx-click="edit:start"
                          phx-value-id={app.id}
                          phx-stop-propagation
                        >
                          Edit
                        </button>
                        <.form
                          :if={@editing_id == app.id}
                          for={@edit_form}
                          phx-submit="edit:save"
                          class="flex items-center gap-2"
                          phx-stop-propagation
                        >
                          <input type="hidden" name="_id" value={app.id} />
                          <button type="submit" class="btn btn-primary btn-xs" phx-stop-propagation>
                            Save
                          </button>
                          <button
                            type="button"
                            class="btn btn-ghost btn-xs"
                            phx-click="edit:cancel"
                            phx-stop-propagation
                          >
                            Cancel
                          </button>
                        </.form>
                      </div>
                    </td>
                  </tr>
                </tbody>
              </table>
            <% end %>
          </div>
        </div>
      </div>
    </div>
    """
  end
end

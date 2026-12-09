defmodule MarsadWeb.OverviewLive do
  @moduledoc "Fleet-wide landing page: server health, latest metrics and recent activity."

  use MarsadWeb, :live_view

  import Ecto.Query, warn: false

  alias Marsad.AuditLog
  alias Marsad.Fleet
  alias Marsad.Metrics
  alias Marsad.Repo

  @impl true
  def mount(_params, _session, socket) do
    servers = Fleet.list_servers()

    audits =
      Repo.all(from a in AuditLog, order_by: [desc: a.inserted_at], limit: 8, preload: :server)

    latest =
      Map.new(
        for server <- servers,
            do: {server.id, Metrics.list_snapshots(server.id, limit: 1) |> List.first()}
      )

    summary = %{
      total: length(servers),
      online: Enum.count(servers, &(&1.status == "online")),
      offline: Enum.count(servers, &(&1.status == "offline")),
      other: Enum.count(servers, fn s -> s.status not in ["online", "offline"] end)
    }

    {:ok,
     socket
     |> assign(:page_title, "Fleet Overview")
     |> assign(:servers, servers)
     |> assign(:summary, summary)
     |> assign(:audits, audits)
     |> assign(:latest, latest)}
  end

  defp pct(nil, _total), do: nil
  defp pct(_used, nil), do: nil
  defp pct(used, total) when total > 0, do: round(used / total * 100)
  defp pct(_, _), do: nil

  defp load_pct(snapshot) when is_nil(snapshot), do: nil

  defp load_pct(snapshot) do
    cores = max(snapshot.cores || 1, 1)
    round(min((snapshot.load1 || 0) / cores * 100, 200))
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} show_nav active_nav={:overview}>
      <div id="overview-page" class="mx-auto w-full max-w-7xl px-4 py-8 sm:px-6">
        <div class="flex flex-wrap items-end justify-between gap-4">
          <div>
            <p class="text-xs font-semibold uppercase tracking-widest text-base-content/50">
              Marsad · Fleet
            </p>
            <h1 class="mt-1 text-3xl font-bold tracking-tight">Fleet overview</h1>
            <p class="mt-1 text-sm text-base-content/60">
              Status at a glance across {@servers |> length()} managed servers.
            </p>
          </div>
          <div class="flex gap-2">
            <.link navigate={~p"/desktop"} id="overview-open-desktop" class="btn btn-primary gap-2">
              <.icon name="hero-command-line" class="size-4" /> Open desktop
            </.link>
            <.link
              navigate={~p"/snippets"}
              id="overview-open-snippets"
              class="btn btn-ghost border border-base-content/15"
            >
              Runbooks
            </.link>
            <.link
              navigate={~p"/activity"}
              id="overview-open-activity"
              class="btn btn-ghost border border-base-content/15"
            >
              Activity
            </.link>
          </div>
        </div>

        <%!-- Fleet summary --%>
        <section
          id="overview-summary"
          aria-label="Fleet summary"
          class="mt-6 grid grid-cols-2 gap-3 lg:grid-cols-4"
        >
          <div class="rounded-box border border-base-content/10 bg-base-100 p-4">
            <p class="text-[11px] font-medium tracking-wide text-base-content/50 uppercase">
              Total hosts
            </p>
            <p id="overview-summary-total" class="mt-1 font-mono text-2xl font-semibold">
              {@summary.total}
            </p>
          </div>
          <div class="rounded-box border border-base-content/10 bg-base-100 p-4">
            <p class="text-[11px] font-medium tracking-wide text-base-content/50 uppercase">Online</p>
            <p id="overview-summary-online" class="mt-1 font-mono text-2xl font-semibold text-success">
              {@summary.online}
            </p>
          </div>
          <div class="rounded-box border border-base-content/10 bg-base-100 p-4">
            <p class="text-[11px] font-medium tracking-wide text-base-content/50 uppercase">
              Offline
            </p>
            <p id="overview-summary-offline" class="mt-1 font-mono text-2xl font-semibold text-error">
              {@summary.offline}
            </p>
          </div>
          <div class="rounded-box border border-base-content/10 bg-base-100 p-4">
            <p class="text-[11px] font-medium tracking-wide text-base-content/50 uppercase">
              Unknown / other
            </p>
            <p id="overview-summary-other" class="mt-1 font-mono text-2xl font-semibold">
              {@summary.other}
            </p>
          </div>
        </section>

        <%!-- Servers table --%>
        <div class="mt-6 overflow-x-auto rounded-box border border-base-content/10 bg-base-100">
          <table id="overview-servers" class="table table-sm">
            <thead>
              <tr>
                <th>Server</th>
                <th>Status</th>
                <th>Load</th>
                <th>Disk</th>
                <th>RAM</th>
                <th>Last seen</th>
                <th><span class="sr-only">Actions</span></th>
              </tr>
            </thead>
            <tbody>
              <tr :for={server <- @servers} id={"overview-server-#{server.id}"}>
                <% snap = Map.get(@latest, server.id) %>
                <td>
                  <span class="font-medium">{server.name}</span>
                  <span class="block font-mono text-xs text-base-content/50">
                    {server.username}@{server.host}:{server.port}
                  </span>
                </td>
                <td>
                  <span class={[
                    "badge badge-sm gap-1.5",
                    server.status == "online" && "badge-success",
                    server.status == "offline" && "badge-error",
                    server.status not in ["online", "offline"] && "badge-ghost"
                  ]}>
                    <span class="size-1.5 rounded-full bg-current"></span>{server.status || "unknown"}
                  </span>
                </td>
                <td class="font-mono">{load_pct(snap) || "—"}%</td>
                <td class="font-mono">
                  {pct(snap && snap.disk_used_mb, snap && snap.disk_total_mb) || "—"}%
                </td>
                <td class="font-mono">
                  {pct(snap && snap.mem_used_mb, snap && snap.mem_total_mb) || "—"}%
                </td>
                <td class="whitespace-nowrap text-base-content/60">
                  <%= if server.last_seen_at do %>
                    {Calendar.strftime(server.last_seen_at, "%m/%d %H:%M")}
                  <% else %>
                    never
                  <% end %>
                </td>
                <td class="text-right">
                  <.link
                    navigate={~p"/desktop?open=terminal&server=#{server.id}"}
                    id={"overview-terminal-#{server.id}"}
                    class="btn btn-ghost btn-xs"
                  >
                    Terminal →
                  </.link>
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <div
          :if={@servers == []}
          id="overview-empty"
          class="mt-4 rounded-box border border-dashed border-base-content/20 bg-base-100/50 p-8 text-center"
        >
          <.icon name="hero-server-stack" class="mx-auto size-10 text-base-content/30" />
          <h2 class="mt-2 text-base font-semibold">No servers yet</h2>
          <p class="mt-1 text-sm text-base-content/60">
            Add a server from the desktop's Servers app to get started.
          </p>
          <.link navigate={~p"/desktop?open=servers"} class="btn btn-primary btn-sm mt-3">Add a server</.link>
        </div>

        <%!-- Recent activity --%>
        <div class="mt-8">
          <div class="mb-3 flex items-center justify-between">
            <h2 class="text-lg font-semibold">Recent activity</h2>
            <.link
              navigate={~p"/activity"}
              id="overview-all-activity"
              class="link link-primary text-sm"
            >
              View all →
            </.link>
          </div>
          <div
            id="overview-activity"
            class="overflow-hidden rounded-2xl border border-base-content/10 bg-base-100"
          >
            <div
              :for={log <- @audits}
              id={"overview-activity-#{log.id}"}
              class="flex items-center gap-3 border-b border-base-content/5 px-4 py-3 text-sm last:border-0"
            >
              <span class="size-2 shrink-0 rounded-full bg-[color:var(--marsad-accent)]"></span>
              <span class="font-mono text-xs text-base-content/50">
                {log.inserted_at |> Calendar.strftime("%m/%d %H:%M")}
              </span>
              <span class="font-semibold">{(log.server && log.server.name) || "deleted server"}</span>
              <span class="text-base-content/70">{log.action}</span>
              <span :if={log.container} class="truncate font-mono text-xs text-base-content/50">{log.container}</span>
            </div>
            <div :if={@audits == []} class="px-4 py-8 text-center text-sm text-base-content/50">
              No activity recorded yet.
            </div>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end
end

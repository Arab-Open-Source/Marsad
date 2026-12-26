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

  # Meter tone by utilisation: calm < 75, warn < 90, critical ≥ 90.
  # Only called from the meter divs, which render when the value is non-nil.
  defp meter_tone(p) when is_integer(p) and p >= 90, do: "bg-error"
  defp meter_tone(p) when is_integer(p) and p >= 75, do: "bg-warning"
  defp meter_tone(_p), do: "bg-success"

  defp load_pct(snapshot) when is_nil(snapshot), do: nil

  defp load_pct(snapshot) do
    cores = max(snapshot.cores || 1, 1)
    round(min((snapshot.load1 || 0) / cores * 100, 200))
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} show_nav active_nav={:overview}>
      <div id="overview-page" class="marsad-page-in w-full">
        <div class="flex flex-wrap items-end justify-between gap-4">
          <div>
            <p class="marsad-eyebrow">Marsad · Fleet</p>
            <h1 class="marsad-page-title">Fleet overview</h1>
            <p class="marsad-page-sub">
              Status at a glance across {@servers |> length()} managed servers.
            </p>
          </div>
          <div class="flex flex-wrap gap-2">
            <.link
              navigate={~p"/desktop"}
              id="overview-open-desktop"
              class="btn btn-primary gap-2 shadow-sm"
            >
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
          <div class="marsad-card marsad-card-hover flex items-start justify-between p-4 sm:p-5">
            <div>
              <p class="text-[11px] font-semibold tracking-wider text-base-content/50 uppercase">
                Total hosts
              </p>
              <p
                id="overview-summary-total"
                class="mt-1.5 font-mono text-[1.7rem] leading-none font-semibold tabular-nums"
              >
                {@summary.total}
              </p>
            </div>
            <span class="flex size-10 items-center justify-center rounded-xl bg-primary/10 text-primary">
              <.icon name="hero-server-stack" class="size-5" />
            </span>
          </div>
          <div class="marsad-card marsad-card-hover flex items-start justify-between p-4 sm:p-5">
            <div>
              <p class="text-[11px] font-semibold tracking-wider text-base-content/50 uppercase">
                Online
              </p>
              <p
                id="overview-summary-online"
                class="mt-1.5 font-mono text-[1.7rem] leading-none font-semibold text-success tabular-nums"
              >
                {@summary.online}
              </p>
            </div>
            <span class="flex size-10 items-center justify-center rounded-xl bg-success/15 text-success">
              <.icon name="hero-signal" class="size-5" />
            </span>
          </div>
          <div class="marsad-card marsad-card-hover flex items-start justify-between p-4 sm:p-5">
            <div>
              <p class="text-[11px] font-semibold tracking-wider text-base-content/50 uppercase">
                Offline
              </p>
              <p
                id="overview-summary-offline"
                class="mt-1.5 font-mono text-[1.7rem] leading-none font-semibold text-error tabular-nums"
              >
                {@summary.offline}
              </p>
            </div>
            <span class="flex size-10 items-center justify-center rounded-xl bg-error/15 text-error">
              <.icon name="hero-x-circle" class="size-5" />
            </span>
          </div>
          <div class="marsad-card marsad-card-hover flex items-start justify-between p-4 sm:p-5">
            <div>
              <p class="text-[11px] font-semibold tracking-wider text-base-content/50 uppercase">
                Unknown / other
              </p>
              <p
                id="overview-summary-other"
                class="mt-1.5 font-mono text-[1.7rem] leading-none font-semibold tabular-nums"
              >
                {@summary.other}
              </p>
            </div>
            <span class="flex size-10 items-center justify-center rounded-xl bg-warning/15 text-warning">
              <.icon name="hero-question-mark-circle" class="size-5" />
            </span>
          </div>
        </section>

        <%!-- Servers table --%>
        <div class="marsad-card mt-6 overflow-x-auto">
          <table
            id="overview-servers"
            class="table table-sm w-full [&_th]:text-[11px] [&_th]:font-semibold [&_th]:tracking-wider [&_th]:text-base-content/50 [&_th]:uppercase"
          >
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
              <tr
                :for={server <- @servers}
                id={"overview-server-#{server.id}"}
                class="transition-colors hover:bg-base-content/[0.03]"
              >
                <% snap = Map.get(@latest, server.id) %>
                <% load = load_pct(snap) %>
                <% disk = pct(snap && snap.disk_used_mb, snap && snap.disk_total_mb) %>
                <% ram = pct(snap && snap.mem_used_mb, snap && snap.mem_total_mb) %>
                <td>
                  <span class="font-semibold">{server.name}</span>
                  <span class="block font-mono text-xs text-base-content/50">
                    {server.username}@{server.host}:{server.port}
                  </span>
                </td>
                <td>
                  <span class={[
                    "badge badge-sm gap-1.5 font-medium capitalize",
                    server.status == "online" && "badge-success",
                    server.status == "offline" && "badge-error",
                    server.status not in ["online", "offline"] && "badge-ghost"
                  ]}>
                    <span class={[
                      "size-1.5 rounded-full bg-current",
                      server.status == "online" && "motion-safe:animate-pulse"
                    ]}>
                    </span>{server.status || "unknown"}
                  </span>
                </td>
                <td>
                  <div :if={load != nil} class="flex min-w-28 items-center gap-2">
                    <div class="marsad-meter-track">
                      <div
                        class={["marsad-meter-fill", meter_tone(load)]}
                        style={"width: #{min(load, 100)}%"}
                      >
                      </div>
                    </div>
                    <span class="font-mono text-xs tabular-nums">{load}%</span>
                  </div>
                  <span :if={load == nil} class="text-base-content/40">—</span>
                </td>
                <td>
                  <div :if={disk != nil} class="flex min-w-28 items-center gap-2">
                    <div class="marsad-meter-track">
                      <div
                        class={["marsad-meter-fill", meter_tone(disk)]}
                        style={"width: #{min(disk, 100)}%"}
                      >
                      </div>
                    </div>
                    <span class="font-mono text-xs tabular-nums">{disk}%</span>
                  </div>
                  <span :if={disk == nil} class="text-base-content/40">—</span>
                </td>
                <td>
                  <div :if={ram != nil} class="flex min-w-28 items-center gap-2">
                    <div class="marsad-meter-track">
                      <div
                        class={["marsad-meter-fill", meter_tone(ram)]}
                        style={"width: #{min(ram, 100)}%"}
                      >
                      </div>
                    </div>
                    <span class="font-mono text-xs tabular-nums">{ram}%</span>
                  </div>
                  <span :if={ram == nil} class="text-base-content/40">—</span>
                </td>
                <td class="font-mono text-xs whitespace-nowrap text-base-content/60 tabular-nums">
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
                    aria-label={"Open terminal on #{server.name}"}
                    class="btn btn-ghost btn-xs gap-1.5 text-base-content/70"
                  >
                    <.icon name="hero-command-line" class="size-3.5" /> Terminal
                    <.icon name="hero-arrow-right" class="size-3.5" />
                  </.link>
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <div
          :if={@servers == []}
          id="overview-empty"
          class="marsad-card mt-4 border-dashed p-10 text-center"
        >
          <span class="mx-auto flex size-14 items-center justify-center rounded-2xl bg-primary/10 text-primary">
            <.icon name="hero-server-stack" class="size-7" />
          </span>
          <h2 class="mt-3 text-base font-semibold">No servers yet</h2>
          <p class="mx-auto mt-1 max-w-sm text-sm text-base-content/60">
            Add a server from the desktop's Servers app to get started.
          </p>
          <.link
            navigate={~p"/desktop?open=servers"}
            class="btn btn-primary btn-sm mt-4 gap-2 shadow-sm"
          >
            <.icon name="hero-plus" class="size-4" /> Add a server
          </.link>
        </div>

        <%!-- Recent activity --%>
        <div class="mt-10">
          <div class="mb-3 flex items-center justify-between">
            <h2 class="flex items-center gap-2 text-base font-semibold tracking-tight">
              <.icon name="hero-clock" class="size-4.5 text-base-content/40" /> Recent activity
            </h2>
            <.link
              navigate={~p"/activity"}
              id="overview-all-activity"
              class="link link-primary inline-flex items-center gap-1 text-sm font-medium"
            >
              View all <.icon name="hero-arrow-right" class="size-3.5" />
            </.link>
          </div>
          <div id="overview-activity" class="marsad-card overflow-hidden">
            <div
              :for={log <- @audits}
              id={"overview-activity-#{log.id}"}
              class="flex items-center gap-3 border-b border-base-content/8 px-4 py-3 text-sm transition-colors last:border-0 hover:bg-base-content/[0.03] sm:px-5"
            >
              <span class="size-2 shrink-0 rounded-full bg-[color:var(--marsad-accent,var(--color-primary))]"></span>
              <span class="w-[4.5rem] shrink-0 font-mono text-xs text-base-content/45 tabular-nums">
                {log.inserted_at |> Calendar.strftime("%m/%d %H:%M")}
              </span>
              <span class="max-w-44 truncate font-semibold">
                {(log.server && log.server.name) || "deleted server"}
              </span>
              <span class="min-w-0 flex-1 truncate text-base-content/70">{log.action}</span>
              <span
                :if={log.container}
                class="hidden shrink-0 truncate rounded-md bg-base-200 px-1.5 py-0.5 font-mono text-[11px] text-base-content/60 sm:block"
              >
                {log.container}
              </span>
            </div>
            <div :if={@audits == []} class="px-4 py-10 text-center text-sm text-base-content/50">
              No activity recorded yet.
            </div>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end
end

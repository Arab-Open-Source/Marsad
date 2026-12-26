defmodule MarsadWeb.ReportsLive do
  @moduledoc """
  Printable fleet report: status summary, per-server latest metrics and
  recent activity. Exports: CSV download (controller), browser print
  (Print → Save as PDF) via the `PrintButton` hook, and a "send now"
  email to the configured report recipient (`Marsad.Reports.deliver/1`).
  """

  use MarsadWeb, :live_view

  alias Marsad.Reports

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Fleet Report")
     |> assign(:report, Reports.fleet_report())
     |> assign_email_config()
     |> assign(:email_status, nil)}
  end

  @impl true
  def handle_event("send_report_email", _params, socket) do
    status =
      case Reports.scheduled_recipient() do
        nil ->
          {:error, "No report recipient configured. Set the report email in Settings first."}

        recipient ->
          case Reports.deliver(recipient) do
            {:ok, _email} -> {:ok, "Report sent to #{recipient}."}
            {:error, reason} -> {:error, "Report email failed: #{inspect(reason)}"}
          end
      end

    {:noreply, socket |> assign_email_config() |> assign(:email_status, status)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} show_nav active_nav={:reports}>
      <div id="reports-page" class="marsad-page-in w-full">
        <div class="flex flex-wrap items-start gap-4">
          <div>
            <p class="marsad-eyebrow">Marsad · Fleet</p>
            <h1 class="marsad-page-title">Fleet report</h1>
            <p class="marsad-page-sub flex items-center gap-1.5">
              <.icon name="hero-clock" class="size-4 text-base-content/40" /> Generated
              <span class="font-mono text-xs tabular-nums">
                {Calendar.strftime(@report.generated_at, "%Y-%m-%d %H:%M UTC")}
              </span>
            </p>
          </div>
          <div class="ml-auto flex gap-2 print:hidden">
            <a
              id="report-download-csv"
              href={~p"/reports/fleet.csv"}
              class="btn btn-ghost btn-sm border border-base-content/15"
            >
              <.icon name="hero-arrow-down-tray" class="size-4" /> Download CSV
            </a>
            <button
              id="report-print"
              type="button"
              phx-hook="PrintButton"
              class="btn btn-primary btn-sm gap-1"
            >
              <.icon name="hero-printer" class="size-4" /> Print / PDF
            </button>
          </div>
        </div>

        <section
          id="report-email"
          aria-label="Email report"
          class="marsad-card mt-6 flex flex-wrap items-center gap-x-4 gap-y-2 p-4 print:hidden sm:p-5"
        >
          <div class="flex items-center gap-2">
            <.icon name="hero-envelope" class="size-4 text-base-content/60" />
            <span class="text-sm font-semibold">Email report</span>
          </div>
          <p class="text-sm text-base-content/70">
            To:
            <span id="report-email-recipient" class="font-mono text-xs">
              {@email_recipient || "Not configured"}
            </span>
          </p>
          <p class="text-sm text-base-content/70">
            Schedule:
            <span id="report-email-schedule" class="font-mono text-xs">{@email_schedule}</span>
          </p>
          <p :if={@email_last_sent} class="text-sm text-base-content/70">
            Last sent:
            <span id="report-email-last-sent" class="font-mono text-xs">{@email_last_sent}</span>
          </p>
          <button
            id="report-send-email"
            type="button"
            phx-click="send_report_email"
            class="btn btn-ghost btn-sm ml-auto border border-base-content/15"
          >
            <.icon name="hero-paper-airplane" class="size-4" /> Send now
          </button>
          <p
            :if={@email_status}
            id="report-email-status"
            role="status"
            class={["w-full text-sm", email_status_class(@email_status)]}
          >
            {email_status_message(@email_status)}
          </p>
        </section>

        <section
          id="report-summary"
          aria-label="Fleet summary"
          class="mt-6 grid grid-cols-2 gap-3 lg:grid-cols-4"
        >
          <div class="marsad-card flex items-start justify-between p-4 sm:p-5">
            <div>
              <p class="text-[11px] font-semibold tracking-wider text-base-content/50 uppercase">
                Total hosts
              </p>
              <p
                id="report-summary-total"
                class="mt-1.5 font-mono text-[1.7rem] leading-none font-semibold tabular-nums"
              >
                {@report.summary.total}
              </p>
            </div>
            <span class="flex size-10 items-center justify-center rounded-xl bg-primary/10 text-primary">
              <.icon name="hero-server-stack" class="size-5" />
            </span>
          </div>
          <div class="marsad-card flex items-start justify-between p-4 sm:p-5">
            <div>
              <p class="text-[11px] font-semibold tracking-wider text-base-content/50 uppercase">
                Online
              </p>
              <p
                id="report-summary-online"
                class="mt-1.5 font-mono text-[1.7rem] leading-none font-semibold text-success tabular-nums"
              >
                {@report.summary.online}
              </p>
            </div>
            <span class="flex size-10 items-center justify-center rounded-xl bg-success/15 text-success">
              <.icon name="hero-signal" class="size-5" />
            </span>
          </div>
          <div class="marsad-card flex items-start justify-between p-4 sm:p-5">
            <div>
              <p class="text-[11px] font-semibold tracking-wider text-base-content/50 uppercase">
                Offline
              </p>
              <p
                id="report-summary-offline"
                class="mt-1.5 font-mono text-[1.7rem] leading-none font-semibold text-error tabular-nums"
              >
                {@report.summary.offline}
              </p>
            </div>
            <span class="flex size-10 items-center justify-center rounded-xl bg-error/15 text-error">
              <.icon name="hero-x-circle" class="size-5" />
            </span>
          </div>
          <div class="marsad-card flex items-start justify-between p-4 sm:p-5">
            <div>
              <p class="text-[11px] font-semibold tracking-wider text-base-content/50 uppercase">
                Unknown / other
              </p>
              <p
                id="report-summary-other"
                class="mt-1.5 font-mono text-[1.7rem] leading-none font-semibold tabular-nums"
              >
                {@report.summary.other}
              </p>
            </div>
            <span class="flex size-10 items-center justify-center rounded-xl bg-warning/15 text-warning">
              <.icon name="hero-question-mark-circle" class="size-5" />
            </span>
          </div>
        </section>

        <section class="mt-10">
          <h2 class="flex items-center gap-2 text-base font-semibold tracking-tight">
            <.icon name="hero-server-stack" class="size-4.5 text-base-content/40" /> Servers
          </h2>
          <div class="marsad-card mt-3 overflow-x-auto">
            <table
              id="report-servers"
              class="table table-sm w-full [&_th]:text-[11px] [&_th]:font-semibold [&_th]:tracking-wider [&_th]:text-base-content/50 [&_th]:uppercase"
            >
              <thead>
                <tr>
                  <th>Name</th>
                  <th>Host</th>
                  <th>Status</th>
                  <th>Load</th>
                  <th>Mem %</th>
                  <th>Disk %</th>
                  <th>Snapshot</th>
                </tr>
              </thead>
              <tbody>
                <tr
                  :for={{server, snapshot} <- server_rows(@report)}
                  id={"report-server-#{server.id}"}
                  class="transition-colors hover:bg-base-content/[0.03]"
                >
                  <td class="font-semibold">{server.name}</td>
                  <td class="font-mono text-xs text-base-content/60">
                    {server.username}@{server.host}:{server.port}
                  </td>
                  <td>
                    <span class={[
                      "badge badge-sm gap-1.5 font-medium capitalize",
                      server.status == "online" && "badge-success",
                      server.status == "offline" && "badge-error",
                      server.status not in ["online", "offline"] && "badge-ghost"
                    ]}>
                      <span class="size-1.5 rounded-full bg-current"></span>
                      {server.status || "unknown"}
                    </span>
                  </td>
                  <td class="font-mono text-xs tabular-nums">{snapshot_value(snapshot, :load1)}</td>
                  <td class="font-mono text-xs tabular-nums">{memory_pct(snapshot)}</td>
                  <td class="font-mono text-xs tabular-nums">
                    {snapshot_value(snapshot, :disk_pct)}
                  </td>
                  <td class="font-mono text-xs text-base-content/60 tabular-nums">
                    {snapshot_time(snapshot)}
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
          <p :if={@report.servers == []} class="mt-3 text-sm text-base-content/60">
            No servers in the fleet yet.
          </p>
        </section>

        <section class="mt-10">
          <h2 class="flex items-center gap-2 text-base font-semibold tracking-tight">
            <.icon name="hero-clock" class="size-4.5 text-base-content/40" /> Recent activity
          </h2>
          <ul id="report-activity" class="marsad-card mt-3 divide-y divide-base-content/8">
            <li
              :for={log <- @report.audits}
              id={"report-activity-#{log.id}"}
              class="flex flex-wrap items-baseline gap-x-3 gap-y-0.5 px-4 py-2.5 text-sm transition-colors hover:bg-base-content/[0.03] sm:px-5"
            >
              <span class="font-mono text-xs text-base-content/45 tabular-nums">
                {Calendar.strftime(log.inserted_at, "%m/%d %H:%M")}
              </span>
              <span class="font-semibold">{(log.server && log.server.name) || "deleted server"}</span>
              <span class="text-base-content/75">{log.action}</span>
              <span
                :if={log.container}
                class="truncate rounded-md bg-base-200 px-1.5 py-0.5 font-mono text-[11px] text-base-content/60"
              >
                {log.container}
              </span>
              <span :if={log.details} class="truncate text-xs text-base-content/50">
                {log.details}
              </span>
            </li>
          </ul>
          <p :if={@report.audits == []} class="mt-3 text-sm text-base-content/60">
            No activity recorded yet.
          </p>
        </section>
      </div>
    </Layouts.app>
    """
  end

  # Recipient/schedule come from Settings (shared with the scheduler);
  # last-sent is recorded by Reports.deliver/1.
  defp assign_email_config(socket) do
    socket
    |> assign(:email_recipient, Reports.scheduled_recipient())
    |> assign(:email_schedule, Reports.report_schedule())
    |> assign(:email_last_sent, Reports.report_last_sent_at())
  end

  defp email_status_message({_kind, message}), do: message

  defp email_status_class({:ok, _message}), do: "text-success"
  defp email_status_class({:error, _message}), do: "text-error"

  # Precomputed in Elixir (not in the template): {server, snapshot} pairs.
  defp server_rows(report) do
    Enum.map(report.servers, fn %{server: server, snapshot: snapshot} -> {server, snapshot} end)
  end

  defp snapshot_value(nil, _field), do: "—"
  defp snapshot_value(%{load1: value}, :load1), do: value |> Float.round(2) |> to_string()
  defp snapshot_value(%{disk_pct: value}, :disk_pct), do: value

  defp memory_pct(%{mem_total_mb: total, mem_used_mb: used})
       when is_integer(total) and total > 0 and is_integer(used) do
    round(used / total * 100)
  end

  defp memory_pct(_snapshot), do: "—"

  defp snapshot_time(nil), do: "—"
  defp snapshot_time(%{inserted_at: dt}), do: Calendar.strftime(dt, "%m/%d %H:%M")
end

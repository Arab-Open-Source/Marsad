defmodule Marsad.Reports do
  @moduledoc """
  Fleet report aggregation and export formats.

  A report is a plain map (`%{generated_at, summary, servers, audits}`)
  built from the current fleet state: every server paired with its latest
  metrics snapshot, status counts, and the most recent audit entries.
  Renderers turn that map into CSV (here), a printable HTML page
  (`MarsadWeb.ReportsLive`), or an email (`email_for/2`, `deliver/2`).
  """

  import Ecto.Query, warn: false

  alias Marsad.AuditLog
  alias Marsad.Fleet
  alias Marsad.Metrics
  alias Marsad.Repo

  @default_audit_limit 50

  @csv_header "name,host,port,username,auth_type,status,last_seen_at,load1,cores,mem_pct,disk_pct,snapshot_at"

  @doc """
  Builds the current fleet report.

  Options: `:audit_limit` (default #{@default_audit_limit}).

  Servers keep `Fleet.list_servers/0` order. Each entry is
  `%{server: %Server{}, snapshot: %Snapshot{} | nil}`.
  """
  def fleet_report(opts \\ []) do
    servers = Fleet.list_servers()

    %{
      generated_at: DateTime.utc_now(),
      summary: %{
        total: length(servers),
        online: Enum.count(servers, &(&1.status == "online")),
        offline: Enum.count(servers, &(&1.status == "offline")),
        other: Enum.count(servers, fn s -> s.status not in ["online", "offline"] end)
      },
      servers:
        Enum.map(servers, fn server ->
          %{server: server, snapshot: Metrics.latest_snapshot(server.id)}
        end),
      audits:
        Repo.all(
          from a in AuditLog,
            order_by: [desc: a.inserted_at],
            limit: ^Keyword.get(opts, :audit_limit, @default_audit_limit),
            preload: :server
        )
    }
  end

  @doc "Renders the server section of a report as CSV text with a header row."
  def servers_csv(report) do
    rows = Enum.map(report.servers, &server_row/1)
    Enum.join([@csv_header | rows], "\n") <> "\n"
  end

  alias Marsad.Mailer
  alias Marsad.Settings

  @doc """
  Builds the report email for `recipient` from a `fleet_report` map.

  Plain-text body carries the summary, one line per server and the recent
  activity; the HTML body carries the same servers as a table.
  """
  def email_for(report, recipient) do
    date = Calendar.strftime(report.generated_at, "%Y-%m-%d")
    from_address = Application.get_env(:marsad, :report_from, "marsad@localhost")

    %Swoosh.Email{}
    |> Swoosh.Email.from({"Marsad", from_address})
    |> Swoosh.Email.to(recipient)
    |> Swoosh.Email.subject("Marsad fleet report — #{date}")
    |> Swoosh.Email.text_body(text_body(report))
    |> Swoosh.Email.html_body(html_body(report))
  end

  @doc """
  Builds the current report and emails it to `recipient`.

  On success the send time is recorded in settings
  (`report_last_sent_at`) so the scheduler can compute cadence.
  Returns `{:ok, email}` or `{:error, reason}`.
  """
  def deliver(recipient) do
    report = fleet_report()

    case Mailer.deliver(email_for(report, recipient)) do
      {:ok, delivered} ->
        Settings.put("report_last_sent_at", DateTime.to_iso8601(report.generated_at))
        {:ok, delivered}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Whether a scheduled report of the given cadence (`"weekly"` / `"monthly"`)
  is due at `now`, given the last send time (`nil` = never sent).
  `"off"` (or anything unknown) is never due.
  """
  def due?("weekly", nil, _now), do: true
  def due?("weekly", last, now), do: DateTime.diff(now, last, :day) >= 7
  def due?("monthly", nil, _now), do: true
  def due?("monthly", last, now), do: DateTime.diff(now, last, :day) >= 30
  def due?(_schedule, _last, _now), do: false

  @doc "Configured scheduled-report recipient (`report_email` setting), or nil."
  def scheduled_recipient do
    case Settings.get("report_email") do
      nil -> nil
      value -> value |> String.trim() |> empty_to_nil()
    end
  end

  @doc "Configured report schedule (`report_schedule` setting, default `\"off\"`)."
  def report_schedule, do: Settings.get("report_schedule", "off")

  @doc "Stored ISO8601 last-send timestamp (`report_last_sent_at` setting), or nil."
  def report_last_sent_at, do: Settings.get("report_last_sent_at")

  @doc """
  Sends the scheduled report when one is configured and due.

  Returns `:sent`, `:not_due`, `:no_recipient`, or `{:error, reason}`.
  """
  def maybe_send_scheduled(now \\ DateTime.utc_now()) do
    schedule = report_schedule()
    last_sent = stored_datetime(report_last_sent_at())

    case scheduled_recipient() do
      nil ->
        :no_recipient

      recipient ->
        if due?(schedule, last_sent, now) do
          case deliver(recipient) do
            {:ok, _email} -> :sent
            {:error, reason} -> {:error, reason}
          end
        else
          :not_due
        end
    end
  end

  defp empty_to_nil(""), do: nil
  defp empty_to_nil(value), do: value

  defp stored_datetime(nil), do: nil

  defp stored_datetime(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp text_body(report) do
    summary = report.summary

    server_lines =
      Enum.map_join(report.servers, "\n", fn %{server: server, snapshot: snapshot} ->
        "- #{server.name} (#{server.status}) #{server.username}@#{server.host}:#{server.port} " <>
          snapshot_summary(snapshot)
      end)

    audit_lines =
      Enum.map_join(Enum.take(report.audits, 10), "\n", fn log ->
        "- #{Calendar.strftime(log.inserted_at, "%m/%d %H:%M")} " <>
          audit_actor(log) <> " #{log.action}" <> audit_detail(log)
      end)

    """
    Marsad fleet report — generated #{Calendar.strftime(report.generated_at, "%Y-%m-%d %H:%M UTC")}

    Summary: #{summary.total} hosts, #{summary.online} online, #{summary.offline} offline, #{summary.other} other

    Servers:
    #{server_lines}

    Recent activity:
    #{audit_lines}
    """
  end

  defp snapshot_summary(nil), do: "no snapshot"

  defp snapshot_summary(snapshot) do
    "load=#{number(snapshot.load1)} mem=#{memory_pct(snapshot)}% disk=#{integer(snapshot.disk_pct)}%"
  end

  defp audit_actor(%{server: %{name: name}}) when is_binary(name), do: name
  defp audit_actor(_log), do: "deleted server"

  defp audit_detail(%{container: container}) when is_binary(container) and container != "",
    do: " #{container}"

  defp audit_detail(_log), do: ""

  defp html_body(report) do
    rows =
      Enum.map_join(report.servers, "\n", fn %{server: server, snapshot: snapshot} ->
        "<tr><td>#{esc(server.name)}</td><td>#{esc(server.host)}:#{server.port}</td>" <>
          "<td>#{esc(server.status)}</td><td>#{esc(snapshot_summary(snapshot))}</td></tr>"
      end)

    """
    <p>Marsad fleet report — #{esc(Calendar.strftime(report.generated_at, "%Y-%m-%d %H:%M UTC"))}</p>
    <p>#{report.summary.total} hosts, #{report.summary.online} online, #{report.summary.offline} offline, #{report.summary.other} other</p>
    <table border="1" cellspacing="0" cellpadding="4">
      <tr><th>Name</th><th>Host</th><th>Status</th><th>Load / Mem / Disk</th></tr>
      #{rows}
    </table>
    """
  end

  defp esc(value) do
    value
    |> to_string()
    |> Phoenix.HTML.html_escape()
    |> Phoenix.HTML.safe_to_string()
  end

  defp server_row(%{server: server, snapshot: snapshot}) do
    [
      server.name,
      server.host,
      server.port,
      server.username,
      server.auth_type,
      server.status,
      iso8601(server.last_seen_at),
      number(snapshot && snapshot.load1),
      integer(snapshot && snapshot.cores),
      memory_pct(snapshot),
      integer(snapshot && snapshot.disk_pct),
      iso8601(snapshot && snapshot.inserted_at)
    ]
    |> Enum.map(&csv_escape/1)
    |> Enum.join(",")
  end

  defp memory_pct(%{mem_total_mb: total, mem_used_mb: used})
       when is_integer(total) and total > 0 and is_integer(used) do
    Integer.to_string(round(used / total * 100))
  end

  defp memory_pct(_snapshot), do: ""

  defp number(nil), do: ""
  defp number(value) when is_float(value), do: value |> Float.round(2) |> to_string()
  defp number(value), do: to_string(value)

  defp integer(nil), do: ""
  defp integer(value), do: Integer.to_string(value)

  defp iso8601(nil), do: ""
  defp iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp csv_escape(value) do
    text = to_string(value)

    if String.contains?(text, [",", "\"", "\n"]) do
      "\"" <> String.replace(text, "\"", "\"\"") <> "\""
    else
      text
    end
  end
end

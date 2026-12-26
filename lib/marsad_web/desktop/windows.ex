defmodule MarsadWeb.Desktop.Windows do
  @moduledoc """
  Window management for the desktop shell: open/focus/close bookkeeping over
  the `:windows` and `:focused_id` assigns, command-palette results, and the
  pure lookups the window chrome (titles, icons, pills) needs.

  Extracted from `MarsadWeb.DesktopLive` so the window rules can be unit
  tested without mounting the whole desktop. `DesktopLive` keeps one-line
  private delegations with the original names, so call sites and templates
  are untouched.
  """

  import Phoenix.Component, only: [assign: 3]

  # --- Window identity ------------------------------------------------------

  def terminal_window_id(%{assigns: %{active_server_id: nil}}), do: "terminal"
  def terminal_window_id(%{assigns: %{active_server_id: id}}), do: "terminal-#{id}"

  def find_window(socket, wid) do
    Enum.find(socket.assigns.windows, &(&1.id == wid))
  end

  def open_window(socket, id, app, server_id) do
    if Enum.any?(socket.assigns.windows, &(&1.id == id)) do
      focus(socket, id)
    else
      window = %{id: id, app: app, server_id: server_id}

      socket
      |> assign(:windows, socket.assigns.windows ++ [window])
      |> assign(:focused_id, id)
    end
  end

  def focus(socket, id) do
    if Enum.any?(socket.assigns.windows, &(&1.id == id)) do
      assign(socket, :focused_id, id)
    else
      socket
    end
  end

  def focused_fallback(windows, current, closed_id) do
    if current == closed_id do
      case List.last(windows) do
        nil -> nil
        w -> w.id
      end
    else
      current
    end
  end

  def running?(windows, app), do: Enum.any?(windows, &(&1.app == app))

  @doc "The app id of the focused window, or nil when nothing is focused."
  def focused_app_id(windows, focused_id) do
    case Enum.find(windows, &(&1.id == focused_id)) do
      %{app: app} -> app
      _ -> nil
    end
  end

  # --- Server lookups -------------------------------------------------------

  def server_for(nil, _assigns), do: nil

  def server_for(window, assigns) do
    sid = (window && window.server_id) || assigns.active_server_id
    if sid, do: Enum.find(assigns.servers, &(&1.id == sid)), else: nil
  end

  def terminal_server(%{server_id: nil}, _servers), do: nil

  def terminal_server(%{server_id: sid}, servers),
    do: Enum.find(servers, &(&1.id == sid))

  def active_peer(servers, id) do
    case Enum.find(servers, &(&1.id == id)) do
      nil -> "demo"
      s -> "#{s.username}@#{s.host}"
    end
  end

  # --- Window chrome --------------------------------------------------------

  def window_title(%{app: "terminal", server_id: nil}, _servers), do: "Terminal"

  def window_title(%{app: "terminal", server_id: sid}, servers) do
    case Enum.find(servers, &(&1.id == sid)) do
      nil -> "Terminal"
      s -> "Terminal — #{s.name}"
    end
  end

  def window_title(%{app: "servers"}, _), do: "Servers"
  def window_title(%{app: "settings"}, _), do: "Settings"
  def window_title(%{app: "docker"}, _), do: "Docker"
  def window_title(%{app: "systemd"}, _), do: "Systemd"
  def window_title(%{app: "nginx"}, _), do: "Nginx"
  def window_title(%{app: app}, _), do: String.capitalize(app)

  def window_icon(%{app: "terminal"}), do: "hero-command-line"
  def window_icon(%{app: "servers"}), do: "hero-server-stack"
  def window_icon(%{app: "files"}), do: "hero-folder"
  def window_icon(%{app: "monitor"}), do: "hero-chart-bar"
  def window_icon(%{app: "docker"}), do: "hero-cube"
  def window_icon(%{app: "systemd"}), do: "hero-adjustments-horizontal"
  def window_icon(%{app: "nginx"}), do: "hero-globe-alt"
  def window_icon(%{app: "settings"}), do: "hero-cog-6-tooth"
  def window_icon(_), do: "hero-window"

  def status_style("online"), do: {"bg-emerald-500", "st-online", "Online", true}
  def status_style("offline"), do: {"bg-red-500", "st-offline", "Offline", false}
  def status_style(_), do: {"bg-base-content/30", "text-base-content/50", "Unknown", false}

  # --- Command palette ------------------------------------------------------

  @palette_pages [
    %{
      kind: "page",
      id: "/overview",
      title: "Fleet Overview",
      subtitle: "Open the status dashboard",
      icon: "hero-chart-bar"
    },
    %{
      kind: "page",
      id: "/activity",
      title: "Activity Timeline",
      subtitle: "Browse the audit log",
      icon: "hero-clock"
    },
    %{
      kind: "page",
      id: "/snippets",
      title: "Runbooks",
      subtitle: "Saved commands & multi-run",
      icon: "hero-command-line"
    }
  ]

  def palette_results(query, apps, servers, snippets) do
    items =
      Enum.map(apps, fn app ->
        %{kind: "app", id: app.id, title: app.name, subtitle: "Open #{app.desc}", icon: app.icon}
      end) ++
        Enum.map(servers, fn s ->
          %{
            kind: "server",
            id: to_string(s.id),
            title: s.name,
            subtitle: "Open terminal on #{s.host}",
            icon: "hero-server"
          }
        end) ++
        @palette_pages ++
        Enum.map(snippets, fn snippet ->
          %{
            kind: "snippet",
            id: to_string(snippet.id),
            title: snippet.name,
            subtitle: "Runbook · #{snippet.category}",
            icon: "hero-play"
          }
        end)

    term = String.downcase(String.trim(query))

    items
    |> Enum.filter(fn item ->
      term == "" or String.contains?(String.downcase(item.title), term) or
        String.contains?(String.downcase(item.subtitle), term)
    end)
    |> Enum.take(20)
  end
end

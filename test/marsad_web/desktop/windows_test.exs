defmodule MarsadWeb.Desktop.WindowsTest do
  use ExUnit.Case, async: true

  alias MarsadWeb.Desktop.Windows

  @apps [
    %{id: "terminal", name: "Terminal", icon: "hero-command-line", desc: "SSH terminal"},
    %{id: "docker", name: "Docker", icon: "hero-cube", desc: "Container management"}
  ]

  @servers [
    %{id: 7, name: "prod-1", host: "10.0.0.7", username: "deploy", port: 22},
    %{id: 9, name: "staging", host: "10.0.0.9", username: "root", port: 2222}
  ]

  @snippets [
    %{id: 3, name: "Restart nginx", category: "web"}
  ]

  defp socket(assigns) do
    defaults = %{
      windows: [],
      focused_id: nil,
      active_server_id: nil,
      servers: [],
      __changed__: %{}
    }

    %Phoenix.LiveView.Socket{assigns: Map.merge(defaults, assigns)}
  end

  describe "palette_results/4" do
    test "includes apps, servers, pages and snippets for an empty query" do
      results = Windows.palette_results("", @apps, @servers, @snippets)
      kinds = Enum.map(results, & &1.kind)

      assert %{kind: "app", title: "Terminal"} = Enum.find(results, &(&1.id == "terminal"))
      assert "app" in kinds
      assert "server" in kinds
      assert "page" in kinds
      assert "snippet" in kinds
      assert length(results) == 2 + 2 + 3 + 1
    end

    test "matches case-insensitively against title and subtitle" do
      results = Windows.palette_results("PROD", @apps, @servers, @snippets)
      assert [%{kind: "server", title: "prod-1"}] = results

      results = Windows.palette_results("container", @apps, @servers, @snippets)
      assert [%{kind: "app", title: "Docker"}] = results
    end

    test "trims the query and caps results at 20" do
      many_servers =
        for i <- 1..30, do: %{id: i, name: "srv-#{i}", host: "h#{i}", username: "u", port: 22}

      results = Windows.palette_results("  srv  ", [], many_servers, [])
      assert length(results) == 20
    end

    test "server entries carry string ids and terminal subtitles" do
      [entry] = Windows.palette_results("staging", [], @servers, [])
      assert entry.id == "9"
      assert entry.subtitle == "Open terminal on 10.0.0.9"
      assert entry.icon == "hero-server"
    end
  end

  describe "window_title/2 and window_icon/1" do
    test "terminal without a server is plain Terminal" do
      assert Windows.window_title(%{app: "terminal", server_id: nil}, @servers) == "Terminal"
    end

    test "terminal with a server names it, unknown servers fall back" do
      assert Windows.window_title(%{app: "terminal", server_id: 7}, @servers) ==
               "Terminal — prod-1"

      assert Windows.window_title(%{app: "terminal", server_id: 404}, @servers) == "Terminal"
    end

    test "known apps title-case themselves, others capitalize" do
      assert Windows.window_title(%{app: "servers"}, []) == "Servers"
      assert Windows.window_title(%{app: "settings"}, []) == "Settings"
      assert Windows.window_title(%{app: "docker"}, []) == "Docker"
      assert Windows.window_title(%{app: "systemd"}, []) == "Systemd"
      assert Windows.window_title(%{app: "nginx"}, []) == "Nginx"
      assert Windows.window_title(%{app: "files"}, []) == "Files"
    end

    test "icons map per app with a generic fallback" do
      assert Windows.window_icon(%{app: "terminal"}) == "hero-command-line"
      assert Windows.window_icon(%{app: "files"}) == "hero-folder"
      assert Windows.window_icon(%{app: "monitor"}) == "hero-chart-bar"
      assert Windows.window_icon(%{app: "bogus"}) == "hero-window"
    end
  end

  describe "running?/2" do
    test "detects open apps" do
      windows = [%{id: "docker", app: "docker", server_id: nil}]
      assert Windows.running?(windows, "docker")
      refute Windows.running?(windows, "nginx")
      refute Windows.running?([], "docker")
    end
  end

  describe "focused_fallback/3" do
    test "keeps current focus when another window closes" do
      windows = [%{id: "a"}, %{id: "b"}]
      assert Windows.focused_fallback(windows, "a", "b") == "a"
    end

    test "falls back to the last remaining window" do
      windows = [%{id: "a"}, %{id: "b"}]
      assert Windows.focused_fallback(windows, "b", "b") == "b"
    end

    test "returns nil when no windows remain" do
      assert Windows.focused_fallback([], "a", "a") == nil
    end
  end

  describe "server_for/2 and terminal_server/2" do
    test "nil window or server-less terminal has no server" do
      assigns = %{active_server_id: nil, servers: @servers}
      assert Windows.server_for(nil, assigns) == nil
      assert Windows.terminal_server(%{server_id: nil}, @servers) == nil
    end

    test "window server_id wins, otherwise the active server is used" do
      assigns = %{active_server_id: 9, servers: @servers}
      assert Windows.server_for(%{server_id: 7}, assigns).name == "prod-1"
      assert Windows.server_for(%{server_id: nil}, assigns).name == "staging"
      assert Windows.server_for(nil, assigns) == nil
    end

    test "unknown ids resolve to nil" do
      assigns = %{active_server_id: 404, servers: @servers}
      assert Windows.server_for(%{server_id: nil}, assigns) == nil
      assert Windows.terminal_server(%{server_id: 404}, @servers) == nil
    end
  end

  describe "active_peer/2 and status_style/1" do
    test "active_peer formats user@host or demo" do
      assert Windows.active_peer(@servers, 7) == "deploy@10.0.0.7"
      assert Windows.active_peer(@servers, nil) == "demo"
      assert Windows.active_peer(@servers, 404) == "demo"
    end

    test "status_style covers online, offline and unknown" do
      assert Windows.status_style("online") == {"bg-emerald-500", "st-online", "Online", true}
      assert Windows.status_style("offline") == {"bg-red-500", "st-offline", "Offline", false}

      assert Windows.status_style("pending") ==
               {"bg-base-content/30", "text-base-content/50", "Unknown", false}
    end
  end

  describe "terminal_window_id/1" do
    test "demo terminal is unversioned, server terminals are suffixed" do
      assert Windows.terminal_window_id(socket(%{active_server_id: nil})) == "terminal"
      assert Windows.terminal_window_id(socket(%{active_server_id: 7})) == "terminal-7"
    end
  end

  describe "open_window/4, focus/2 and find_window/2" do
    test "opening a new window appends it and focuses it" do
      socket = Windows.open_window(socket(%{}), "docker", "docker", nil)
      assert [%{id: "docker", app: "docker", server_id: nil}] = socket.assigns.windows
      assert socket.assigns.focused_id == "docker"
    end

    test "re-opening an existing window only refocuses it" do
      socket =
        socket(%{
          windows: [%{id: "docker", app: "docker", server_id: nil}],
          focused_id: nil
        })
        |> Windows.open_window("docker", "docker", 7)

      assert [%{id: "docker", server_id: nil}] = socket.assigns.windows
      assert socket.assigns.focused_id == "docker"
    end

    test "focus ignores unknown windows" do
      socket = socket(%{windows: [%{id: "a", app: "files", server_id: nil}], focused_id: "a"})
      assert Windows.focus(socket, "missing").assigns.focused_id == "a"
      assert Windows.focus(socket, "a").assigns.focused_id == "a"
    end

    test "find_window returns the window or nil" do
      socket = socket(%{windows: [%{id: "a", app: "files", server_id: nil}]})
      assert Windows.find_window(socket, "a").app == "files"
      assert Windows.find_window(socket, "missing") == nil
    end
  end
end

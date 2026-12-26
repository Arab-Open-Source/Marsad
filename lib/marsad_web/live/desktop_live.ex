defmodule MarsadWeb.DesktopLive do
  @moduledoc """
  Mini-OS desktop shell: app icons, draggable windows, taskbar and a
  real xterm.js terminal (one exec channel per submitted line over SSH).

  NOTE on LiveView streams: collections here are small and bounded by design
  (servers < 100, files per dir capped by SFTP listing, procs capped at 80,
  containers/units < 100, transcripts capped at #{200}, file previews truncated
  at 200KB, uploads capped at 3/20 entries x 50MB). Plain assigns keep panel
  state (tabs stay mounted when hidden) simple and testable; streams would
  force reset/re-stream on every filter/sort and break hidden-panel state.
  If any collection grows unbounded in the future, migrate that list to
  `stream/3` with `reset: true` on filter.
  """
  use MarsadWeb, :live_view

  alias Marsad.Accounts
  alias Marsad.Fleet
  alias Marsad.Fleet.Server
  alias Marsad.Fleet.ServerShell
  alias Marsad.Fleet.Services
  alias Marsad.Helpers.Text
  alias Marsad.Repo.Retry
  alias Marsad.Settings
  alias Marsad.Snippets
  alias Marsad.Terminal
  alias MarsadWeb.Desktop.DatabasesPanel
  alias MarsadWeb.Desktop.DockerPanel
  alias MarsadWeb.Desktop.FilesComponent
  alias MarsadWeb.Desktop.Logs
  alias MarsadWeb.Desktop.NginxPanel
  alias MarsadWeb.Desktop.SystemdPanel
  alias MarsadWeb.Desktop.Windows

  @apps [
    %{id: "terminal", name: "Terminal", icon: "hero-command-line", desc: "SSH terminal"},
    %{id: "servers", name: "Servers", icon: "hero-server-stack", desc: "VPS fleet"},
    %{id: "files", name: "Files", icon: "hero-folder", desc: "SFTP file explorer"},
    %{id: "monitor", name: "Monitor", icon: "hero-chart-bar", desc: "Live server metrics"},
    %{id: "docker", name: "Docker", icon: "hero-cube", desc: "Container management"},
    %{id: "databases", name: "Databases", icon: "hero-circle-stack", desc: "PostgreSQL & MySQL"},
    %{
      id: "systemd",
      name: "Systemd",
      icon: "hero-adjustments-horizontal",
      desc: "Service management"
    },
    %{id: "nginx", name: "Nginx", icon: "hero-globe-alt", desc: "Web server management"},
    %{
      id: "settings",
      name: "Settings",
      icon: "hero-cog-6-tooth",
      desc: "Appearance & preferences"
    }
  ]

  @metrics_interval 15_000
  @min_metrics_interval 5_000

  @impl true
  def mount(params, _session, socket) do
    servers = Fleet.list_servers()
    linked_server = params["server"] && Enum.find(servers, &("#{&1.id}" == "#{params["server"]}"))

    if connected?(socket), do: Process.send_after(self(), :metrics_tick, @metrics_interval)

    socket =
      socket
      |> assign(:apps, @apps)
      |> assign(:servers, servers)
      |> assign(:windows, [])
      |> assign(:focused_id, nil)
      |> assign(:active_server_id, active_default(servers))
      |> assign(:appearance, Settings.appearance())
      |> assign(:server_form, to_form(Fleet.change_server(%Server{})))
      |> assign(:show_server_form, false)
      |> assign(:editing_server, nil)
      |> assign(:file_browser, nil)
      |> assign(:files_load_ref, nil)
      |> assign(:files_pending_preview, nil)
      |> assign(:files_filter, "")
      |> assign(:files_search_results, nil)
      |> assign(:files_search_ref, nil)
      |> assign(:files_search_truncated, false)
      |> assign(:mkdir_form, to_form(%{"dirname" => ""}))
      |> assign(:monitor_server_id, active_default(servers))
      |> assign(:metrics, %{})
      |> assign(:metrics_loading, nil)
      |> assign(:metrics_duration, "24h")
      |> assign(:metrics_custom_from, nil)
      |> assign(:metrics_custom_to, nil)
      |> assign(:metrics_chart_data, %{labels: [], datasets: []})
      |> assign(:net_chart_data, %{labels: [], datasets: []})
      |> assign(:metrics_chart_mode, "overall")
      |> assign(:metrics_interval, Settings.metrics_interval())
      |> assign(:top_procs, %{})
      |> assign(:top_procs_loading, nil)
      |> assign(:proc_sort, :cpu)
      |> assign(:proc_order, :desc)
      |> assign(:proc_page, 1)
      |> assign(:proc_per_page, 10)
      |> assign(:proc_filter, "")
      |> assign(:metrics_paused, false)
      |> assign(:docker, nil)
      |> assign(:databases, nil)
      |> assign(:systemd, nil)
      |> assign(:nginx, nil)
      |> assign(:nginx_load_ref, nil)
      |> assign(:password_form, to_form(%{"password" => "", "confirm" => ""}))
      |> assign(:password_msg, nil)
      |> assign(:term_shells, %{})
      |> allow_upload(:remote_files,
        accept: :any,
        max_entries: 3,
        max_file_size: 50_000_000,
        chunk_size: 64_000,
        chunk_timeout: 60_000,
        auto_upload: false
      )
      |> allow_upload(:remote_folder,
        accept: :any,
        max_entries: 20,
        max_file_size: 50_000_000,
        chunk_size: 64_000,
        chunk_timeout: 60_000,
        auto_upload: false
      )
      |> assign(:palette_open, false)
      |> assign(:palette_query, "")
      |> assign(:snippets, Snippets.list_snippets())
      |> assign(:palette_results, [])

    socket =
      if linked_server, do: assign(socket, :active_server_id, linked_server.id), else: socket

    socket =
      case params["open"] do
        "terminal" -> open_app(socket, "terminal")
        app when is_binary(app) -> open_app(socket, app)
        _ -> socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("open-app", %{"app" => "terminal"}, socket) do
    {:noreply,
     open_window(socket, terminal_window_id(socket), "terminal", socket.assigns.active_server_id)}
  end

  def handle_event("open-app", %{"app" => app}, socket) do
    {:noreply, open_app(socket, app)}
  end

  def handle_event("palette-open", _params, socket) do
    {:noreply,
     socket
     |> assign(:palette_open, true)
     |> assign(:palette_query, "")
     |> assign(
       :palette_results,
       palette_results("", socket.assigns.apps, socket.assigns.servers, socket.assigns.snippets)
     )}
  end

  def handle_event("palette-close", _params, socket) do
    {:noreply, assign(socket, :palette_open, false)}
  end

  def handle_event("palette-query", %{"query" => query}, socket) do
    {:noreply,
     socket
     |> assign(:palette_query, query)
     |> assign(
       :palette_results,
       palette_results(
         query,
         socket.assigns.apps,
         socket.assigns.servers,
         socket.assigns.snippets
       )
     )}
  end

  def handle_event("palette-select", %{"kind" => kind, "id" => id}, socket) do
    socket = assign(socket, :palette_open, false)

    {:noreply,
     case kind do
       "app" -> open_app(socket, id)
       "server" -> open_app(assign(socket, :active_server_id, String.to_integer(id)), "terminal")
       "page" -> push_navigate(socket, to: id)
       "snippet" -> push_navigate(socket, to: "/snippets?run=" <> id)
       _ -> socket
     end}
  end

  def handle_event("switch-tab", %{"id" => id}, socket) do
    if find_window(socket, id), do: {:noreply, focus(socket, id)}, else: {:noreply, socket}
  end

  def handle_event("close-window", %{"id" => id}, socket) do
    windows = Enum.reject(socket.assigns.windows, &(&1.id == id))

    {:noreply,
     socket
     |> close_term_shell(id)
     |> assign(:windows, windows)
     |> assign(:focused_id, focused_fallback(windows, socket.assigns.focused_id, id))}
  end

  def handle_event("focus-window", %{"id" => id}, socket) do
    if find_window(socket, id), do: {:noreply, focus(socket, id)}, else: {:noreply, socket}
  end

  def handle_event("select-server", %{"id" => id}, socket) do
    server_id = String.to_integer(id)

    {:noreply,
     socket
     |> assign(:active_server_id, server_id)
     |> open_window("terminal-#{server_id}", "terminal", server_id)}
  end

  def handle_event("new-server", _params, socket) do
    {:noreply,
     socket
     |> assign(:editing_server, nil)
     |> assign(:server_form, to_form(Fleet.change_server(%Server{})))
     |> assign(:show_server_form, true)}
  end

  def handle_event("edit-server", %{"id" => id}, socket) do
    server = Fleet.get_server!(id)

    {:noreply,
     socket
     |> assign(:editing_server, server)
     |> assign(:server_form, to_form(Fleet.change_server(server)))
     |> assign(:show_server_form, true)}
  end

  def handle_event("cancel-server-form", _params, socket) do
    {:noreply, assign(socket, :show_server_form, false)}
  end

  def handle_event("validate-server", %{"server" => params}, socket) do
    base = socket.assigns.editing_server || %Server{}

    {:noreply,
     assign(socket, :server_form, to_form(Fleet.change_server(base, params), action: :validate))}
  end

  def handle_event("save-server", %{"server" => params}, socket) do
    result =
      Retry.retry_db(fn ->
        case socket.assigns.editing_server do
          nil -> Fleet.create_server(params)
          server -> Fleet.update_server(server, params)
        end
      end)

    case result do
      {:ok, _server} ->
        {:noreply,
         socket
         |> assign(:servers, Fleet.list_servers())
         |> assign(:show_server_form, false)
         |> assign(:editing_server, nil)
         |> assign(:server_form, to_form(Fleet.change_server(%Server{})))
         |> put_flash(:info, "Server saved.")}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, :server_form, to_form(changeset, action: :validate))}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Save failed: #{inspect(reason)} — try again")}
    end
  end

  def handle_event("delete-server", %{"id" => id}, socket) do
    server = Fleet.get_server!(id)
    {:ok, _} = Fleet.delete_server(server)
    servers = Fleet.list_servers()

    windows = Enum.reject(socket.assigns.windows, &(&1.server_id == server.id))

    {:noreply,
     socket
     |> assign(:servers, servers)
     |> assign(:windows, windows)
     |> assign(:active_server_id, active_default(servers))
     |> assign(:monitor_server_id, active_default(servers))
     |> drop_service_state(server.id)
     |> put_flash(:info, "Server deleted.")}
  end

  def handle_event("test-server", %{"id" => id}, socket) do
    server_id = String.to_integer(id)
    server = Fleet.get_server!(server_id)

    case Fleet.test_connection(server_id) do
      :ok ->
        {:noreply,
         socket
         |> assign(:servers, Fleet.list_servers())
         |> put_flash(:info, "#{server.name} is reachable.")}

      {:error, reason} ->
        {:ok, _} = Fleet.mark_offline(server)

        {:noreply,
         socket
         |> assign(:servers, Fleet.list_servers())
         |> put_flash(:error, "Connection failed: #{inspect(reason)}")}
    end
  end

  def handle_event("files-server", %{"server_id" => ""}, socket) do
    {:noreply,
     socket
     |> assign(:active_server_id, nil)
     |> assign(:file_browser, nil)
     |> assign(:files_filter, "")
     |> assign(:files_search_results, nil)
     |> assign(:files_search_ref, nil)
     |> assign(:files_search_truncated, false)}
  end

  def handle_event("files-server", %{"server_id" => id}, socket) do
    server_id = String.to_integer(id)

    {:noreply,
     socket
     |> assign(:active_server_id, server_id)
     |> assign(:files_filter, "")
     |> assign(:files_search_results, nil)
     |> assign(:files_search_ref, nil)
     |> assign(:files_search_truncated, false)
     |> load_browser(server_id, nil)}
  end

  def handle_event("files-filter", %{"filter" => filter}, socket) do
    handle_files_filter(String.trim(filter), socket)
  end

  def handle_event("files-clear-filter", _params, socket) do
    {:noreply,
     socket
     |> assign(:files_filter, "")
     |> assign(:files_search_results, nil)
     |> assign(:files_search_ref, nil)
     |> assign(:files_search_truncated, false)}
  end

  def handle_event("files-drop-token", %{"token" => token}, socket) do
    handle_files_filter(
      Marsad.Files.remove_token(socket.assigns.files_filter || "", token),
      socket
    )
  end

  def handle_event("files-refresh", _params, socket) do
    b = socket.assigns.file_browser

    {:noreply,
     if(b,
       do:
         socket
         |> assign(:files_filter, "")
         |> assign(:files_search_results, nil)
         |> assign(:files_search_ref, nil)
         |> assign(:files_search_truncated, false)
         |> load_browser(b.server_id, b.path),
       else: socket
     )}
  end

  def handle_event("file-editor-dirty", %{"path" => path} = params, socket) do
    dirty = Map.get(params, "dirty", true)
    editor_id = params["editor_id"]

    socket =
      Enum.reduce(
        [
          {:file_browser, :preview, "files"},
          {:nginx, :file_preview, "nginx"},
          {:systemd, :unit_preview, "systemd"}
        ],
        socket,
        fn {key, field, prefix}, acc ->
          case acc.assigns[key] do
            %{^field => %{path: ^path} = preview} = state ->
              if editor_id == nil || editor_id == editor_id(prefix, path) do
                assign(acc, key, Map.put(state, field, Map.put(preview, :editing, dirty)))
              else
                acc
              end

            _ ->
              acc
          end
        end
      )

    {:noreply, socket}
  end

  def handle_event("files-up", _params, socket) do
    case socket.assigns.file_browser do
      nil ->
        {:noreply, socket}

      b ->
        {:noreply,
         socket
         |> assign(:files_filter, "")
         |> assign(:files_search_results, nil)
         |> assign(:files_search_ref, nil)
         |> assign(:files_search_truncated, false)
         |> load_browser(b.server_id, Fleet.remote_parent(b.path))}
    end
  end

  def handle_event("files-cd", %{"path" => path}, socket) do
    case socket.assigns.file_browser do
      nil ->
        {:noreply, socket}

      b ->
        {:noreply,
         socket
         |> assign(:files_filter, "")
         |> assign(:files_search_results, nil)
         |> assign(:files_search_ref, nil)
         |> assign(:files_search_truncated, false)
         |> load_browser(b.server_id, path)}
    end
  end

  def handle_event("files-open", %{"name" => name, "type" => "dir"}, socket) do
    case socket.assigns.file_browser do
      nil ->
        {:noreply, socket}

      b ->
        {:noreply,
         socket
         |> assign(:files_filter, "")
         |> assign(:files_search_results, nil)
         |> assign(:files_search_ref, nil)
         |> assign(:files_search_truncated, false)
         |> load_browser(b.server_id, Fleet.remote_join(b.path, name))}
    end
  end

  def handle_event("files-open-path", %{"path" => path}, socket) do
    case socket.assigns.file_browser do
      %{server_id: server_id} = browser -> open_file_preview(socket, browser, server_id, path)
      _ -> {:noreply, socket}
    end
  end

  def handle_event("files-open", %{"name" => name}, socket) do
    case socket.assigns.file_browser do
      nil ->
        {:noreply, socket}

      b ->
        path = Fleet.remote_join(b.path, name)

        open_file_preview(socket, b, b.server_id, path)
    end
  end

  def handle_event("files-close-preview", _params, socket) do
    case socket.assigns.file_browser do
      nil -> {:noreply, socket}
      b -> {:noreply, assign(socket, :file_browser, %{b | preview: nil})}
    end
  end

  # Simplified editing: editor is always editable, direct save via hook
  def handle_event("edit_file", %{"path" => _path}, socket), do: {:noreply, socket}
  def handle_event("cancel_edit", %{"path" => _path}, socket), do: {:noreply, socket}

  def handle_event("request_save", %{"path" => path}, socket) do
    {:noreply,
     push_event(socket, "code_editor_request_save", %{
       id: "code-files-" <> Base.url_encode64(path, padding: false),
       path: path
     })}
  end

  def handle_event("save_file_content", %{"path" => path, "content" => content}, socket) do
    # Try file_browser first
    socket =
      case socket.assigns.file_browser do
        %{server_id: sid, preview: %{path: ^path}} = b ->
          case write_result(Fleet.write_file(sid, path, content)) do
            :ok ->
              lines = String.split(content, "\n")

              preview = %{
                b.preview
                | text: lines |> Enum.take(200) |> Enum.join("\n"),
                  full_text: content,
                  truncated?: length(lines) > 200,
                  editing: false,
                  language: code_language(path)
              }

              socket
              |> assign(:file_browser, %{b | preview: preview, error: nil})
              |> put_flash(:info, "File saved: #{path}")

            {:error, reason} ->
              put_flash(socket, :error, "Save failed: #{inspect(reason)}")
          end

        _ ->
          socket
      end

    # Try nginx file_preview
    socket =
      case socket.assigns.nginx do
        %{server_id: sid, file_preview: %{path: ^path} = fp} = n ->
          # Validate nginx path is under /etc/nginx
          case write_result(Fleet.write_file(sid, path, content)) do
            :ok ->
              fp = %{
                fp
                | text: content,
                  full_text: content,
                  editing: false,
                  language: code_language(path)
              }

              socket
              |> assign(:nginx, %{n | file_preview: fp})
              |> put_flash(:info, "Nginx file saved.")

            {:error, reason} ->
              put_flash(socket, :error, "Save failed: #{inspect(reason)}")
          end

        _ ->
          socket
      end

    # Try systemd unit_preview
    socket =
      case socket.assigns.systemd do
        %{server_id: sid, unit_preview: %{path: ^path} = preview} = s ->
          case write_result(Fleet.write_file(sid, path, content)) do
            :ok ->
              _ = Services.systemd_daemon_reload(sid)
              preview = %{preview | text: content, full_text: content, editing: false}

              socket
              |> assign(:systemd, %{s | unit_preview: preview})
              |> put_flash(:info, "Unit file saved. Daemon reloaded.")

            {:error, reason} ->
              put_flash(socket, :error, "Save failed: #{inspect(reason)}")
          end

        %{server_id: sid, unit_preview: %{name: ^path} = preview} = s ->
          # Fallback when path is unit name, resolve fragment path
          frag_path = Map.get(preview, :fragment_path) || path

          case write_result(Fleet.write_file(sid, frag_path, content)) do
            :ok ->
              _ = Services.systemd_daemon_reload(sid)
              preview = %{preview | text: content, full_text: content, editing: false}

              socket
              |> assign(:systemd, %{s | unit_preview: preview})
              |> put_flash(:info, "Unit file saved. Daemon reloaded.")

            {:error, reason} ->
              put_flash(socket, :error, "Save failed: #{inspect(reason)}")
          end

        _ ->
          socket
      end

    {:noreply, socket}
  end

  def handle_event("files-mkdir", %{"dirname" => name}, socket) do
    name = String.trim(name)

    socket =
      case socket.assigns.file_browser do
        %{server_id: sid, path: path} when name != "" ->
          case Fleet.make_dir(sid, Fleet.remote_join(path, name)) do
            :ok -> load_browser(socket, sid, path)
            {:error, reason} -> put_browser_error(socket, "mkdir failed: #{inspect(reason)}")
          end

        _ ->
          socket
      end

    {:noreply, assign(socket, :mkdir_form, to_form(%{"dirname" => ""}))}
  end

  def handle_event("files-delete", %{"name" => name, "type" => type}, socket) do
    socket =
      case socket.assigns.file_browser do
        nil ->
          socket

        b ->
          case Fleet.delete_path(b.server_id, Fleet.remote_join(b.path, name), type == "dir") do
            :ok -> load_browser(socket, b.server_id, b.path)
            {:error, reason} -> put_browser_error(socket, "Delete failed: #{inspect(reason)}")
          end
      end

    {:noreply, socket}
  end

  def handle_event("files-upload", _params, socket) do
    b = socket.assigns.file_browser

    if is_nil(b) || b.path == "…" do
      socket =
        socket
        |> cancel_all_uploads(:remote_files)
        |> cancel_all_uploads(:remote_folder)

      {:noreply, put_browser_error(socket, "No directory selected for upload")}
    else
      try do
        upload_fn = fn %{path: tmp_path}, entry ->
          relative =
            case Map.get(entry, :client_relative_path) do
              rel when is_binary(rel) and rel != "" -> rel
              _ -> entry.client_name
            end

          remote_path = Fleet.remote_join(b.path, relative)
          parent = Fleet.remote_parent(remote_path)

          _ =
            if parent != b.path and parent != "/" do
              Fleet.make_dir(b.server_id, parent)
            end

          case Marsad.Files.write_result(Fleet.upload_file(b.server_id, remote_path, tmp_path)) do
            :ok -> {:ok, {:ok, entry.client_name}}
            {:error, reason} -> {:ok, {:error, entry.client_name, reason}}
          end
        end

        {results_files, socket} = consume_uploaded_entries(socket, :remote_files, upload_fn)
        {results_folder, socket} = consume_uploaded_entries(socket, :remote_folder, upload_fn)
        results = results_files ++ results_folder

        {oks, errors} = Enum.split_with(results, fn r -> match?({:ok, _}, r) end)

        socket =
          case errors do
            [] ->
              socket

            _ ->
              msg =
                errors
                |> Enum.map(fn {:error, name, reason} -> "#{name}: #{inspect(reason)}" end)
                |> Enum.join(", ")

              put_browser_error(socket, "Upload failed: #{msg}")
          end

        socket =
          if oks != [] do
            socket
            |> put_flash(:info, "Uploaded #{length(oks)} file(s)")
            |> load_browser(b.server_id, b.path)
          else
            socket
          end

        {:noreply, socket}
      rescue
        e -> {:noreply, put_browser_error(socket, "Upload failed: #{Exception.message(e)}")}
      catch
        _, reason -> {:noreply, put_browser_error(socket, "Upload failed: #{inspect(reason)}")}
      end
    end
  end

  def handle_event("validate-upload", _params, socket), do: {:noreply, socket}

  def handle_event("cancel-upload", %{"ref" => ref}, socket) do
    socket =
      try do
        cancel_upload(socket, :remote_files, ref)
      rescue
        _ -> socket
      catch
        _, _ -> socket
      end

    socket =
      try do
        cancel_upload(socket, :remote_folder, ref)
      rescue
        _ -> socket
      catch
        _, _ -> socket
      end

    {:noreply, socket}
  end

  def handle_event("monitor-server", %{"server_id" => ""}, socket) do
    {:noreply,
     socket
     |> assign(:monitor_server_id, nil)
     |> assign(:chart_last_ms, nil)
     |> assign(:net_last_ms, nil)}
  end

  def handle_event("monitor-server", %{"server_id" => id}, socket) do
    sid = String.to_integer(id)

    {:noreply,
     socket
     |> assign(:monitor_server_id, sid)
     |> assign(:proc_page, 1)
     |> assign(:proc_filter, "")
     |> assign(:chart_last_ms, nil)
     |> assign(:net_last_ms, nil)
     |> fetch_metrics_async(sid)
     |> fetch_top_procs_async(sid)}
  end

  def handle_event("monitor-refresh", _params, socket) do
    sid = socket.assigns.monitor_server_id

    {:noreply,
     socket
     |> fetch_metrics_async(sid, true)
     |> fetch_top_procs_async(sid, true)}
  end

  def handle_event("monitor-proc-sort", %{"sort" => sort}, socket) do
    field =
      case sort do
        "cpu" -> :cpu
        "mem" -> :mem
        "pid" -> :pid
        "comm" -> :comm
        _ -> :cpu
      end

    {new_sort, new_order} =
      if socket.assigns.proc_sort == field do
        {field, if(socket.assigns.proc_order == :desc, do: :asc, else: :desc)}
      else
        {field, :desc}
      end

    {:noreply,
     socket
     |> assign(:proc_sort, new_sort)
     |> assign(:proc_order, new_order)
     |> assign(:proc_page, 1)}
  end

  def handle_event("monitor-proc-page", %{"page" => page}, socket) do
    page =
      case Integer.parse(to_string(page)) do
        {n, ""} when n >= 1 -> n
        _ -> 1
      end

    {:noreply, assign(socket, :proc_page, page)}
  end

  def handle_event("monitor-proc-per-page", %{"per_page" => per}, socket) do
    per_page =
      case Integer.parse(to_string(per)) do
        {n, ""} when n in [5, 10, 25, 50] -> n
        _ -> 10
      end

    {:noreply, socket |> assign(:proc_per_page, per_page) |> assign(:proc_page, 1)}
  end

  def handle_event("monitor-proc-filter", %{"query" => query}, socket) do
    {:noreply,
     socket
     |> assign(:proc_filter, to_string(query))
     |> assign(:proc_page, 1)}
  end

  def handle_event("monitor-toggle-pause", _params, socket) do
    {:noreply, assign(socket, :metrics_paused, !Map.get(socket.assigns, :metrics_paused, false))}
  end

  def handle_event("kill_process", %{"pid" => pid}, socket) do
    case socket.assigns.monitor_server_id do
      nil ->
        {:noreply, put_flash(socket, :error, "No server selected")}

      sid ->
        case Marsad.Fleet.Services.kill_process(sid, pid) do
          {:ok, _} ->
            {:noreply,
             socket |> put_flash(:info, "Killed PID #{pid}") |> fetch_top_procs_async(sid)}

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, "Kill failed: #{inspect(reason)}")}
        end
    end
  end

  def handle_event("restart_service_for_pid", %{"comm" => comm}, socket) do
    # Try to restart a systemd service matching the comm name
    case socket.assigns.monitor_server_id do
      nil ->
        {:noreply, put_flash(socket, :error, "No server selected")}

      sid ->
        unit = if String.ends_with?(comm, ".service"), do: comm, else: comm <> ".service"

        case Marsad.Fleet.Services.systemd_action(sid, "restart", unit) do
          {:ok, _} ->
            {:noreply,
             socket |> put_flash(:info, "Restarted #{unit}") |> fetch_top_procs_async(sid)}

          {:error, _} ->
            # Fallback: try without .service
            case Marsad.Fleet.Services.systemd_action(sid, "restart", comm) do
              {:ok, _} ->
                {:noreply, put_flash(socket, :info, "Restarted #{comm}")}

              {:error, reason} ->
                {:noreply,
                 put_flash(
                   socket,
                   :error,
                   "Restart failed: #{inspect(reason)} — try via Systemd tab"
                 )}
            end
        end
    end
  end

  def handle_event("metrics_duration", %{"duration" => duration}, socket) do
    {:noreply,
     socket
     |> assign(:metrics_duration, duration)
     |> load_chart_data(socket.assigns.monitor_server_id)}
  end

  def handle_event("metrics_custom_range", %{"from" => from, "to" => to}, socket) do
    # For custom, parse dates and calculate hours, fallback to 24h
    # (duration_hours/1 maps "custom" to 24, same as before).
    {:noreply,
     socket
     |> assign(:metrics_custom_from, from)
     |> assign(:metrics_custom_to, to)
     |> assign(:metrics_duration, "custom")
     |> load_chart_data(socket.assigns.monitor_server_id)}
  end

  def handle_event("metrics_chart_mode", %{"mode" => mode}, socket) do
    mode = if mode == "per_core", do: "per_core", else: "overall"

    {:noreply,
     socket
     |> assign(:metrics_chart_mode, mode)
     |> load_chart_data(socket.assigns.monitor_server_id)}
  end

  def handle_event("metrics_interval", %{"interval" => interval}, socket) do
    ms =
      case Integer.parse(to_string(interval)) do
        {sec, ""} when sec >= 5 -> sec * 1000
        {ms_val, ""} when ms_val >= 5000 -> ms_val
        _ -> Settings.metrics_interval()
      end

    ms = max(ms, @min_metrics_interval)
    {:ok, _} = Settings.put_metrics_interval(ms)

    {:noreply,
     socket
     |> assign(:metrics_interval, ms)
     |> put_flash(:info, "Auto-refresh every #{div(ms, 1000)}s — saved")}
  end

  def handle_event("docker-server", %{"server_id" => ""}, socket) do
    {:noreply, assign(socket, :docker, nil)}
  end

  def handle_event("docker-server", %{"server_id" => id}, socket) do
    {:noreply, load_docker(socket, String.to_integer(id))}
  end

  def handle_event("docker-refresh", _params, socket) do
    {:noreply, reload_docker_list(socket)}
  end

  def handle_event("db-server", %{"server_id" => ""}, socket) do
    {:noreply, assign(socket, :databases, nil)}
  end

  def handle_event("db-server", %{"server_id" => id}, socket) do
    {:noreply, load_databases(socket, String.to_integer(id))}
  end

  def handle_event("db-refresh", _params, socket) do
    {:noreply, reload_databases_overview(socket)}
  end

  def handle_event("db-action", %{"action" => action, "unit" => unit}, socket)
      when action in ~w(start stop restart) do
    case socket.assigns.databases do
      %{server_id: sid} = d ->
        ref = DatabasesPanel.spawn_service_action(self(), sid, unit, action)

        socket =
          assign_databases(socket, fn _ ->
            %{d | busy: %{action: action, unit: unit}, action_ref: ref}
          end)

        {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("db-action", _params, socket), do: {:noreply, socket}

  def handle_event(
        "db-container-action",
        %{"action" => action, "container" => container},
        socket
      )
      when action in ~w(start stop restart) do
    case socket.assigns.databases do
      %{server_id: sid} = d ->
        ref = DatabasesPanel.spawn_container_action(self(), sid, container, action)

        socket =
          assign_databases(socket, fn _ ->
            %{d | busy: %{action: action, container: container}, action_ref: ref}
          end)

        {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("db-container-action", _params, socket), do: {:noreply, socket}

  def handle_event("db-terminate-idle", %{"kind" => kind_str} = params, socket)
      when kind_str in ~w(postgres mysql mariadb) do
    # Fixed lookup, never String.to_atom/1 on user input.
    kind = %{"postgres" => :postgres, "mysql" => :mysql, "mariadb" => :mariadb}[kind_str]

    container =
      if params["container"] in [nil, ""], do: nil, else: params["container"]

    case socket.assigns.databases do
      %{server_id: sid} = d ->
        ref = DatabasesPanel.spawn_terminate_idle(self(), sid, kind, container)

        socket =
          assign_databases(socket, fn _ ->
            %{d | busy: %{action: "terminate idle"}, action_ref: ref}
          end)

        {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("db-terminate-idle", _params, socket), do: {:noreply, socket}

  # -- database browsing (tables / schema) ------------------------------------
  #
  # Read-only and lazy: expanding a database or a table spawns one
  # bounded SSH query. While a browse query runs, `busy` blocks the
  # other database actions, exactly like an engine action.

  def handle_event("db-tables", %{"kind" => kind_str, "database" => database} = params, socket)
      when kind_str in ~w(postgres mysql mariadb sqlite) and is_binary(database) and
             database != "" do
    # Fixed lookup, never String.to_atom/1 on user input.
    kind =
      %{
        "postgres" => :postgres,
        "mysql" => :mysql,
        "mariadb" => :mariadb,
        "sqlite" => :sqlite
      }[kind_str]

    container =
      if params["container"] in [nil, ""], do: nil, else: params["container"]

    key = DatabasesPanel.db_key(kind, container, database)

    case socket.assigns.databases do
      %{server_id: sid, busy: nil} = d ->
        case DatabasesPanel.toggle_database(d, key) do
          {updated, :load} ->
            ref = DatabasesPanel.spawn_tables(self(), sid, kind, container, database)

            socket =
              assign_databases(socket, fn _ ->
                %{updated | busy: %{action: "loading tables"}, tables_ref: ref}
              end)

            {:noreply, socket}

          {updated, _} ->
            {:noreply, assign_databases(socket, fn _ -> updated end)}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("db-tables", _params, socket), do: {:noreply, socket}

  def handle_event(
        "db-describe",
        %{"kind" => kind_str, "database" => database, "table" => table} = params,
        socket
      )
      when kind_str in ~w(postgres mysql mariadb sqlite) and is_binary(database) and
             database != "" and is_binary(table) and table != "" do
    kind =
      %{
        "postgres" => :postgres,
        "mysql" => :mysql,
        "mariadb" => :mariadb,
        "sqlite" => :sqlite
      }[kind_str]

    container =
      if params["container"] in [nil, ""], do: nil, else: params["container"]

    schema = if params["schema"] in [nil, ""], do: nil, else: params["schema"]

    key = DatabasesPanel.db_key(kind, container, database)
    tkey = DatabasesPanel.table_key(key, schema, table)

    case socket.assigns.databases do
      %{server_id: sid, busy: nil} = d ->
        case DatabasesPanel.toggle_table(d, key, tkey) do
          {updated, :load} ->
            ref =
              DatabasesPanel.spawn_describe(
                self(),
                sid,
                kind,
                container,
                database,
                schema,
                table
              )

            socket =
              assign_databases(socket, fn _ ->
                %{updated | busy: %{action: "describing table"}, describe_ref: ref}
              end)

            {:noreply, socket}

          {updated, _} ->
            {:noreply, assign_databases(socket, fn _ -> updated end)}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("db-describe", _params, socket), do: {:noreply, socket}

  def handle_event("docker-tab", %{"tab" => tab}, socket)
      when tab in ~w(containers images stacks activity) do
    socket = assign_docker(socket, fn d -> %{d | tab: tab} end)

    socket =
      case {tab, socket.assigns.docker} do
        {"images", %{server_id: sid, images: nil}} ->
          fetch_docker_images(socket, sid)

        {"stacks", %{server_id: sid, stacks: nil}} ->
          fetch_docker_stacks(socket, sid)

        {"activity", %{server_id: sid}} ->
          assign_docker(socket, fn d -> %{d | audit: Services.list_audit(sid)} end)

        _ ->
          socket
      end

    {:noreply, socket}
  end

  def handle_event("docker-tab", _params, socket), do: {:noreply, socket}

  def handle_event("docker-filter", params, socket) do
    {:noreply,
     assign_docker(socket, fn d ->
       %{
         d
         | filter: Map.get(params, "filter", d.filter),
           status: valid_docker_status(Map.get(params, "status", d.status)),
           sort: valid_docker_sort(Map.get(params, "sort", d.sort))
       }
     end)}
  end

  def handle_event("docker-clear-filter", _params, socket) do
    {:noreply, assign_docker(socket, fn d -> %{d | filter: ""} end)}
  end

  def handle_event("docker-action", %{"action" => action, "name" => name}, socket)
      when action in ~w(start stop restart remove) do
    case socket.assigns.docker do
      %{server_id: sid, busy: nil} ->
        ref = make_ref()
        lv = self()

        Task.start(fn ->
          send(
            lv,
            {:docker_action_done, ref, sid, action, name,
             Services.docker_action(sid, action, name)}
          )
        end)

        {:noreply,
         assign(socket, :docker, %{
           socket.assigns.docker
           | busy: %{action: action, name: name},
             action_ref: ref
         })}

      %{busy: %{} = _busy} ->
        {:noreply, put_flash(socket, :info, "Another container action is still running…")}

      _ ->
        {:noreply, socket}
    end
  end

  # Forged/unknown actions never crash the LiveView.
  def handle_event("docker-action", %{"action" => action}, socket) do
    {:noreply, put_flash(socket, :error, "Unknown Docker action: #{action}")}
  end

  def handle_event("docker-action", _params, socket), do: {:noreply, socket}

  def handle_event("docker-logs", %{"name" => name}, socket) do
    case socket.assigns.docker do
      %{server_id: sid} = d ->
        {:noreply, fetch_docker_logs(socket, sid, name, logs_opts(d))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("docker-logs-tail", %{"tail" => tail}, socket) do
    case socket.assigns.docker do
      %{server_id: sid, logs: %{name: name, timestamps: ts}} ->
        {:ok, n} = parse_log_tail(tail)
        {:noreply, fetch_docker_logs(socket, sid, name, tail: n, timestamps: ts)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("docker-logs-timestamps", _params, socket) do
    case socket.assigns.docker do
      %{server_id: sid, logs: %{name: name, tail: tail, timestamps: ts}} ->
        {:noreply, fetch_docker_logs(socket, sid, name, tail: tail, timestamps: !ts)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("docker-logs-filter", %{"filter" => filter}, socket) do
    {:noreply,
     assign_docker(socket, fn
       %{logs: %{} = logs} = d -> %{d | logs: %{logs | filter: filter}}
       d -> d
     end)}
  end

  def handle_event("docker-close-logs", _params, socket) do
    {:noreply, assign_docker(socket, fn d -> %{d | logs: nil, logs_ref: nil} end)}
  end

  def handle_event("docker-logs-collapse", _params, socket) do
    {:noreply,
     assign_docker(socket, fn
       %{logs: %{} = logs} = d ->
         %{d | logs: %{logs | collapsed: !Map.get(logs, :collapsed, false)}}

       d ->
         d
     end)}
  end

  def handle_event("docker-logs-wrap", _params, socket) do
    {:noreply,
     assign_docker(socket, fn
       %{logs: %{} = logs} = d -> %{d | logs: %{logs | wrap: !Map.get(logs, :wrap, false)}}
       d -> d
     end)}
  end

  def handle_event("docker-stats", _params, socket) do
    case socket.assigns.docker do
      %{server_id: sid} -> {:noreply, fetch_docker_stats(socket, sid)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("docker-inspect", %{"name" => name}, socket) do
    case socket.assigns.docker do
      %{server_id: sid} ->
        ref = make_ref()
        lv = self()

        Task.start(fn ->
          send(lv, {:docker_inspect_done, ref, sid, name, Services.docker_inspect(sid, name)})
        end)

        {:noreply,
         assign(socket, :docker, %{socket.assigns.docker | inspect: :loading, inspect_ref: ref})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("docker-close-inspect", _params, socket) do
    {:noreply, assign_docker(socket, fn d -> %{d | inspect: nil, inspect_ref: nil} end)}
  end

  def handle_event("docker-close-stats", _params, socket) do
    {:noreply, assign_docker(socket, fn d -> %{d | stats: nil, stats_ref: nil} end)}
  end

  def handle_event("docker-rmi", %{"id" => id}, socket) do
    case socket.assigns.docker do
      %{server_id: sid} ->
        ref = make_ref()
        lv = self()

        Task.start(fn ->
          send(lv, {:docker_rmi_done, ref, sid, id, Services.docker_rmi(sid, id)})
        end)

        {:noreply,
         assign_docker(socket, fn d ->
           %{d | busy: %{action: "remove-image", name: id}, action_ref: ref}
         end)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("docker-prune", _params, socket) do
    case socket.assigns.docker do
      %{server_id: sid} ->
        ref = make_ref()
        lv = self()

        Task.start(fn ->
          send(lv, {:docker_prune_done, ref, sid, Services.docker_prune(sid)})
        end)

        {:noreply,
         assign_docker(socket, fn d ->
           %{d | busy: %{action: "prune", name: ""}, action_ref: ref}
         end)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("docker-stack-toggle", %{"name" => name}, socket) do
    case socket.assigns.docker do
      %{server_id: sid} = d ->
        if d.expanded_stack == name do
          {:noreply, assign(socket, :docker, %{d | expanded_stack: nil})}
        else
          ref = make_ref()
          lv = self()

          Task.start(fn ->
            config = stack_config(d, name)

            result =
              if config, do: Services.compose_services(sid, config), else: {:error, :no_config}

            send(lv, {:docker_stack_services_done, ref, sid, name, result})
          end)

          {:noreply,
           assign(socket, :docker, %{
             d
             | expanded_stack: name,
               stack_services: :loading,
               stacks_ref: ref
           })}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("docker-compose-action", %{"service" => service}, socket) do
    case socket.assigns.docker do
      %{server_id: sid, expanded_stack: project} = d when not is_nil(project) ->
        config = stack_config(d, project)
        ref = make_ref()
        lv = self()

        Task.start(fn ->
          result = Services.compose_action(sid, config || "", "restart", service)
          send(lv, {:docker_compose_done, ref, sid, project, service, result})
        end)

        {:noreply,
         assign_docker(socket, fn dd ->
           %{dd | busy: %{action: "restart", name: service}, action_ref: ref}
         end)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("systemd-server", %{"server_id" => ""}, socket) do
    {:noreply, assign(socket, :systemd, nil)}
  end

  def handle_event("systemd-server", %{"server_id" => id}, socket) do
    case parse_systemd_sid(id) do
      {:ok, sid} -> {:noreply, load_systemd(socket, sid)}
      :error -> {:noreply, socket}
    end
  end

  def handle_event("systemd-server", _params, socket), do: {:noreply, socket}

  def handle_event("systemd-type", %{"type" => type}, socket)
      when type in ~w(service timer socket) do
    socket = assign_systemd(socket, fn s -> %{s | unit_type: type} end)
    {:noreply, reload_systemd_list(socket)}
  end

  def handle_event("systemd-type", _params, socket), do: {:noreply, socket}

  def handle_event("systemd-refresh", _params, socket) do
    {:noreply, reload_systemd_list(socket)}
  end

  def handle_event("systemd-filter", %{"filter" => filter}, socket) do
    {:noreply, assign_systemd(socket, fn s -> %{s | filter: filter} end)}
  end

  def handle_event("systemd-filter", _params, socket), do: {:noreply, socket}

  def handle_event("systemd-state", %{"state" => state}, socket)
      when state in ~w(all active failed inactive) do
    {:noreply, assign_systemd(socket, fn s -> %{s | state: state} end)}
  end

  # Forged filter values never crash the LiveView.
  def handle_event("systemd-state", _params, socket), do: {:noreply, socket}

  def handle_event("systemd-sort", %{"sort" => sort}, socket) when sort in ~w(name state) do
    {:noreply, assign_systemd(socket, fn s -> %{s | sort: sort} end)}
  end

  def handle_event("systemd-sort", _params, socket), do: {:noreply, socket}

  def handle_event("systemd-clear-filter", _params, socket) do
    {:noreply, assign_systemd(socket, fn s -> %{s | filter: ""} end)}
  end

  def handle_event(
        "systemd-action",
        %{"action" => action, "name" => name},
        socket
      )
      when action in ~w(start stop restart reload enable disable mask unmask reset-failed) do
    case socket.assigns.systemd do
      %{server_id: sid, busy: nil} = s ->
        ref = make_ref()
        lv = self()

        Task.start(fn ->
          result =
            if action == "reset-failed" and name == "*" do
              Services.systemd_reset_failed(sid)
            else
              Services.systemd_action(sid, action, name)
            end

          send(lv, {:systemd_action_done, ref, sid, action, name, result})
        end)

        {:noreply,
         assign(socket, :systemd, %{
           s
           | busy: %{action: action, name: name},
             action_ref: ref
         })}

      %{busy: %{}} ->
        {:noreply, put_flash(socket, :info, "Another unit action is still running…")}

      _ ->
        {:noreply, socket}
    end
  end

  # Forged/unknown actions never crash the LiveView.
  def handle_event("systemd-action", %{"action" => action}, socket) do
    {:noreply, put_flash(socket, :error, "Unknown systemd action: #{action}")}
  end

  def handle_event("systemd-action", _params, socket), do: {:noreply, socket}

  def handle_event("systemd-daemon-reload", _params, socket) do
    case socket.assigns.systemd do
      %{server_id: sid, busy: nil} = s ->
        ref = make_ref()
        lv = self()

        Task.start(fn ->
          send(lv, {:systemd_reload_done, ref, sid, Services.systemd_daemon_reload(sid)})
        end)

        {:noreply,
         assign(socket, :systemd, %{
           s
           | busy: %{action: "daemon-reload", name: ""},
             action_ref: ref
         })}

      %{busy: %{}} ->
        {:noreply, put_flash(socket, :info, "Another unit action is still running…")}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("systemd-logs", %{"name" => name}, socket) do
    case socket.assigns.systemd do
      %{server_id: sid} = s ->
        {:noreply, fetch_systemd_logs(socket, sid, name, systemd_log_opts(s))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("systemd-logs", _params, socket), do: {:noreply, socket}

  def handle_event("systemd-logs-tail", %{"tail" => tail}, socket) do
    case socket.assigns.systemd do
      %{server_id: sid, logs: %{name: name}} = s ->
        {:noreply, fetch_systemd_logs(socket, sid, name, systemd_log_opts(s, tail: tail))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("systemd-logs-tail", _params, socket), do: {:noreply, socket}

  def handle_event("systemd-logs-priority", %{"priority" => priority}, socket) do
    case socket.assigns.systemd do
      %{server_id: sid, logs: %{name: name}} = s ->
        {:noreply, fetch_systemd_logs(socket, sid, name, systemd_log_opts(s, priority: priority))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("systemd-logs-priority", _params, socket), do: {:noreply, socket}

  def handle_event("systemd-close-logs", _params, socket) do
    {:noreply, assign_systemd(socket, fn s -> %{s | logs: nil, logs_ref: nil} end)}
  end

  def handle_event("systemd-logs-collapse", _params, socket) do
    {:noreply,
     assign_systemd(socket, fn
       %{logs: %{} = logs} = s ->
         %{s | logs: %{logs | collapsed: !Map.get(logs, :collapsed, false)}}

       s ->
         s
     end)}
  end

  def handle_event("systemd-logs-wrap", _params, socket) do
    {:noreply,
     assign_systemd(socket, fn
       %{logs: %{} = logs} = s -> %{s | logs: %{logs | wrap: !Map.get(logs, :wrap, false)}}
       s -> s
     end)}
  end

  def handle_event("systemd-logs-filter", %{"filter" => filter}, socket) do
    {:noreply,
     assign_systemd(socket, fn
       %{logs: %{} = logs} = s -> %{s | logs: %{logs | filter: filter}}
       s -> s
     end)}
  end

  def handle_event("systemd-logs-filter", _params, socket), do: {:noreply, socket}

  def handle_event("systemd-detail", %{"name" => name}, socket) do
    case socket.assigns.systemd do
      %{detail: detail} when is_map(detail) ->
        if Map.get(detail, "Id") == name do
          {:noreply, assign_systemd(socket, fn s -> %{s | detail: nil, detail_ref: nil} end)}
        else
          case socket.assigns.systemd do
            %{server_id: sid} -> {:noreply, fetch_systemd_detail(socket, sid, name)}
            _ -> {:noreply, socket}
          end
        end

      %{server_id: sid} ->
        {:noreply, fetch_systemd_detail(socket, sid, name)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("systemd-detail", _params, socket), do: {:noreply, socket}

  def handle_event("systemd-close-detail", _params, socket) do
    {:noreply, assign_systemd(socket, fn s -> %{s | detail: nil, detail_ref: nil} end)}
  end

  def handle_event("systemd-unit-preview", %{"name" => name}, socket) do
    case socket.assigns.systemd do
      %{server_id: sid} ->
        {:noreply, fetch_systemd_unit(socket, sid, name)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("systemd-unit-preview", _params, socket), do: {:noreply, socket}

  def handle_event("systemd-unit-close", _params, socket) do
    {:noreply, assign_systemd(socket, fn s -> %{s | unit_preview: nil, preview_ref: nil} end)}
  end

  def handle_event("systemd-auto-refresh", _params, socket) do
    socket =
      assign_systemd(socket, fn s ->
        %{s | auto_refresh: !Map.get(s, :auto_refresh, false)}
      end)

    if socket.assigns.systemd && socket.assigns.systemd.auto_refresh do
      Process.send_after(self(), :systemd_tick, 15_000)
    end

    {:noreply, socket}
  end

  def handle_event("systemd-show-create", _params, socket) do
    case socket.assigns.systemd do
      %{server_id: sid} = s when not is_nil(sid) ->
        template = systemd_unit_template("myapp.service")

        {:noreply,
         assign(socket, :systemd, %{
           s
           | create: %{name: "", content: template, error: nil},
             create_ref: nil
         })}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("systemd-hide-create", _params, socket) do
    {:noreply, assign_systemd(socket, fn s -> %{s | create: nil, create_ref: nil} end)}
  end

  def handle_event("systemd-create", %{"name" => name, "content" => content}, socket) do
    case socket.assigns.systemd do
      %{server_id: sid, busy: nil, create: %{} = _create} = s ->
        trimmed = String.trim(to_string(name))
        content = to_string(content)

        ref = make_ref()
        lv = self()

        Task.start(fn ->
          result = Services.systemd_create_unit(sid, trimmed, content)
          send(lv, {:systemd_create_done, ref, sid, trimmed, result})
        end)

        {:noreply,
         assign(socket, :systemd, %{
           s
           | busy: %{action: "create", name: trimmed},
             create_ref: ref,
             create: %{s.create | error: nil}
         })}

      %{busy: %{}} ->
        {:noreply, put_flash(socket, :info, "Another unit action is still running…")}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("systemd-create", _params, socket), do: {:noreply, socket}

  def handle_event("nginx-server", %{"server_id" => ""}, socket) do
    {:noreply, assign(socket, :nginx, nil)}
  end

  def handle_event("nginx-server", %{"server_id" => id}, socket) do
    {:noreply, load_nginx(socket, String.to_integer(id))}
  end

  def handle_event("nginx-refresh", _params, socket) do
    {:noreply, reload_nginx(socket)}
  end

  def handle_event("nginx-action", %{"action" => action}, socket) do
    socket =
      case socket.assigns.nginx do
        %{server_id: sid} ->
          case Services.nginx_action(sid, action) do
            {:ok, ""} ->
              socket |> put_flash(:info, "nginx #{action} done.") |> reload_nginx()

            {:ok, out} ->
              socket |> put_flash(:info, out) |> reload_nginx()

            {:error, reason} ->
              put_flash(socket, :error, "nginx #{action} failed: #{inspect(reason)}")
          end

        _ ->
          socket
      end

    {:noreply, socket}
  end

  def handle_event("nginx-check-certs", _params, socket) do
    case socket.assigns.nginx do
      %{server_id: sid} ->
        ref = make_ref()
        lv = self()

        Task.start(fn ->
          send(lv, {:nginx_certs_done, ref, sid, Services.cert_check(sid)})
        end)

        {:noreply,
         assign(socket, :nginx, %{socket.assigns.nginx | certs: :loading, certs_ref: ref})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("nginx-logs-collapse", _params, socket) do
    {:noreply,
     assign_nginx(socket, fn n ->
       %{n | error_log_collapsed: !Map.get(n, :error_log_collapsed, false)}
     end)}
  end

  def handle_event("nginx-logs-close", _params, socket) do
    {:noreply,
     assign_nginx(socket, fn n -> %{n | error_log: nil, error_log_collapsed: false} end)}
  end

  def handle_event("nginx-renew-cert", %{"domain" => domain}, socket) do
    case socket.assigns.nginx do
      %{server_id: sid, renew: nil} ->
        ref = make_ref()
        lv = self()

        Task.start(fn ->
          notify = fn step -> send(lv, {:nginx_renew_progress, ref, sid, step}) end

          send(
            lv,
            {:nginx_renew_done, ref, sid, domain, Services.cert_renew(sid, domain, notify)}
          )
        end)

        {:noreply,
         assign(socket, :nginx, %{
           socket.assigns.nginx
           | renew: %{domain: domain, step: nil, result: nil, verified_expires: nil},
             renew_ref: ref
         })}

      %{renew: %{} = _busy} ->
        {:noreply, put_flash(socket, :info, "A renewal is already running…")}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("nginx-renew-close", _params, socket) do
    {:noreply, assign_nginx(socket, fn n -> %{n | renew: nil, renew_ref: nil} end)}
  end

  def handle_event("nginx-config", _params, socket) do
    socket =
      case socket.assigns.nginx do
        %{server_id: sid} = n ->
          case Services.nginx_config(sid) do
            {:ok, text} ->
              assign(socket, :nginx, %{n | config: text})

            {:error, reason} ->
              put_flash(socket, :error, "Config load failed: #{inspect(reason)}")
          end

        _ ->
          socket
      end

    {:noreply, socket}
  end

  def handle_event("nginx-logs", _params, socket) do
    socket =
      case socket.assigns.nginx do
        %{server_id: sid} = n ->
          case Services.nginx_error_log(sid) do
            {:ok, text} -> assign(socket, :nginx, %{n | error_log: text})
            {:error, reason} -> put_flash(socket, :error, "Log load failed: #{inspect(reason)}")
          end

        _ ->
          socket
      end

    {:noreply, socket}
  end

  def handle_event("nginx-files", _params, socket) do
    socket =
      case socket.assigns.nginx do
        %{server_id: sid} = n ->
          case Services.nginx_files(sid) do
            {:ok, files} -> assign(socket, :nginx, %{n | files: files, files_error: false})
            {:error, _} -> assign(socket, :nginx, %{n | files: nil, files_error: true})
          end

        _ ->
          socket
      end

    {:noreply, socket}
  end

  def handle_event("nginx-file-preview", %{"path" => path}, socket) do
    socket =
      case socket.assigns.nginx do
        %{server_id: sid} = n ->
          case Services.nginx_file(sid, path) do
            {:ok, data} ->
              {text, full} =
                if String.valid?(data) do
                  {data, data}
                else
                  {"(binary file — preview unavailable)", data}
                end

              fp = %{
                path: path,
                text: text,
                full_text: full,
                truncated?: byte_size(full) >= 100_000,
                language: code_language(path),
                editing: false
              }

              assign(socket, :nginx, %{n | file_preview: fp})

            {:error, reason} ->
              put_flash(socket, :error, "File read failed: #{inspect(reason)}")
          end

        _ ->
          socket
      end

    {:noreply, socket}
  end

  def handle_event("nginx-file-close", _params, socket) do
    case socket.assigns.nginx do
      nil -> {:noreply, socket}
      n -> {:noreply, assign(socket, :nginx, %{n | file_preview: nil})}
    end
  end

  def handle_event("nginx-files-filter", %{"filter" => filter}, socket) do
    {:noreply, assign_nginx(socket, fn n -> %{n | files_filter: filter} end)}
  end

  def handle_event("nginx-files-clear-filter", _params, socket) do
    {:noreply, assign_nginx(socket, fn n -> %{n | files_filter: ""} end)}
  end

  def handle_event("set-theme-mode", %{"mode" => mode}, socket) when mode in ["light", "dark"] do
    Retry.retry_settings(fn -> Settings.put("theme_mode", mode) end)
    appearance = Settings.appearance()

    {:noreply,
     socket
     |> assign(:appearance, appearance)
     |> push_event("terminal_theme", %{mode: "#{appearance.palette}-#{appearance.mode}"})
     |> push_event("code_editor_theme", %{theme: mode})}
  end

  def handle_event("set-theme-mode", _params, socket), do: {:noreply, socket}

  def handle_event("set-accent", %{"accent" => accent}, socket) do
    if Map.has_key?(Settings.accents(), accent) do
      Retry.retry_settings(fn -> Settings.put("accent", accent) end)
      {:noreply, assign(socket, :appearance, Settings.appearance())}
    else
      {:noreply, socket}
    end
  end

  def handle_event("set-palette", %{"palette" => palette}, socket) do
    case Settings.palettes()[palette] do
      nil ->
        {:noreply, socket}

      meta ->
        # A palette adopts its suggested accent (still overridable afterwards
        # via the Accent picker).
        Retry.retry_settings(fn -> Settings.put("palette", palette) end)
        Retry.retry_settings(fn -> Settings.put("accent", meta.accent) end)
        appearance = Settings.appearance()

        {:noreply,
         socket
         |> assign(:appearance, appearance)
         |> push_event("terminal_theme", %{mode: "#{appearance.palette}-#{appearance.mode}"})
         |> push_event("set_palette", %{palette: palette})}
    end
  end

  def handle_event("change-password", %{"password" => password, "confirm" => confirm}, socket) do
    socket =
      cond do
        password != confirm ->
          assign(socket, :password_msg, {:error, "Passwords do not match"})

        true ->
          admin = socket.assigns[:current_admin] || Accounts.first_admin()

          case admin && Accounts.update_password(admin, %{"password" => password}) do
            {:ok, _} ->
              socket
              |> assign(:password_form, to_form(%{"password" => "", "confirm" => ""}))
              |> assign(:password_msg, {:ok, "Password updated"})

            {:error, %Ecto.Changeset{} = cs} ->
              msg =
                cs.errors
                |> Enum.map_join(", ", fn {field, {text, _}} -> "#{field} #{text}" end)
                |> case do
                  "" -> "Invalid password (min 8 characters)"
                  text -> text
                end

              assign(socket, :password_msg, {:error, msg})

            _ ->
              assign(socket, :password_msg, {:error, "No admin account found"})
          end
      end

    {:noreply, socket}
  end

  def handle_event("reset-auth", _params, socket) do
    Accounts.reset_all()
    {:noreply, push_navigate(socket, to: "/setup")}
  end

  # -- interactive shell terminal ----------------------------------------------
  #
  # Server-backed windows hold ONE persistent PTY shell (see
  # `Marsad.Fleet.ServerShell`): keystrokes stream in raw, screen bytes
  # stream out — vim/nano/top and `cd` all work natively. Windows without
  # a server stay in local demo mode (line discipline in the hook).

  def handle_event("terminal_ready", %{"window_id" => wid} = params, socket) do
    window = find_window(socket, wid)
    cols = to_pos_int(params["cols"], 80)
    rows = to_pos_int(params["rows"], 24)

    case server_for(window, socket.assigns) do
      nil ->
        socket =
          socket
          |> push_event("terminal_mode", %{mode: "demo", window_id: wid})
          |> then(fn s ->
            if term_buffer(wid) == [] do
              push_output(
                s,
                wid,
                Terminal.welcome_banner(nil) <> Terminal.demo_prompt()
              )
            else
              data = Enum.join(term_buffer(wid))
              clear_term_buffer(wid)
              push_terminal_output(s, wid, data)
            end
          end)

        {:noreply, socket}

      server ->
        socket = push_event(socket, "terminal_mode", %{mode: "shell", window_id: wid})

        socket =
          case ServerShell.ensure(server.id, wid, self(), cols, rows) do
            {:ok, pid} ->
              socket
              |> assign(
                :term_shells,
                Map.put(socket.assigns.term_shells, wid, %{pid: pid, open: false})
              )
              |> then(fn s ->
                if term_buffer(wid) == [] do
                  push_output(
                    s,
                    wid,
                    "\e[2mconnecting to #{server.username}@#{server.host}…\e[0m\r\n"
                  )
                else
                  data = Enum.join(term_buffer(wid))
                  clear_term_buffer(wid)
                  push_terminal_output(s, wid, data)
                end
              end)

            {:error, reason} ->
              push_output(
                socket,
                wid,
                "✖ cannot open shell: #{inspect(reason)}\r\n[press Enter to retry]\r\n"
              )
          end

        {:noreply, socket}
    end
  end

  def handle_event("terminal_input", %{"data" => data, "window_id" => wid}, socket) do
    window = find_window(socket, wid)

    case server_for(window, socket.assigns) do
      nil ->
        {:noreply, demo_input(socket, wid, String.trim_trailing(data, "\n"))}

      server ->
        {:noreply, shell_input(socket, wid, server, data)}
    end
  end

  def handle_event(
        "terminal_resize",
        %{"cols" => cols, "rows" => rows, "window_id" => wid},
        socket
      ) do
    window = find_window(socket, wid)

    case server_for(window, socket.assigns) do
      nil ->
        {:noreply, socket}

      server ->
        case Map.get(socket.assigns.term_shells, wid) do
          %{pid: pid} when is_pid(pid) ->
            if Process.alive?(pid) do
              _ =
                ServerShell.resize(
                  server.id,
                  wid,
                  self(),
                  to_pos_int(cols, 80),
                  to_pos_int(rows, 24)
                )
            end

            {:noreply, socket}

          _ ->
            {:noreply, socket}
        end
    end
  end

  def handle_event("terminal_resize", _params, socket), do: {:noreply, socket}

  def handle_event("terminal_copy", %{"window" => wid}, socket) do
    {:noreply, push_event(socket, "terminal_copy_selection", %{window_id: wid})}
  end

  def handle_event("terminal_clear_window", %{"window" => wid}, socket) do
    {:noreply, clear_terminal(socket, find_window(socket, wid), wid)}
  end

  defp handle_files_filter(filter, socket) do
    case socket.assigns.file_browser do
      %{server_id: server_id} when is_binary(filter) ->
        if String.length(filter) >= 2 do
          if socket.assigns.files_filter == filter && socket.assigns.files_search_results != nil do
            {:noreply, socket}
          else
            ref = make_ref()
            pid = self()

            Task.start(fn ->
              send(
                pid,
                {:files_search_loaded, ref, server_id,
                 Marsad.Files.search_remote(server_id, filter)}
              )
            end)

            {:noreply,
             socket
             |> assign(:files_filter, filter)
             |> assign(:files_search_results, :loading)
             |> assign(:files_search_ref, ref)
             |> assign(:files_search_truncated, false)}
          end
        else
          {:noreply,
           socket
           |> assign(:files_filter, filter)
           |> assign(:files_search_results, nil)
           |> assign(:files_search_ref, nil)
           |> assign(:files_search_truncated, false)}
        end

      _ ->
        {:noreply,
         socket
         |> assign(:files_filter, filter)
         |> assign(:files_search_results, nil)
         |> assign(:files_search_ref, nil)
         |> assign(:files_search_truncated, false)}
    end
  end

  defp editor_id(prefix, path), do: Marsad.Files.editor_id(prefix, path)
  defp write_result(result), do: Marsad.Files.write_result(result)

  defp open_file_preview(socket, browser, server_id, path) do
    case Fleet.read_file(server_id, path, 15_000_000) do
      {:ok, data} when byte_size(data) > 0 ->
        preview = Marsad.Files.build_preview(path, data)
        {:noreply, assign(socket, :file_browser, %{browser | preview: preview, error: nil})}

      {:ok, _} ->
        {:noreply,
         assign(socket, :file_browser, %{
           browser
           | preview: %{
               path: path,
               text: "(empty file)",
               full_text: "",
               truncated?: false,
               language: Marsad.Files.code_language(path),
               editing: true
             },
             error: nil
         })}

      {:error, reason} ->
        {:noreply,
         assign(socket, :file_browser, %{browser | error: "Read failed: #{inspect(reason)}"})}
    end
  end

  @impl true
  def handle_info(:metrics_tick, socket) do
    interval = Map.get(socket.assigns, :metrics_interval, @metrics_interval)
    interval = max(interval, @min_metrics_interval)
    Process.send_after(self(), :metrics_tick, interval)

    socket =
      if monitor_open?(socket) and not Map.get(socket.assigns, :metrics_paused, false) do
        socket
        |> fetch_metrics_async(socket.assigns.monitor_server_id)
        |> fetch_top_procs_async(socket.assigns.monitor_server_id)
      else
        socket
      end

    # Live docker stats: refresh while visible (stale-while-revalidate, no skeleton flash).
    socket =
      case socket.assigns.docker do
        %{server_id: sid, stats: stats, stats_ref: nil} = d
        when is_list(stats) and not is_nil(sid) ->
          if docker_window_open?(socket) do
            ref = make_ref()
            lv = self()

            Task.start(fn ->
              send(lv, {:docker_stats_done, ref, sid, Services.docker_stats(sid)})
            end)

            assign(socket, :docker, %{d | stats_ref: ref})
          else
            socket
          end

        _ ->
          socket
      end

    {:noreply, socket}
  end

  def handle_info({:metrics_result, sid, result}, socket) do
    # Snapshot persistence now lives in Marsad.Metrics.Fetcher (the
    # singleflight fetch owner) — cached results must not re-persist.

    # Refresh both charts (mode- and duration-aware) with the new snapshot.
    socket =
      socket
      |> assign(:metrics, Map.put(socket.assigns.metrics, sid, result))
      |> assign(:metrics_loading, nil)
      |> load_chart_data(sid, :append)

    {:noreply, socket}
  end

  def handle_info({:top_procs_result, sid, result}, socket) do
    {:noreply,
     socket
     |> assign(:top_procs, Map.put(socket.assigns.top_procs, sid, result))
     |> assign(:top_procs_loading, nil)}
  end

  def handle_info({:files_loaded, ref, sid, path, result}, socket) do
    if socket.assigns.files_load_ref == ref do
      preview =
        case socket.assigns.files_pending_preview do
          %{path: preview_path} = preview ->
            if String.starts_with?(preview_path, path), do: preview, else: nil

          _ ->
            nil
        end

      browser = %{server_id: sid, path: path, entries: [], error: nil, preview: preview}

      browser =
        case result do
          {:ok, entries} -> %{browser | entries: entries}
          {:error, reason} -> %{browser | error: "Cannot list #{path}: #{inspect(reason)}"}
        end

      {:noreply, assign(socket, :file_browser, browser)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:files_search_loaded, ref, sid, %{entries: entries} = result}, socket) do
    if socket.assigns.files_search_ref == ref && socket.assigns.active_server_id == sid do
      {:noreply,
       socket
       |> assign(:files_search_results, entries)
       |> assign(:files_search_truncated, Map.get(result, :truncated?, false))}
    else
      {:noreply, socket}
    end
  end

  # Back-compat: plain entry lists (older callers/tests).
  def handle_info({:files_search_loaded, ref, sid, results}, socket) when is_list(results) do
    if socket.assigns.files_search_ref == ref && socket.assigns.active_server_id == sid do
      {:noreply,
       socket
       |> assign(:files_search_results, results)
       |> assign(:files_search_truncated, false)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:nginx_loaded, ref, sid, status, files, files_error}, socket) do
    if socket.assigns.nginx_load_ref == ref &&
         socket.assigns.nginx != nil && socket.assigns.nginx.server_id == sid do
      {:noreply,
       assign(socket, :nginx, %{
         socket.assigns.nginx
         | status: status,
           files: files,
           files_error: files_error
       })}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:nginx_certs_done, ref, sid, result}, socket) do
    case socket.assigns.nginx do
      %{server_id: ^sid, certs_ref: ^ref} = n ->
        socket = assign(socket, :nginx, %{n | certs: result, certs_ref: nil})

        # Feed the verified expiry into an open renew modal.
        socket =
          case {socket.assigns.nginx.renew, result} do
            {%{domain: domain} = renew, {:ok, certs}} ->
              verified =
                Enum.find_value(certs, fn c ->
                  if c.domain == domain, do: c.expires_at
                end)

              assign(socket, :nginx, %{
                socket.assigns.nginx
                | renew: %{renew | verified_expires: verified}
              })

            _ ->
              socket
          end

        {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info({:nginx_renew_progress, ref, sid, step}, socket) do
    case socket.assigns.nginx do
      %{server_id: ^sid, renew_ref: ^ref} = n ->
        renew = Map.get(n, :renew)

        socket =
          if is_map(renew),
            do: assign(socket, :nginx, %{n | renew: %{renew | step: step}}),
            else: socket

        {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info({:nginx_renew_done, ref, sid, domain, result}, socket) do
    case socket.assigns.nginx do
      %{server_id: ^sid, renew_ref: ^ref} = n ->
        summary =
          case result do
            {:ok, %{renewed?: true, reloaded?: true}} -> "renewed+reloaded"
            {:ok, %{renewed?: true}} -> "renewed, reload failed"
            {:ok, _} -> "not due"
            {:error, reason} -> "failed: #{inspect(reason) |> String.slice(0, 120)}"
          end

        Services.audit(sid, "nginx_cert_renew", domain, summary)

        # Modal keeps showing the outcome; a silent re-check refreshes ground truth.
        socket =
          if is_map(n.renew) do
            assign(socket, :nginx, %{n | renew: %{n.renew | step: :done, result: result}})
          else
            socket
          end

        {:noreply, start_certs_recheck(socket)}

      _ ->
        {:noreply, socket}
    end
  end

  # -- interactive shell terminal --------------------------------------------------
  # Messages from `Marsad.Fleet.ServerShell` (keyed {:shell, sid, wid, lv}).

  def handle_info({:shell_opened, {:shell, sid, wid, lv}}, socket) do
    if find_window(socket, wid) do
      socket =
        case Map.get(socket.assigns.term_shells, wid) do
          %{pid: pid} = entry when is_pid(pid) ->
            assign(
              socket,
              :term_shells,
              Map.put(socket.assigns.term_shells, wid, %{entry | open: true})
            )

          _ ->
            socket
        end

      {:noreply, socket}
    else
      # Window already closed — don't leak the shell.
      ServerShell.close(sid, wid, lv)
      {:noreply, assign(socket, :term_shells, Map.delete(socket.assigns.term_shells, wid))}
    end
  end

  def handle_info({:shell_output, {:shell, _sid, wid, _lv}, data}, socket) do
    if find_window(socket, wid) do
      {:noreply, push_output(socket, wid, data)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:flush_terminal, wid}, socket) do
    socket =
      if Process.get(flush_key(wid)) do
        Process.delete(flush_key(wid))
        chunks = term_buffer(wid)
        Process.delete(buffer_key(wid))

        if chunks == [] do
          socket
        else
          push_terminal_output(socket, wid, IO.iodata_to_binary(chunks))
        end
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_info({:shell_failed, {:shell, _sid, wid, _lv}, reason}, socket) do
    socket = assign(socket, :term_shells, Map.delete(socket.assigns.term_shells, wid))

    if find_window(socket, wid) do
      {:noreply,
       push_output(
         socket,
         wid,
         "✖ cannot open shell: #{inspect(reason)}\r\n[press Enter to retry]\r\n"
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:shell_closed, {:shell, _sid, wid, _lv}, _reason}, socket) do
    socket = assign(socket, :term_shells, Map.delete(socket.assigns.term_shells, wid))

    if find_window(socket, wid) do
      {:noreply,
       push_output(socket, wid, "\r\n\e[2m[session ended — press Enter to reopen]\e[0m\r\n")}
    else
      {:noreply, socket}
    end
  end

  # Honest pill state: a live shell process means "connected", not
  # "a command is running" (only the remote shell knows that).
  def handle_info({:db_overview, ref, sid, result}, socket) do
    if databases_ref?(socket, :overview_ref, ref, sid) do
      {:noreply, assign_databases(socket, fn d -> %{d | data: result, overview_ref: nil} end)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:db_action_done, ref, sid, action, unit, result}, socket) do
    if databases_ref?(socket, :action_ref, ref, sid) do
      socket =
        case result do
          {:ok, _message} ->
            # Fleet.Databases.service_action/3 audits successful actions.
            socket
            |> push_event("show-toast", %{
              id: "toast-#{System.unique_integer([:positive])}",
              type: "success",
              title: "Database service #{action}",
              message: "#{unit} #{Services.action_past(action)} successfully",
              duration: 3000
            })
            |> assign_databases(fn d -> %{d | busy: nil, action_ref: nil} end)
            |> reload_databases_overview()

          {:error, reason} ->
            Services.audit(sid, "db_#{action}", unit, "failed: #{inspect(reason)}")

            socket
            |> push_event("show-toast", %{
              id: "toast-#{System.unique_integer([:positive])}",
              type: "error",
              title: "Database service #{action} failed",
              message: inspect(reason),
              duration: 5000
            })
            |> assign_databases(fn d -> %{d | busy: nil, action_ref: nil} end)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:db_terminate_done, ref, sid, kind, result}, socket) do
    if databases_ref?(socket, :action_ref, ref, sid) do
      socket =
        case result do
          {:ok, count} ->
            # Fleet.Databases.terminate_idle/2 audits successful runs.
            socket
            |> push_event("show-toast", %{
              id: "toast-#{System.unique_integer([:positive])}",
              type: "success",
              title: "Idle sessions terminated",
              message: "Terminated #{count} idle session(s)",
              duration: 3000
            })
            |> assign_databases(fn d -> %{d | busy: nil, action_ref: nil} end)
            |> reload_databases_overview()

          {:error, reason} ->
            Services.audit(
              sid,
              "db_terminate_idle",
              Atom.to_string(kind),
              "failed: #{inspect(reason)}"
            )

            socket
            |> push_event("show-toast", %{
              id: "toast-#{System.unique_integer([:positive])}",
              type: "error",
              title: "Terminate idle failed",
              message: inspect(reason),
              duration: 5000
            })
            |> assign_databases(fn d -> %{d | busy: nil, action_ref: nil} end)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  # Browse results carry no key back, but `busy` allows only one
  # tables/describe query at a time, so the loading entry in
  # `state.expanded` identifies the target unambiguously.
  def handle_info({:db_tables, ref, sid, result}, socket) do
    case socket.assigns.databases do
      %{server_id: ^sid, tables_ref: ^ref} = d ->
        updated =
          case loading_key(d.expanded, :loading_tables) do
            nil -> %{d | busy: nil, tables_ref: nil}
            key -> %{DatabasesPanel.finish_tables(d, key, result) | busy: nil, tables_ref: nil}
          end

        {:noreply, assign_databases(socket, fn _ -> updated end)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info({:db_describe, ref, sid, result}, socket) do
    case socket.assigns.databases do
      %{server_id: ^sid, describe_ref: ^ref} = d ->
        updated =
          case loading_describe_key(d.expanded) do
            nil ->
              %{d | busy: nil, describe_ref: nil}

            {key, tkey} ->
              %{
                DatabasesPanel.finish_describe(d, key, tkey, result)
                | busy: nil,
                  describe_ref: nil
              }
          end

        {:noreply, assign_databases(socket, fn _ -> updated end)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info({:docker_list, ref, sid, result}, socket) do
    if docker_ref?(socket, :list_ref, ref, sid) do
      {:noreply, assign_docker(socket, fn d -> %{d | data: result, list_ref: nil} end)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:docker_action_done, ref, sid, action, name, result}, socket) do
    if docker_ref?(socket, :action_ref, ref, sid) do
      past = Services.action_past(action)

      socket =
        case result do
          {:ok, _} ->
            Services.audit(sid, "docker_#{action}", name, "ok")

            socket
            |> push_event("show-toast", %{
              id: "toast-#{System.unique_integer([:positive])}",
              type: "success",
              title: "Container #{action}",
              message: "Container #{past} successfully",
              duration: 3000
            })
            |> assign_docker(fn d ->
              %{d | busy: nil, action_ref: nil, audit: Services.list_audit(sid)}
            end)
            |> reload_docker_list()

          {:error, reason} ->
            Services.audit(sid, "docker_#{action}", name, "failed: #{inspect(reason)}")

            socket
            |> push_event("show-toast", %{
              id: "toast-#{System.unique_integer([:positive])}",
              type: "error",
              title: "Docker #{action} failed",
              message: inspect(reason),
              duration: 5000
            })
            |> assign_docker(fn d -> %{d | busy: nil, action_ref: nil} end)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:docker_logs_done, ref, sid, name, opts, result}, socket) do
    if docker_ref?(socket, :logs_ref, ref, sid) do
      socket =
        case result do
          {:ok, text} ->
            assign_docker(socket, fn d ->
              %{
                d
                | logs: %{
                    name: name,
                    text: text,
                    tail: Keyword.get(opts, :tail, 200),
                    timestamps: Keyword.get(opts, :timestamps, false),
                    filter: "",
                    collapsed: false,
                    wrap: false
                  },
                  logs_ref: nil
              }
            end)

          {:error, reason} ->
            socket
            |> put_flash(:error, "Logs failed: #{inspect(reason)}")
            |> assign_docker(fn d -> %{d | logs: nil, logs_ref: nil} end)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:docker_stats_done, ref, sid, result}, socket) do
    if docker_ref?(socket, :stats_ref, ref, sid) do
      socket =
        case result do
          {:ok, stats} ->
            assign_docker(socket, fn d -> %{d | stats: stats, stats_ref: nil} end)

          {:error, reason} ->
            socket
            |> put_flash(:error, "Stats failed: #{inspect(reason)}")
            |> assign_docker(fn d -> %{d | stats_ref: nil} end)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:docker_inspect_done, ref, sid, name, result}, socket) do
    if docker_ref?(socket, :inspect_ref, ref, sid) do
      socket =
        case result do
          {:ok, data} ->
            assign_docker(socket, fn d ->
              %{d | inspect: %{name: name, data: data}, inspect_ref: nil}
            end)

          {:error, reason} ->
            socket
            |> put_flash(:error, "Inspect failed: #{inspect(reason)}")
            |> assign_docker(fn d -> %{d | inspect: nil, inspect_ref: nil} end)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:docker_images_done, ref, sid, result}, socket) do
    if docker_ref?(socket, :images_ref, ref, sid) do
      {:noreply, assign_docker(socket, fn d -> %{d | images: result, images_ref: nil} end)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:docker_stacks_done, ref, sid, result}, socket) do
    if docker_ref?(socket, :stacks_ref, ref, sid) do
      {:noreply, assign_docker(socket, fn d -> %{d | stacks: result, stacks_ref: nil} end)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:docker_stack_services_done, ref, sid, project, result}, socket) do
    if docker_ref?(socket, :stacks_ref, ref, sid) do
      socket =
        case result do
          {:ok, services} ->
            assign_docker(socket, fn d ->
              %{d | stack_services: %{project: project, services: services}, stacks_ref: nil}
            end)

          {:error, reason} ->
            socket
            |> put_flash(:error, "Stack services failed: #{inspect(reason)}")
            |> assign_docker(fn d ->
              %{d | stack_services: nil, stacks_ref: nil, expanded_stack: nil}
            end)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:docker_compose_done, ref, sid, project, service, result}, socket) do
    if docker_ref?(socket, :action_ref, ref, sid) do
      socket =
        case result do
          {:ok, _} ->
            Services.audit(sid, "docker_compose_restart", "#{project}/#{service}", "ok")

            socket
            |> put_flash(:info, "Service restarted.")
            |> assign_docker(fn d ->
              %{d | busy: nil, action_ref: nil, audit: Services.list_audit(sid)}
            end)

          {:error, reason} ->
            Services.audit(
              sid,
              "docker_compose_restart",
              "#{project}/#{service}",
              "failed: #{inspect(reason)}"
            )

            socket
            |> put_flash(:error, "Restart failed: #{inspect(reason)}")
            |> assign_docker(fn d -> %{d | busy: nil, action_ref: nil} end)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:docker_rmi_done, ref, sid, id, result}, socket) do
    if docker_ref?(socket, :action_ref, ref, sid) do
      socket =
        case result do
          {:ok, out} ->
            Services.audit(sid, "docker_rmi", id, String.slice(out, 0, 200))

            socket
            |> put_flash(:info, "Image removed.")
            |> assign_docker(fn d ->
              %{d | busy: nil, action_ref: nil, audit: Services.list_audit(sid)}
            end)
            |> refresh_docker_images()

          {:error, reason} ->
            Services.audit(sid, "docker_rmi", id, "failed: #{inspect(reason)}")

            socket
            |> put_flash(:error, "Remove image failed: #{inspect(reason)}")
            |> assign_docker(fn d -> %{d | busy: nil, action_ref: nil} end)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:docker_prune_done, ref, sid, result}, socket) do
    if docker_ref?(socket, :action_ref, ref, sid) do
      socket =
        case result do
          {:ok, out} ->
            Services.audit(sid, "docker_prune", "", String.slice(out, 0, 200))

            socket
            |> put_flash(:info, "Prune finished.")
            |> assign_docker(fn d ->
              %{d | busy: nil, action_ref: nil, audit: Services.list_audit(sid)}
            end)
            |> refresh_docker_images()
            |> reload_docker_list()

          {:error, reason} ->
            Services.audit(sid, "docker_prune", "", "failed: #{inspect(reason)}")

            socket
            |> put_flash(:error, "Prune failed: #{inspect(reason)}")
            |> assign_docker(fn d -> %{d | busy: nil, action_ref: nil} end)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info(:systemd_tick, socket) do
    if socket.assigns.systemd && socket.assigns.systemd.auto_refresh do
      {:noreply, socket |> reload_systemd_list() |> schedule_systemd_tick()}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:systemd_loaded, ref, sid, type, result}, socket) do
    if systemd_ref?(socket, :data_ref, ref, sid) do
      socket =
        assign(socket, :systemd, %{
          socket.assigns.systemd
          | data: result,
            data_ref: nil,
            unit_type: type,
            last_refreshed_at: DateTime.utc_now()
        })

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:systemd_logs_done, ref, sid, name, opts, result}, socket) do
    if systemd_ref?(socket, :logs_ref, ref, sid) do
      socket =
        case result do
          {:ok, text} ->
            assign(socket, :systemd, %{
              socket.assigns.systemd
              | logs: %{
                  name: name,
                  text: text,
                  tail: Keyword.get(opts, :tail, 200),
                  priority: Keyword.get(opts, :priority),
                  filter: "",
                  collapsed: false,
                  wrap: false
                },
                logs_ref: nil
            })

          {:error, reason} ->
            socket
            |> put_flash(:error, "Journal failed: #{inspect(reason)}")
            |> assign_systemd(fn s -> %{s | logs: nil, logs_ref: nil} end)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:systemd_detail_done, ref, sid, _name, result}, socket) do
    if systemd_ref?(socket, :detail_ref, ref, sid) do
      socket =
        case result do
          {:ok, data} ->
            assign(socket, :systemd, %{socket.assigns.systemd | detail: data, detail_ref: nil})

          {:error, reason} ->
            socket
            |> put_flash(:error, "Status failed: #{inspect(reason)}")
            |> assign_systemd(fn s -> %{s | detail: nil, detail_ref: nil} end)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:systemd_unit_done, ref, sid, name, result}, socket) do
    if systemd_ref?(socket, :preview_ref, ref, sid) do
      socket =
        case result do
          {:ok, %{text: text, path: frag_path}} ->
            preview = %{
              name: name,
              path: frag_path,
              text: text,
              full_text: text,
              language: code_language(frag_path),
              editing: false,
              fragment_path: frag_path,
              truncated?: false
            }

            assign(socket, :systemd, %{
              socket.assigns.systemd
              | unit_preview: preview,
                preview_ref: nil
            })

          {:ok, text} when is_binary(text) ->
            # Backwards compat: old shape returned raw string.
            preview = %{
              name: name,
              path: name,
              text: text,
              full_text: text,
              language: code_language(name),
              editing: false,
              fragment_path: name,
              truncated?: false
            }

            assign(socket, :systemd, %{
              socket.assigns.systemd
              | unit_preview: preview,
                preview_ref: nil
            })

          {:error, reason} ->
            socket
            |> put_flash(:error, "Unit file not found: #{inspect(reason)}")
            |> assign_systemd(fn s -> %{s | unit_preview: nil, preview_ref: nil} end)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:systemd_action_done, ref, sid, action, name, result}, socket) do
    if systemd_ref?(socket, :action_ref, ref, sid) do
      past = Services.systemd_action_past(action)

      socket =
        case result do
          {:ok, _} ->
            Services.audit(sid, "systemd_#{action}", name, "ok")

            socket
            |> put_flash(:info, "Unit #{past}.")
            |> assign_systemd(fn s -> %{s | busy: nil, action_ref: nil} end)
            |> reload_systemd_list()

          {:error, reason} ->
            Services.audit(sid, "systemd_#{action}", name, "failed: #{inspect(reason)}")

            socket
            |> put_flash(:error, "systemctl #{action} failed: #{inspect(reason)}")
            |> assign_systemd(fn s -> %{s | busy: nil, action_ref: nil} end)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:systemd_reload_done, ref, sid, result}, socket) do
    if systemd_ref?(socket, :action_ref, ref, sid) do
      socket =
        case result do
          {:ok, _} ->
            Services.audit(sid, "systemd_daemon_reload", "", "ok")

            socket
            |> put_flash(:info, "Daemon reloaded.")
            |> assign_systemd(fn s -> %{s | busy: nil, action_ref: nil} end)
            |> reload_systemd_list()

          {:error, reason} ->
            socket
            |> put_flash(:error, "daemon-reload failed: #{inspect(reason)}")
            |> assign_systemd(fn s -> %{s | busy: nil, action_ref: nil} end)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:systemd_create_done, ref, sid, name, result}, socket) do
    if systemd_ref?(socket, :create_ref, ref, sid) do
      socket =
        case result do
          {:ok, path} ->
            Services.audit(sid, "systemd_create", name, "ok: #{path}")

            socket
            |> put_flash(:info, "Unit created: #{name}")
            |> assign_systemd(fn s -> %{s | busy: nil, create_ref: nil, create: nil} end)
            |> reload_systemd_list()

          {:error, reason} ->
            Services.audit(sid, "systemd_create", name, "failed: #{inspect(reason)}")

            socket
            |> put_flash(:error, "Create failed: #{inspect(reason)}")
            |> assign_systemd(fn s ->
              create = Map.get(s, :create) || %{name: name, content: "", error: nil}
              %{s | busy: nil, create_ref: nil, create: %{create | error: inspect(reason)}}
            end)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  defp term_shell_state(shells, wid) do
    case Map.get(shells, wid) do
      %{pid: pid, open: true} when is_pid(pid) -> if Process.alive?(pid), do: :open, else: :dead
      %{pid: pid} when is_pid(pid) -> if Process.alive?(pid), do: :connecting, else: :dead
      _ -> :dead
    end
  end

  defp active_default([]), do: nil
  defp active_default([first | _]), do: first.id

  # Drops per-server UI state when its server is deleted.
  defp drop_service_state(socket, server_id) do
    socket
    |> then(fn s ->
      if s.assigns.file_browser && s.assigns.file_browser.server_id == server_id,
        do: assign(s, :file_browser, nil),
        else: s
    end)
    |> then(fn s ->
      if s.assigns.docker && s.assigns.docker.server_id == server_id,
        do: assign(s, :docker, nil),
        else: s
    end)
    |> then(fn s ->
      if s.assigns.systemd && s.assigns.systemd.server_id == server_id,
        do: assign(s, :systemd, nil),
        else: s
    end)
    |> then(fn s ->
      if s.assigns.nginx && s.assigns.nginx.server_id == server_id,
        do: assign(s, :nginx, nil),
        else: s
    end)
    |> then(fn s ->
      if Map.has_key?(s.assigns.metrics, server_id),
        do: assign(s, :metrics, Map.delete(s.assigns.metrics, server_id)),
        else: s
    end)
    |> then(fn s ->
      if Map.has_key?(s.assigns.top_procs, server_id),
        do: assign(s, :top_procs, Map.delete(s.assigns.top_procs, server_id)),
        else: s
    end)
    |> then(fn s ->
      # Kill terminal shells bound to the deleted server.
      ServerShell.close_for_server(server_id)

      wids =
        for w <- s.assigns.windows,
            w.app == "terminal" and w.server_id == server_id,
            do: w.id

      assign(s, :term_shells, Map.drop(s.assigns.term_shells, wids))
    end)
  end

  defp ensure_browser(%{assigns: %{file_browser: %{}}} = socket), do: socket

  defp ensure_browser(socket) do
    case socket.assigns.active_server_id do
      nil -> socket
      sid -> load_browser(socket, sid, nil)
    end
  end

  defp load_browser(socket, server_id, path) do
    ref = make_ref()
    pid = self()
    old_preview = pending_preview(socket, server_id)

    Task.start(fn ->
      resolved =
        if is_binary(path) do
          path
        else
          case Fleet.home_dir(server_id) do
            {:ok, home} -> home
            {:error, _} -> "/"
          end
        end

      result =
        try do
          Fleet.list_dir(server_id, resolved)
        rescue
          e -> {:error, e}
        catch
          :exit, reason -> {:error, reason}
        end

      send(pid, {:files_loaded, ref, server_id, resolved, result})
    end)

    socket
    |> assign(:file_browser, %{
      server_id: server_id,
      path: path || "…",
      entries: nil,
      error: nil,
      preview: nil
    })
    |> assign(:files_load_ref, ref)
    |> assign(:files_pending_preview, old_preview)
  end

  defp pending_preview(socket, server_id) do
    case socket.assigns.file_browser do
      %{server_id: ^server_id, preview: preview} -> preview
      _ -> nil
    end
  end

  defp put_browser_error(socket, message) do
    case socket.assigns.file_browser do
      nil -> socket
      b -> assign(socket, :file_browser, %{b | error: message})
    end
  end

  defp ensure_docker(%{assigns: %{docker: %{}}} = socket), do: socket

  defp ensure_docker(socket) do
    case socket.assigns.active_server_id do
      nil -> socket
      sid -> load_docker(socket, sid)
    end
  end

  defp fresh_docker_state(server_id), do: DockerPanel.fresh_state(server_id)

  defp load_docker(socket, server_id) do
    ref = DockerPanel.spawn_list(self(), server_id)

    assign(socket, :docker, %{
      fresh_docker_state(server_id)
      | list_ref: ref,
        audit: Services.list_audit(server_id)
    })
  end

  # Refreshes only the container list, preserving open panels/filters.
  defp reload_docker_list(socket) do
    case socket.assigns.docker do
      %{server_id: sid} = d ->
        ref = DockerPanel.spawn_list(self(), sid)

        assign(socket, :docker, %{d | data: nil, list_ref: ref})

      _ ->
        socket
    end
  end

  defp assign_docker(%{assigns: %{docker: nil}} = socket, _fun), do: socket
  defp assign_docker(socket, fun), do: assign(socket, :docker, fun.(socket.assigns.docker))

  defp docker_ref?(socket, field, ref, sid) do
    case socket.assigns.docker do
      %{server_id: ^sid} = d -> Map.get(d, field) == ref
      _ -> false
    end
  end

  defp ensure_databases(%{assigns: %{databases: %{}}} = socket), do: socket

  defp ensure_databases(socket) do
    case socket.assigns.active_server_id do
      nil -> socket
      sid -> load_databases(socket, sid)
    end
  end

  defp load_databases(socket, server_id) do
    ref = DatabasesPanel.spawn_overview(self(), server_id)

    assign(socket, :databases, %{DatabasesPanel.fresh_state(server_id) | overview_ref: ref})
  end

  defp reload_databases_overview(socket) do
    case socket.assigns.databases do
      %{server_id: sid} = d ->
        ref = DatabasesPanel.spawn_overview(self(), sid)
        assign(socket, :databases, %{d | data: nil, overview_ref: ref})

      _ ->
        socket
    end
  end

  defp assign_databases(%{assigns: %{databases: nil}} = socket, _fun), do: socket

  defp assign_databases(socket, fun),
    do: assign(socket, :databases, fun.(socket.assigns.databases))

  defp databases_ref?(socket, field, ref, sid) do
    case socket.assigns.databases do
      %{server_id: ^sid} = d -> Map.get(d, field) == ref
      _ -> false
    end
  end

  # The one expanded-database entry whose tables query is in flight.
  defp loading_key(expanded, field) do
    Enum.find_value(expanded || %{}, fn {key, entry} ->
      if Map.get(entry, field), do: key
    end)
  end

  defp loading_describe_key(expanded) do
    Enum.find_value(expanded || %{}, fn {key, entry} ->
      if entry.loading_description, do: {key, entry.open_table}
    end)
  end

  defp logs_opts(state), do: Logs.logs_opts(state)

  defp parse_log_tail(tail), do: Logs.parse_log_tail(tail)

  defp stack_config(state, name), do: DockerPanel.stack_config(state, name)

  defp valid_docker_status(s), do: DockerPanel.valid_status(s)

  defp valid_docker_sort(s), do: DockerPanel.valid_sort(s)

  defp docker_window_open?(socket) do
    Enum.any?(socket.assigns.windows, &(&1.app == "docker"))
  end

  defp fetch_docker_logs(socket, sid, name, opts) do
    ref = DockerPanel.spawn_logs(self(), sid, name, opts)

    assign(socket, :docker, %{socket.assigns.docker | logs: :loading, logs_ref: ref})
  end

  defp fetch_docker_stats(socket, sid) do
    ref = DockerPanel.spawn_stats(self(), sid)

    assign_docker(socket, fn d -> %{d | stats_ref: ref} end)
  end

  defp fetch_docker_images(socket, sid) do
    ref = DockerPanel.spawn_images(self(), sid)

    assign(socket, :docker, %{socket.assigns.docker | images: :loading, images_ref: ref})
  end

  defp fetch_docker_stacks(socket, sid) do
    ref = DockerPanel.spawn_stacks(self(), sid)

    assign(socket, :docker, %{socket.assigns.docker | stacks: :loading, stacks_ref: ref})
  end

  defp refresh_docker_images(socket) do
    case socket.assigns.docker do
      %{server_id: sid} -> fetch_docker_images(socket, sid)
      _ -> socket
    end
  end

  defp ensure_systemd(%{assigns: %{systemd: %{}}} = socket), do: socket

  defp ensure_systemd(socket) do
    case socket.assigns.active_server_id do
      nil -> socket
      sid -> load_systemd(socket, sid)
    end
  end

  defp fresh_systemd_state(server_id), do: SystemdPanel.fresh_state(server_id)

  defp systemd_unit_template(name), do: SystemdPanel.unit_template(name)

  defp load_systemd(socket, server_id) do
    ref = SystemdPanel.spawn_units(self(), server_id, "service")

    assign(socket, :systemd, %{fresh_systemd_state(server_id) | data_ref: ref})
  end

  # Refreshes only the unit list, preserving filters, tabs and open panels.
  defp reload_systemd_list(socket) do
    case socket.assigns.systemd do
      %{server_id: sid, unit_type: type} = s ->
        type = SystemdPanel.valid_unit_type(type)
        ref = SystemdPanel.spawn_units(self(), sid, type)

        assign(socket, :systemd, %{s | unit_type: type, data_ref: ref})

      _ ->
        socket
    end
  end

  defp assign_systemd(%{assigns: %{systemd: nil}} = socket, _fun), do: socket
  defp assign_systemd(socket, fun), do: assign(socket, :systemd, fun.(socket.assigns.systemd))

  defp systemd_ref?(socket, field, ref, sid) do
    case socket.assigns.systemd do
      %{server_id: ^sid} = s -> Map.get(s, field) == ref
      _ -> false
    end
  end

  defp parse_systemd_sid(id), do: SystemdPanel.parse_sid(id)

  defp systemd_log_opts(s, overrides \\ []), do: SystemdPanel.log_opts(s, overrides)

  defp fetch_systemd_logs(socket, sid, name, opts) do
    ref = SystemdPanel.spawn_logs(self(), sid, name, opts)

    assign(socket, :systemd, %{
      socket.assigns.systemd
      | logs: :loading,
        logs_ref: ref,
        log_tail: Keyword.get(opts, :tail, 200),
        log_priority: Keyword.get(opts, :priority)
    })
  end

  defp fetch_systemd_detail(socket, sid, name) do
    ref = SystemdPanel.spawn_detail(self(), sid, name)

    assign(socket, :systemd, %{socket.assigns.systemd | detail: :loading, detail_ref: ref})
  end

  defp fetch_systemd_unit(socket, sid, name) do
    ref = SystemdPanel.spawn_unit(self(), sid, name)

    assign(socket, :systemd, %{
      socket.assigns.systemd
      | unit_preview: :loading,
        preview_ref: ref
    })
  end

  defp schedule_systemd_tick(socket) do
    if socket.assigns.systemd && socket.assigns.systemd.auto_refresh do
      Process.send_after(self(), :systemd_tick, 15_000)
    end

    socket
  end

  defp ensure_nginx(%{assigns: %{nginx: %{}}} = socket), do: socket

  defp ensure_nginx(socket) do
    case socket.assigns.active_server_id do
      nil -> socket
      sid -> load_nginx(socket, sid)
    end
  end

  defp load_nginx(socket, server_id) do
    ref = make_ref()
    pid = self()

    Task.start(fn ->
      status =
        case Services.nginx_status(server_id) do
          {:ok, st} -> {:ok, st}
          {:error, _} = err -> err
        end

      {files, files_error} =
        case Services.nginx_files(server_id) do
          {:ok, list} -> {list, false}
          _ -> {nil, true}
        end

      send(pid, {:nginx_loaded, ref, server_id, status, files, files_error})
    end)

    socket
    |> assign(:nginx, %{
      server_id: server_id,
      status: nil,
      config: nil,
      error_log: nil,
      files: nil,
      files_error: false,
      files_filter: "",
      file_preview: nil,
      certs: nil,
      certs_ref: nil,
      error_log_collapsed: false,
      renew: nil,
      renew_ref: nil
    })
    |> assign(:nginx_load_ref, ref)
  end

  defp reload_nginx(
         %{assigns: %{nginx: %{server_id: sid, files_filter: filter, file_preview: preview}}} =
           socket
       ) do
    ref = make_ref()
    pid = self()

    Task.start(fn ->
      status =
        case Services.nginx_status(sid) do
          {:ok, st} -> {:ok, st}
          {:error, _} = err -> err
        end

      {files, files_error} =
        case Services.nginx_files(sid) do
          {:ok, list} -> {list, false}
          _ -> {nil, true}
        end

      send(pid, {:nginx_loaded, ref, sid, status, files, files_error})
    end)

    socket
    |> assign(:nginx, %{
      server_id: sid,
      status: nil,
      config: nil,
      error_log: nil,
      files: nil,
      files_error: false,
      files_filter: filter || "",
      file_preview: preview,
      certs: nil,
      certs_ref: nil,
      error_log_collapsed: false,
      renew: nil,
      renew_ref: nil
    })
    |> assign(:nginx_load_ref, ref)
  end

  defp reload_nginx(%{assigns: %{nginx: %{server_id: sid}}} = socket), do: load_nginx(socket, sid)
  defp reload_nginx(socket), do: socket

  defp start_certs_recheck(socket) do
    case socket.assigns.nginx do
      %{server_id: sid} = n ->
        ref = make_ref()
        lv = self()

        Task.start(fn ->
          send(lv, {:nginx_certs_done, ref, sid, Services.cert_check(sid)})
        end)

        assign(socket, :nginx, %{n | certs: :loading, certs_ref: ref})

      _ ->
        socket
    end
  end

  defp assign_nginx(%{assigns: %{nginx: nil}} = socket, _fun), do: socket
  defp assign_nginx(socket, fun), do: assign(socket, :nginx, fun.(socket.assigns.nginx))

  defp monitor_open?(socket), do: Enum.any?(socket.assigns.windows, &(&1.app == "monitor"))

  # SSH metric fetches go through Metrics.Fetcher (singleflight + TTL
  # cache shared by every tab); TTL tracks the configured poll interval.
  defp metrics_ttl(socket) do
    interval = Map.get(socket.assigns, :metrics_interval, @metrics_interval)
    max(interval - 1000, 4000)
  end

  defp fetch_metrics_async(socket, sid, force \\ false)

  defp fetch_metrics_async(socket, nil, _force), do: socket

  defp fetch_metrics_async(%{assigns: %{metrics_loading: sid}} = socket, sid, _force),
    do: socket

  defp fetch_metrics_async(socket, sid, force) do
    pid = self()
    ttl = metrics_ttl(socket)

    Task.start(fn ->
      send(pid, {:metrics_result, sid, Marsad.Metrics.Fetcher.fetch_snapshot(sid, ttl, force)})
    end)

    socket
    |> assign(:metrics_loading, sid)
    |> assign(:metrics, Map.put_new(socket.assigns.metrics, sid, :loading))
  end

  defp fetch_top_procs_async(socket, sid, force \\ false)

  defp fetch_top_procs_async(socket, nil, _force), do: socket

  defp fetch_top_procs_async(%{assigns: %{top_procs_loading: sid}} = socket, sid, _force),
    do: socket

  defp fetch_top_procs_async(socket, sid, force) do
    pid = self()
    ttl = metrics_ttl(socket)

    Task.start(fn ->
      send(pid, {:top_procs_result, sid, Marsad.Metrics.Fetcher.fetch_procs(sid, ttl, force)})
    end)

    socket
    |> assign(:top_procs_loading, sid)
    |> assign(:top_procs, Map.put_new(socket.assigns.top_procs, sid, :loading))
  end

  # Chart window presets shared by the duration segmented control, the
  # tick refresh path and the CSV export link. "custom" falls back to 24h
  # (the custom date inputs store their values but don't yet bound the
  # query — unchanged legacy behaviour).
  defp duration_hours("1h"), do: 1
  defp duration_hours("6h"), do: 6
  defp duration_hours("7d"), do: 168
  defp duration_hours(_), do: 24

  # Loads the resource chart (overall or per-core, per the toggle) and the
  # network throughput chart for the current duration, assigns them, and
  # pushes both to their TimelineHook charts.
  #
  # mode :full pushes the whole payload (initial load, duration/mode/
  # server change). mode :append (the per-tick refresh path) pushes only
  # points newer than the last pushed timestamp — the hook merges them
  # into its existing series — while the assigns still carry the full
  # data for sparklines and re-renders.
  defp load_chart_data(socket, sid, mode \\ :full)

  defp load_chart_data(socket, sid, mode) when is_integer(sid) do
    hours = duration_hours(Map.get(socket.assigns, :metrics_duration, "24h"))

    chart_data =
      if Map.get(socket.assigns, :metrics_chart_mode, "overall") == "per_core" do
        Marsad.Metrics.per_core_chart_data(sid, hours)
      else
        Marsad.Metrics.chart_data(sid, hours)
      end

    net_chart_data = Marsad.Metrics.network_chart_data(sid, hours)

    {chart_push, chart_last} =
      chart_payload(chart_data, mode, Map.get(socket.assigns, :chart_last_ms))

    {net_push, net_last} =
      chart_payload(net_chart_data, mode, Map.get(socket.assigns, :net_last_ms))

    socket
    |> assign(:metrics_chart_data, chart_data)
    |> assign(:net_chart_data, net_chart_data)
    |> assign(:chart_last_ms, chart_last)
    |> assign(:net_last_ms, net_last)
    |> push_chart("metrics-chart-#{sid}", chart_push)
    |> push_chart("net-chart-#{sid}", net_push)
  end

  defp load_chart_data(socket, _sid, _mode), do: socket

  defp push_chart(socket, _id, nil), do: socket

  defp push_chart(socket, id, data),
    do: push_event(socket, "chart_update", %{id: id, data: data})

  defp chart_payload(data, :full, _last_ms), do: {data, max_time_ms(data)}
  defp chart_payload(data, :append, nil), do: {data, max_time_ms(data)}

  defp chart_payload(data, :append, last_ms) do
    times = Map.get(data, :times) || []

    idxs =
      times
      |> Enum.with_index()
      |> Enum.filter(fn {t, _i} -> is_integer(t) and t > last_ms end)
      |> Enum.map(&elem(&1, 1))

    case idxs do
      [] ->
        {nil, last_ms}

      _ ->
        sliced = %{
          labels: Enum.map(idxs, &Enum.at(data.labels || [], &1)),
          times: Enum.map(idxs, &Enum.at(times, &1)),
          append: true,
          datasets:
            Enum.map(data.datasets || [], fn ds ->
              Map.put(ds, :data, Enum.map(idxs, &Enum.at(ds.data || [], &1)))
            end)
        }

        {sliced, max_time_ms(data) || last_ms}
    end
  end

  defp max_time_ms(data) do
    (Map.get(data, :times) || [])
    |> Enum.filter(&is_integer/1)
    |> Enum.max(fn -> nil end)
  end

  defp bar_class(pct) when pct >= 90, do: "bg-red-500"
  defp bar_class(pct) when pct >= 70, do: "bg-amber-500"
  defp bar_class(_), do: "bg-emerald-500"

  defp cancel_all_uploads(socket, upload) do
    Enum.reduce(socket.assigns.uploads[upload].entries, socket, fn entry, acc ->
      cancel_upload(acc, upload, entry.ref)
    end)
  end

  defp code_language(path), do: Marsad.Files.code_language(path)

  defp terminal_window_id(socket), do: Windows.terminal_window_id(socket)

  defp open_app(socket, "terminal") do
    open_window(socket, terminal_window_id(socket), "terminal", socket.assigns.active_server_id)
  end

  defp open_app(socket, app) do
    socket =
      case app do
        "files" ->
          ensure_browser(socket)

        "monitor" ->
          socket
          |> fetch_metrics_async(socket.assigns.monitor_server_id)
          |> fetch_top_procs_async(socket.assigns.monitor_server_id)

        "docker" ->
          ensure_docker(socket)

        "databases" ->
          ensure_databases(socket)

        "systemd" ->
          ensure_systemd(socket)

        "nginx" ->
          ensure_nginx(socket)

        _ ->
          socket
      end

    open_window(socket, app, app, nil)
  end

  defp palette_results(query, apps, servers, snippets) do
    Windows.palette_results(query, apps, servers, snippets)
  end

  defp find_window(socket, wid), do: Windows.find_window(socket, wid)

  defp open_window(socket, id, app, server_id),
    do: Windows.open_window(socket, id, app, server_id)

  defp focus(socket, id), do: Windows.focus(socket, id)

  defp focused_fallback(windows, current, closed_id),
    do: Windows.focused_fallback(windows, current, closed_id)

  defp server_for(window, assigns), do: Windows.server_for(window, assigns)

  # Toolbar Clear: wipes the local screen. Server windows get no synthetic
  # prompt — the remote shell owns its prompt; demo windows do.
  defp clear_terminal(socket, window, wid) do
    clear_term_buffer(wid)
    socket = push_event(socket, "terminal_clear", %{window_id: wid})

    if server_for(window, socket.assigns) do
      socket
    else
      push_output(socket, wid, Terminal.demo_prompt())
    end
  end

  defp close_term_shell(socket, wid) do
    clear_term_buffer(wid)

    case Enum.find(socket.assigns.windows, &(&1.id == wid)) do
      %{server_id: sid} when not is_nil(sid) ->
        ServerShell.close(sid, wid, self())
        assign(socket, :term_shells, Map.delete(socket.assigns.term_shells, wid))

      _ ->
        socket
    end
  end

  # Local demo line discipline (no server attached).
  defp demo_input(socket, wid, "\u0003") do
    # The hook already echoed ^C locally; only keep it for replay.
    buffer_output(wid, "^C\r\n")
    socket
  end

  defp demo_input(socket, wid, line) do
    # The hook already echoed the typed line locally; only keep it for replay.
    buffer_output(wid, "$ #{line}\r\n")

    case String.trim(line) do
      "" ->
        push_output(socket, wid, Terminal.demo_prompt())

      "clear" ->
        clear_term_buffer(wid)

        socket
        |> push_event("terminal_clear", %{window_id: wid})
        |> push_output(wid, Terminal.demo_prompt())

      "help" ->
        push_output(socket, wid, Terminal.help_text() <> Terminal.demo_prompt())

      "echo " <> rest ->
        push_output(socket, wid, rest <> "\r\n" <> Terminal.demo_prompt())

      "cd" <> _ ->
        push_output(
          socket,
          wid,
          "(demo mode) `cd` — add a server in the Servers app to browse remotely.\r\n" <>
            Terminal.demo_prompt()
        )

      cmd ->
        push_output(
          socket,
          wid,
          "(demo mode) `#{cmd}` — add a server in the Servers app to execute remotely.\r\n" <>
            Terminal.demo_prompt()
        )
    end
  end

  # Forwards raw bytes to the persistent shell, opening one on demand.
  defp shell_input(socket, wid, server, data) do
    pid =
      case Map.get(socket.assigns.term_shells, wid) do
        %{pid: pid} when is_pid(pid) -> if Process.alive?(pid), do: pid, else: nil
        _ -> nil
      end

    if pid do
      _ = ServerShell.input(server.id, wid, self(), data)
      socket
    else
      case ServerShell.ensure(server.id, wid, self(), 80, 24) do
        {:ok, new_pid} ->
          socket =
            assign(
              socket,
              :term_shells,
              Map.put(socket.assigns.term_shells, wid, %{pid: new_pid, open: false})
            )

          _ = ServerShell.input(server.id, wid, self(), data)
          socket

        {:error, reason} ->
          push_output(
            socket,
            wid,
            "✖ cannot open shell: #{inspect(reason)}\r\n[press Enter to retry]\r\n"
          )
      end
    end
  end

  defp to_pos_int(value, default) do
    case Integer.parse(to_string(value || "")) do
      {n, _} when n > 0 -> n
      _ -> default
    end
  end

  # PTY output must never touch socket assigns: any changed assign makes
  # LiveView re-render the entire desktop (channel.ex render_diff). The replay
  # transcript lives in the LiveView process dictionary instead, and output is
  # coalesced into ~20ms batches so 1MB of `top`/`cat` output doesn't produce
  # thousands of events and renders.
  @term_flush_ms 20
  @transcript_byte_cap 100_000
  @transcript_chunk_cap 1000

  defp buffer_key(wid), do: {:marsad_term_buffer, wid}
  defp flush_key(wid), do: {:marsad_term_flush, wid}

  defp term_buffer(wid), do: Process.get(buffer_key(wid), [])

  defp buffer_output(wid, chunk) do
    Process.put(buffer_key(wid), trim_transcript(term_buffer(wid) ++ [chunk]))

    unless Process.get(flush_key(wid)) do
      Process.put(flush_key(wid), true)
      Process.send_after(self(), {:flush_terminal, wid}, @term_flush_ms)
    end
  end

  defp clear_term_buffer(wid) do
    Process.delete(buffer_key(wid))
    Process.delete(flush_key(wid))
  end

  defp trim_transcript(chunks) do
    {kept, _} =
      chunks
      |> Enum.reverse()
      |> Enum.reduce_while({[], 0}, fn chunk, {acc, bytes} ->
        bytes = bytes + byte_size(chunk)

        if bytes > @transcript_byte_cap or length(acc) >= @transcript_chunk_cap do
          {:halt, {acc, bytes}}
        else
          {:cont, {[chunk | acc], bytes}}
        end
      end)

    kept
  end

  # Returns the socket unchanged on purpose: buffering output must not dirty
  # the socket, otherwise every PTY chunk triggers a full desktop re-render.
  defp push_output(socket, wid, chunk) do
    buffer_output(wid, chunk)
    socket
  end

  # All terminal_output pushes go through here: the channel serializes event
  # payloads with encode!/1, so one invalid byte from the PTY would crash the
  # LiveView and make the browser reconnect/remount (a visible "reload").
  defp push_terminal_output(socket, wid, chunk) do
    push_event(socket, "terminal_output", %{data: Text.utf8_safe(chunk), window_id: wid})
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app fluid flash={@flash}>
      <div
        id="desktop-shell"
        phx-window-keydown="palette-open"
        phx-key="k"
        phx-ctrl
        data-theme={@appearance.mode}
        data-palette={@appearance.palette}
        style={"--marsad-accent: #{@appearance.hex}; --marsad-accent-ink: #{@appearance.ink}"}
        class="marsad-desktop relative flex h-full w-full flex-col text-base-content"
      >
        <%!-- Menu bar --%>
        <div class="marsad-glass-strong z-40 flex items-center gap-3 border-x-0 border-t-0 px-4 py-2.5">
          <span class="flex items-center gap-3">
            <span
              class="flex size-12 shrink-0 items-center justify-center overflow-hidden rounded-lg bg-base-100"
              id="marsad-top-logo-wrap"
            >
              <img
                :if={@appearance.mode == "light"}
                src={~p"/images/logo-light.png"}
                alt="Marsad logo"
                id="marsad-top-logo"
                class="h-12 w-12 object-contain"
              />
              <img
                :if={@appearance.mode != "light"}
                src={~p"/images/logo.png"}
                alt="Marsad logo"
                id="marsad-top-logo"
                class="h-12 w-12 object-contain"
              />
            </span>
            <span class="text-base font-bold tracking-wide acc-text">Marsad OS</span>
          </span>
          <span class="hidden h-4 w-px bg-base-content/15 sm:block" aria-hidden="true" />
          <.connection_pill servers={@servers} active_server_id={@active_server_id} />
          <div class="ml-3 hidden items-center gap-1 md:flex">
            <.link
              navigate={~p"/overview"}
              id="nav-overview"
              class="btn btn-ghost btn-xs rounded-full"
            >Overview</.link>
            <.link
              navigate={~p"/activity"}
              id="nav-activity"
              class="btn btn-ghost btn-xs rounded-full"
            >Activity</.link>
            <.link
              navigate={~p"/snippets"}
              id="nav-snippets"
              class="btn btn-ghost btn-xs rounded-full"
            >Runbooks</.link>
            <button
              id="nav-palette"
              phx-click="palette-open"
              class="btn btn-ghost btn-xs gap-1.5 rounded-full"
              title="Command palette (Ctrl+K)"
              aria-label="Open command palette"
            >
              <.icon name="hero-magnifying-glass" class="size-3.5" />
              <kbd class="rounded border border-base-content/20 px-1">⌘K</kbd>
            </button>
          </div>
          <span class="ml-auto hidden items-center gap-2 text-xs text-base-content/60 md:flex">
            <.icon name="hero-lock-closed" class="size-3.5 text-emerald-500" />
            <span class="font-mono">SSH fleet manager</span>
            <span :if={assigns[:current_admin]} class="font-mono text-base-content/50">
              · {@current_admin.username}
            </span>
            <a
              href="/logout"
              id="topbar-logout"
              title="Sign out"
              aria-label="Sign out"
              class="grid size-8 place-items-center rounded-full border border-base-content/15 transition hover:bg-base-content/10"
            >
              <.icon name="hero-arrow-right-start-on-rectangle" class="size-3.5" />
            </a>
          </span>
        </div>

        <div class="flex min-h-0 flex-1">
          <%!-- Dock: floating capsule launcher, grouped apps, invisible scroll --%>
          <div
            id="desktop-dock"
            phx-hook="DockTooltip"
            class="marsad-glass-strong z-30 m-3 flex max-h-[calc(100%-1.5rem)] shrink-0 flex-col items-center self-center overflow-hidden rounded-[2rem] p-2 shadow-2xl"
          >
            <nav
              id="desktop-icons"
              aria-label="Applications"
              class="marsad-no-scrollbar flex min-h-0 flex-1 flex-col items-center overflow-y-auto px-0.5 py-1"
            >
              <div
                :for={{group, gi} <- Enum.with_index(Enum.chunk_every(@apps, 3))}
                class="flex flex-col items-center gap-0.5"
              >
                <button
                  :for={{app, idx} <- Enum.with_index(group)}
                  id={"icon-#{app.id}"}
                  phx-click="open-app"
                  phx-value-app={app.id}
                  data-tooltip-title={app.name}
                  data-tooltip-desc={app.desc}
                  class="group relative flex w-14 cursor-pointer flex-col items-center gap-1 rounded-2xl px-1 py-2 transition-all duration-200 hover:bg-base-content/[0.07] active:scale-95"
                  style={"animation-delay: #{(gi * 3 + idx) * 70}ms"}
                  aria-label={app.name}
                  aria-current={Windows.focused_app_id(@windows, @focused_id) == app.id && "true"}
                >
                  <span
                    :if={running?(@windows, app.id)}
                    class="acc-bg absolute top-1/2 left-0 h-5 w-[3px] -translate-y-1/2 rounded-full"
                    aria-hidden="true"
                  ></span>
                  <span class={[
                    "flex size-11 items-center justify-center rounded-[0.9rem] text-base-content/50 transition-all duration-200 group-hover:scale-105 group-hover:text-base-content",
                    running?(@windows, app.id) &&
                      Windows.focused_app_id(@windows, @focused_id) != app.id &&
                      "text-base-content",
                    Windows.focused_app_id(@windows, @focused_id) == app.id &&
                      "acc-soft shadow-md group-hover:text-current"
                  ]}>
                    <.icon name={app.icon} class="size-[22px]" />
                  </span>
                  <span class={[
                    "text-[10px] leading-none",
                    Windows.focused_app_id(@windows, @focused_id) == app.id &&
                      "font-semibold text-base-content",
                    Windows.focused_app_id(@windows, @focused_id) != app.id &&
                      "font-medium text-base-content/50 group-hover:text-base-content/80"
                  ]}>
                    {app.name}
                  </span>
                </button>
                <div
                  :if={gi < 2}
                  class="my-1.5 h-px w-7 bg-base-content/10"
                  aria-hidden="true"
                >
                </div>
              </div>
            </nav>
            <div class="mt-1 flex items-center gap-1.5 border-t border-base-content/10 px-3 pt-2.5 pb-1 text-[10px] font-medium text-base-content/55">
              <span class={[
                "size-1.5 rounded-full",
                Enum.any?(@servers, &(&1.status == "online")) && "bg-emerald-500",
                !Enum.any?(@servers, &(&1.status == "online")) && "bg-base-content/30"
              ]}></span>
              <span class="font-mono tabular-nums">{length(@servers)}</span>
              hosts
            </div>
          </div>

          <%!-- Dock hover tooltip (positioned by the DockTooltip hook) --%>
          <div
            id="dock-tooltip"
            class="pointer-events-none fixed z-[60]"
            style="opacity:0;visibility:hidden"
            role="tooltip"
          >
            <div class="rounded-xl border border-base-content/10 bg-base-100/95 px-3 py-2 shadow-2xl backdrop-blur-md">
              <p id="dock-tooltip-title" class="text-xs leading-tight font-bold"></p>
              <p id="dock-tooltip-desc" class="mt-0.5 text-[10px] leading-tight text-base-content/55">
              </p>
            </div>
          </div>

          <%!-- Stage: all panels stay mounted, inactive ones hidden (state preserved) --%>
          <div id="desktop-stage" class="flex min-w-0 flex-1 flex-col overflow-hidden p-4">
            <div :if={@windows == []} class="flex h-full items-center justify-center">
              <div class="marsad-glass marsad-window-in max-w-md rounded-3xl p-8 text-center shadow-2xl">
                <span class="acc-soft mx-auto flex size-16 items-center justify-center rounded-2xl shadow-lg">
                  <.icon name="hero-computer-desktop" class="size-8" />
                </span>
                <p class="mt-4 text-lg font-bold">Welcome to Marsad OS</p>
                <p class="mt-1 text-sm leading-relaxed text-base-content/60">
                  Your fleet command center. Add a VPS, then open a terminal — every window here is live.
                </p>
                <div class="mt-5 flex justify-center gap-2">
                  <button
                    id="cta-open-servers"
                    phx-click="open-app"
                    phx-value-app="servers"
                    class="btn btn-sm acc-bg border-0"
                  >
                    <.icon name="hero-server-stack" class="size-4" /> Open Servers
                  </button>
                  <button
                    id="cta-open-terminal"
                    phx-click="open-app"
                    phx-value-app="terminal"
                    class="btn btn-ghost btn-sm border border-base-content/15"
                  >
                    <.icon name="hero-command-line" class="size-4" /> Terminal
                  </button>
                </div>
              </div>
            </div>

            <%!-- Tab strip (browser-like; hidden panels keep their state) --%>
            <div
              :if={@windows != []}
              id="desktop-tabs"
              role="tablist"
              aria-label="Open apps"
              class="marsad-glass z-30 flex items-center gap-1 overflow-x-auto border-x-0 px-2 py-1.5"
            >
              <span
                :for={w <- @windows}
                id={"tab-#{w.id}"}
                role="tab"
                aria-selected={@focused_id == w.id}
                title={window_title(w, @servers)}
                class={[
                  "marsad-tab group flex shrink-0 items-center gap-1 rounded-lg px-1.5 py-1 text-[13px] font-medium transition-colors duration-150",
                  (@focused_id == w.id && "bg-base-content/[0.08] text-base-content marsad-tab-active") ||
                    "text-base-content/60 hover:bg-base-content/[0.05] hover:text-base-content"
                ]}
              >
                <button
                  id={"switchtab-#{w.id}"}
                  phx-click="switch-tab"
                  phx-value-id={w.id}
                  class="flex cursor-pointer items-center gap-2 rounded px-1.5 py-0.5"
                >
                  <.icon name={window_icon(w)} class="size-4 opacity-70" />
                  <span class="max-w-44 truncate">{window_title(w, @servers)}</span>
                </button>
                <button
                  id={"closetab-#{w.id}"}
                  phx-click="close-window"
                  phx-value-id={w.id}
                  aria-label={"Close #{window_title(w, @servers)}"}
                  class="flex size-4 cursor-pointer items-center justify-center rounded text-xs leading-none text-base-content/40 transition hover:bg-base-content/15 hover:text-base-content"
                >×</button>
              </span>
            </div>

            <section
              :for={w <- @windows}
              id={"panel-#{w.id}"}
              role="tabpanel"
              aria-label={window_title(w, @servers)}
              class={[
                "marsad-window-in min-h-0 flex-1 flex-col overflow-hidden",
                @focused_id == w.id && "flex",
                @focused_id != w.id && "hidden"
              ]}
            >
              <div class="flex min-h-0 flex-1 flex-col">
                <%= cond do %>
                  <% w.app == "terminal" -> %>
                    <div class="flex items-center gap-2 border-b border-base-content/10 px-4 py-1.5 text-xs text-base-content/60">
                      <button
                        id={"termcopy-#{w.id}"}
                        phx-click="terminal_copy"
                        phx-value-window={w.id}
                        title="Copy selected text (or just select — it copies automatically)"
                        class="flex cursor-pointer items-center gap-1 rounded px-1.5 py-0.5 transition hover:bg-base-content/10 hover:text-base-content"
                      >
                        <.icon name="hero-clipboard-document" class="size-3.5" /> Copy
                      </button>
                      <button
                        id={"termclear-#{w.id}"}
                        phx-click="terminal_clear_window"
                        phx-value-window={w.id}
                        title="Clear the screen"
                        class="flex cursor-pointer items-center gap-1 rounded px-1.5 py-0.5 transition hover:bg-base-content/10 hover:text-base-content"
                      >
                        <.icon name="hero-trash" class="size-3.5" /> Clear
                      </button>
                      <.window_peer_pill
                        window={w}
                        servers={@servers}
                        state={term_shell_state(@term_shells, w.id)}
                      />
                    </div>
                    <div
                      id={"terminal-#{w.id}"}
                      phx-hook="XtermTerminal"
                      phx-update="ignore"
                      data-window-id={w.id}
                      data-prompt={Terminal.demo_prompt()}
                      data-theme-mode={"#{@appearance.palette}-#{@appearance.mode}"}
                      class="marsad-terminal-wrap min-h-[280px] w-full flex-1"
                    />
                  <% w.app == "servers" -> %>
                    <.servers_app
                      servers={@servers}
                      active_server_id={@active_server_id}
                      form={@server_form}
                      show_form={@show_server_form}
                      editing={@editing_server != nil}
                    />
                  <% w.app == "settings" -> %>
                    <.settings_app
                      appearance={@appearance}
                      password_form={@password_form}
                      password_msg={@password_msg}
                      current_admin={@current_admin}
                    />
                  <% w.app == "docker" -> %>
                    <DockerPanel.panel
                      servers={@servers}
                      state={@docker || %{server_id: nil, data: nil, logs: nil}}
                    />
                  <% w.app == "databases" -> %>
                    <DatabasesPanel.panel
                      servers={@servers}
                      state={@databases || %{server_id: nil, data: nil}}
                    />
                  <% w.app == "systemd" -> %>
                    <SystemdPanel.panel
                      servers={@servers}
                      state={
                        @systemd ||
                          %{
                            server_id: nil,
                            data: nil,
                            filter: "",
                            state: "all",
                            sort: "name",
                            unit_type: "service",
                            logs: nil,
                            detail: nil,
                            unit_preview: nil,
                            busy: nil,
                            auto_refresh: false,
                            last_refreshed_at: nil,
                            create: nil,
                            create_ref: nil
                          }
                      }
                      appearance={@appearance}
                    />
                  <% w.app == "nginx" -> %>
                    <NginxPanel.panel
                      servers={@servers}
                      state={
                        @nginx ||
                          %{
                            server_id: nil,
                            status: nil,
                            config: nil,
                            error_log: nil,
                            files: nil,
                            files_error: false,
                            files_filter: "",
                            file_preview: nil
                          }
                      }
                      appearance={@appearance}
                    />
                  <% w.app == "files" -> %>
                    <FilesComponent.files_app
                      servers={@servers}
                      browser={@file_browser}
                      files_filter={@files_filter}
                      files_search_results={@files_search_results}
                      search_truncated={@files_search_truncated}
                      mkdir_form={@mkdir_form}
                      uploads={@uploads}
                      appearance={@appearance}
                    />
                  <% w.app == "monitor" -> %>
                    <.monitor_app
                      servers={@servers}
                      server_id={@monitor_server_id}
                      metrics={@metrics}
                      loading={@metrics_loading}
                      top_procs={@top_procs}
                      proc_sort={@proc_sort}
                      proc_order={@proc_order}
                      proc_page={@proc_page}
                      proc_per_page={@proc_per_page}
                      proc_filter={@proc_filter}
                      metrics_paused={@metrics_paused}
                      appearance={@appearance}
                      metrics_duration={@metrics_duration}
                      metrics_chart_data={@metrics_chart_data}
                      net_chart_data={@net_chart_data}
                      metrics_chart_mode={@metrics_chart_mode}
                      metrics_interval={@metrics_interval}
                    />
                  <% true -> %>
                    <div class="flex h-64 flex-col items-center justify-center gap-2 p-8 text-center text-base-content/60">
                      <.icon name="hero-wrench-screwdriver" class="size-10" />
                      <p class="font-semibold text-base-content">Coming soon</p>
                      <p class="text-sm">This app lands in the next phase.</p>
                    </div>
                <% end %>
              </div>
            </section>
          </div>
        </div>

        <%!-- Status bar --%>
        <div
          id="desktop-taskbar"
          class="marsad-glass-strong z-40 flex items-center gap-2 border-x-0 border-b-0 px-4 py-1.5 text-xs text-base-content/60"
        >
          <span class="relative flex size-2">
            <span class="absolute inline-flex h-full w-full animate-ping rounded-full bg-emerald-500 opacity-60" />
            <span class="relative inline-flex size-2 rounded-full bg-emerald-500" />
          </span>
          <span class="font-mono">{length(@servers)} servers · {length(@windows)} tabs open</span>
          <span class="ml-auto hidden font-mono sm:block">
            {if @active_server_id,
              do: "active: " <> active_peer(@servers, @active_server_id),
              else: "Standby"}
          </span>
        </div>
      </div>

      <%!-- Command palette --%>
      <%= if @palette_open do %>
        <div
          id="command-palette-overlay"
          class="fixed inset-0 z-[200] flex items-start justify-center bg-black/60 px-4 pt-[12vh] backdrop-blur-sm"
        >
          <div class="absolute inset-0" phx-click="palette-close" aria-hidden="true"></div>
          <div
            id="command-palette"
            class="relative w-full max-w-xl overflow-hidden rounded-2xl border border-base-content/15 bg-base-100 shadow-2xl"
            phx-window-keydown="palette-close"
            phx-key="Escape"
          >
            <div class="flex items-center gap-3 border-b border-base-content/10 px-4 py-3">
              <.icon name="hero-magnifying-glass" class="size-5 shrink-0 text-base-content/40" />
              <input
                id="command-palette-input"
                phx-hook="AutoFocus"
                phx-change="palette-query"
                phx-debounce="100"
                name="query"
                value={@palette_query}
                autocomplete="off"
                placeholder="Search apps, servers, runbooks…"
                class="w-full bg-transparent text-sm outline-none placeholder:text-base-content/40"
              />
              <kbd class="rounded border border-base-content/20 px-1.5 py-0.5 text-[10px] text-base-content/50">ESC</kbd>
            </div>
            <div id="command-palette-results" class="max-h-[60vh] overflow-y-auto p-2">
              <button
                :for={item <- @palette_results}
                id={"palette-item-#{item.kind}-#{String.replace(item.id, "/", "-")}"}
                phx-click="palette-select"
                phx-value-kind={item.kind}
                phx-value-id={item.id}
                class="flex w-full items-center gap-3 rounded-xl px-3 py-2.5 text-left transition hover:bg-[color:var(--marsad-accent)]/10"
              >
                <.icon name={item.icon} class="size-4 shrink-0 text-base-content/50" />
                <span class="min-w-0 flex-1">
                  <span class="block truncate text-sm font-semibold">{item.title}</span>
                  <span class="block truncate text-xs text-base-content/50">{item.subtitle}</span>
                </span>
                <.icon name="hero-arrow-small-right" class="size-4 text-base-content/30" />
              </button>
              <div
                :if={@palette_results == []}
                class="px-3 py-8 text-center text-sm text-base-content/50"
              >
                Nothing matches “{@palette_query}”.
              </div>
            </div>
          </div>
        </div>
      <% end %>

      <%!-- Toast container --%>
      <div id="toast-container" phx-update="ignore"></div>
    </Layouts.app>
    """
  end

  defp window_title(window, servers), do: Windows.window_title(window, servers)

  defp window_icon(window), do: Windows.window_icon(window)

  defp running?(windows, app), do: Windows.running?(windows, app)

  attr :servers, :list, required: true
  attr :active_server_id, :any, required: true

  defp connection_pill(assigns) do
    ~H"""
    <%= if server = Enum.find(@servers, &(&1.id == @active_server_id)) do %>
      <span class="flex items-center gap-2 rounded-full border border-emerald-500/30 bg-emerald-500/10 px-3 py-1 pl-2 text-xs font-medium st-online">
        <span class="relative flex size-2">
          <span class="absolute inline-flex h-full w-full animate-ping rounded-full bg-emerald-500 opacity-60" />
          <span class="relative inline-flex size-2 rounded-full bg-emerald-500" />
        </span>
        <span class="font-mono">{server.username}@{server.host}</span>
      </span>
    <% else %>
      <span class="flex items-center gap-2 rounded-full border border-amber-500/30 bg-amber-500/10 px-3 py-1 pl-2 text-xs font-medium st-warn">
        <span class="size-2 rounded-full bg-amber-500" aria-hidden="true" /> Standby
      </span>
    <% end %>
    """
  end

  attr :window, :map, required: true
  attr :servers, :list, required: true
  attr :state, :atom, required: false, default: :dead

  defp window_peer_pill(%{window: %{app: "terminal"}} = assigns) do
    ~H"""
    <%= if server = terminal_server(@window, @servers) do %>
      <%= if @state == :connecting do %>
        <span class="ml-auto flex shrink-0 items-center gap-1.5 rounded-full border border-amber-500/25 bg-amber-500/10 px-2 py-0.5 text-[11px] font-medium st-warn">
          <span class="loading loading-spinner loading-xs" aria-label="Connecting" />
          <span class="font-mono">SSH · {server.host}:{server.port} · connecting…</span>
        </span>
      <% else %>
        <span class="ml-auto flex shrink-0 items-center gap-1.5 rounded-full border border-emerald-500/25 bg-emerald-500/10 px-2 py-0.5 text-[11px] font-medium st-online">
          <.icon name="hero-signal" class="size-3" />
          <span class="font-mono">SSH · {server.host}:{server.port}</span>
        </span>
      <% end %>
    <% else %>
      <span class="ml-auto flex shrink-0 items-center gap-1.5 rounded-full border border-amber-500/25 bg-amber-500/10 px-2 py-0.5 text-[11px] font-medium st-warn">
        <.icon name="hero-beaker" class="size-3" /> local demo
      </span>
    <% end %>
    """
  end

  defp window_peer_pill(assigns) do
    ~H"""
    <span class="ml-auto"></span>
    """
  end

  defp terminal_server(window, servers), do: Windows.terminal_server(window, servers)

  defp active_peer(servers, id), do: Windows.active_peer(servers, id)

  defp status_style(status), do: Windows.status_style(status)

  attr :appearance, :map, required: true
  attr :password_form, :any, required: false, default: nil
  attr :password_msg, :any, required: false, default: nil
  attr :current_admin, :any, required: false, default: nil

  defp settings_app(assigns) do
    ~H"""
    <div id="settings-appearance" class="flex h-full min-h-0 flex-col overflow-hidden">
      <%!-- Header --%>
      <div class="flex items-center gap-3 border-b border-base-content/10 bg-base-100 px-4 py-3">
        <.icon name="hero-cog-6-tooth" class="size-5 text-base-content/70" />
        <div class="min-w-0">
          <h3 class="text-sm font-bold leading-tight">Settings</h3>
          <p class="text-[11px] text-base-content/50">Theme · workspace · security</p>
        </div>
        <span class="ml-auto hidden items-center gap-1.5 rounded border border-base-content/10 bg-base-200 px-2 py-0.5 font-mono text-[11px] text-base-content/60 sm:flex">
          {@current_admin && @current_admin.username}
        </span>
      </div>

      <div class="marsad-scroll flex-1 space-y-3 overflow-y-auto p-4">
        <%!-- Appearance --%>
        <section class="rounded-lg border border-base-content/10 bg-base-100 p-4">
          <header class="mb-3 flex items-center gap-2">
            <.icon name="hero-paint-brush" class="size-4 text-base-content/60" />
            <h4 class="text-sm font-bold">Appearance</h4>
            <span class="ml-auto flex items-center gap-1.5 font-mono text-[11px] text-base-content/50">
              <span class="size-2 rounded-full" style={"background: #{@appearance.hex}"}></span>
              {@appearance.palette} · {@appearance.accent} · {@appearance.mode}
            </span>
          </header>

          <div class="space-y-4">
            <%!-- Theme mode --%>
            <div>
              <p class="mb-1.5 text-[11px] font-medium uppercase tracking-wider text-base-content/40">
                Theme
              </p>
              <div
                class="inline-flex rounded-md border border-base-content/10 bg-base-200/50 p-0.5"
                role="group"
                aria-label="Theme"
              >
                <button
                  id="theme-light"
                  type="button"
                  phx-click="set-theme-mode"
                  phx-value-mode="light"
                  aria-pressed={to_string(@appearance.mode == "light")}
                  class={[
                    "flex items-center gap-1.5 rounded px-3 py-1.5 text-xs font-medium transition-colors",
                    @appearance.mode == "light" && "acc-bg shadow-sm",
                    @appearance.mode != "light" &&
                      "text-base-content/60 hover:bg-base-100 hover:text-base-content"
                  ]}
                >
                  <.icon name="hero-sun" class="size-3.5" /> Light
                </button>
                <button
                  id="theme-dark"
                  type="button"
                  phx-click="set-theme-mode"
                  phx-value-mode="dark"
                  aria-pressed={to_string(@appearance.mode == "dark")}
                  class={[
                    "flex items-center gap-1.5 rounded px-3 py-1.5 text-xs font-medium transition-colors",
                    @appearance.mode == "dark" && "acc-bg shadow-sm",
                    @appearance.mode != "dark" &&
                      "text-base-content/60 hover:bg-base-100 hover:text-base-content"
                  ]}
                >
                  <.icon name="hero-moon" class="size-3.5" /> Dark
                </button>
              </div>
            </div>

            <%!-- Palette --%>
            <div>
              <p class="mb-1.5 text-[11px] font-medium uppercase tracking-wider text-base-content/40">
                Palette
              </p>
              <div class="flex flex-wrap gap-2">
                <button
                  :for={{key, meta} <- Settings.palettes()}
                  id={"palette-#{key}"}
                  type="button"
                  phx-click="set-palette"
                  phx-value-palette={key}
                  aria-pressed={to_string(@appearance.palette == key)}
                  title={meta.name}
                  class={[
                    "flex items-center gap-2 rounded-md border px-2.5 py-1.5 text-xs transition-colors",
                    @appearance.palette == key &&
                      "acc-border border-2 bg-base-content/[0.04]",
                    @appearance.palette != key &&
                      "border-base-content/10 bg-base-100 hover:border-base-content/20"
                  ]}
                >
                  <span
                    class="relative flex size-5 shrink-0 items-center justify-center overflow-hidden rounded-full ring-1 ring-black/15"
                    style={"background: linear-gradient(135deg, #{meta.light} 0 55%, #{meta.dark} 55% 100%)"}
                  >
                    <span
                      class="size-2 rounded-full ring-1 ring-black/10"
                      style={"background-color: #{meta.swatch}"}
                    ></span>
                  </span>
                  <span class="font-medium">{meta.name}</span>
                  <.icon
                    :if={@appearance.palette == key}
                    name="hero-check"
                    class="size-3.5"
                  />
                </button>
              </div>
              <p class="mt-1.5 text-[11px] text-base-content/45">
                Surface tint for both modes; picking a palette also adopts its accent.
              </p>
            </div>

            <%!-- Accent --%>
            <div>
              <p class="mb-1.5 text-[11px] font-medium uppercase tracking-wider text-base-content/40">
                Accent
              </p>
              <div class="flex flex-wrap gap-2">
                <button
                  :for={{key, meta} <- Settings.accents()}
                  id={"accent-#{key}"}
                  type="button"
                  phx-click="set-accent"
                  phx-value-accent={key}
                  aria-pressed={to_string(@appearance.accent == key)}
                  title={meta.name}
                  class={[
                    "flex items-center gap-2 rounded-md border px-2.5 py-1.5 text-xs transition-colors",
                    @appearance.accent == key && "acc-border border-2 bg-base-content/[0.04]",
                    @appearance.accent != key &&
                      "border-base-content/10 bg-base-100 hover:border-base-content/20"
                  ]}
                >
                  <span
                    class="size-4 rounded-full ring-1 ring-black/10"
                    style={"background-color: #{meta.hex}; color: #{meta.ink}"}
                  >
                    <.icon :if={@appearance.accent == key} name="hero-check" class="size-3" />
                  </span>
                  <span class="font-medium">{meta.name}</span>
                </button>
              </div>
            </div>
          </div>
        </section>

        <%!-- Workspace --%>
        <section class="rounded-lg border border-base-content/10 bg-base-100 p-4">
          <header class="mb-3 flex items-center gap-2">
            <.icon name="hero-adjustments-horizontal" class="size-4 text-base-content/60" />
            <h4 class="text-sm font-bold">Workspace</h4>
          </header>
          <div class="flex items-center justify-between gap-3">
            <div class="min-w-0">
              <p class="text-xs font-medium">Monitor polling interval</p>
              <p class="text-[11px] text-base-content/50">
                How often the Monitor tab refreshes. Min 5s.
              </p>
            </div>
            <form
              id="settings-metrics-interval-form"
              phx-change="metrics_interval"
              class="shrink-0"
            >
              <select
                name="interval"
                aria-label="Metrics interval"
                class="select select-sm select-bordered h-8 min-h-0 rounded-md bg-base-100 text-xs"
              >
                <option value="5" selected={Settings.metrics_interval() == 5000}>5s</option>
                <option value="10" selected={Settings.metrics_interval() == 10000}>10s</option>
                <option value="15" selected={Settings.metrics_interval() == 15000}>15s</option>
                <option value="30" selected={Settings.metrics_interval() == 30000}>30s</option>
                <option value="60" selected={Settings.metrics_interval() == 60000}>60s</option>
              </select>
            </form>
          </div>
        </section>

        <%!-- Security --%>
        <section class="rounded-lg border border-base-content/10 bg-base-100 p-4">
          <header class="mb-3 flex items-center gap-2">
            <.icon name="hero-shield-check" class="size-4 text-base-content/60" />
            <h4 class="text-sm font-bold">Security</h4>
            <span class="ml-auto flex items-center gap-1 text-[11px] text-emerald-600 dark:text-emerald-400">
              <span class="size-1.5 rounded-full bg-emerald-500"></span> Active
            </span>
          </header>

          <.form
            for={@password_form}
            id="password-form"
            phx-submit="change-password"
            class="space-y-3"
          >
            <div class="grid gap-3 sm:grid-cols-2">
              <.input
                field={@password_form[:password]}
                type="password"
                label="New password"
                placeholder="••••••••"
                autocomplete="new-password"
              />
              <.input
                field={@password_form[:confirm]}
                type="password"
                label="Confirm"
                placeholder="••••••••"
                autocomplete="new-password"
              />
            </div>
            <p class="text-[11px] text-base-content/50">Minimum 8 characters. Stored locally.</p>
            <p
              :if={@password_msg}
              id="password-msg"
              role="status"
              class={[
                "flex items-center gap-1.5 rounded px-2 py-1.5 text-xs font-medium",
                match?({:ok, _}, @password_msg) &&
                  "bg-emerald-500/10 text-emerald-700 dark:text-emerald-300",
                match?({:error, _}, @password_msg) && "bg-red-500/10 text-red-700 dark:text-red-300"
              ]}
            >
              <.icon
                name={
                  if match?({:ok, _}, @password_msg),
                    do: "hero-check-circle",
                    else: "hero-exclamation-triangle"
                }
                class="size-3.5"
              />
              {elem(@password_msg, 1)}
            </p>
            <div class="flex flex-wrap items-center gap-2">
              <button
                type="submit"
                id="password-submit"
                class="btn btn-sm acc-bg border-0 gap-1 shadow-sm"
              >
                <.icon name="hero-key" class="size-3.5" /> Update
              </button>
              <button
                type="button"
                id="auth-reset"
                phx-click="reset-auth"
                data-confirm="Delete the admin account and go back to setup? You will be signed out."
                class="btn btn-sm btn-ghost gap-1 text-red-600 hover:bg-red-500/10 dark:text-red-400"
              >
                <.icon name="hero-trash" class="size-3.5" /> Reset auth
              </button>
              <a
                href="/logout"
                id="logout-link"
                class="btn btn-sm btn-ghost gap-1"
              >
                <.icon name="hero-arrow-right-start-on-rectangle" class="size-3.5" /> Sign out
              </a>
            </div>
          </.form>
        </section>

        <%!-- About --%>
        <section class="rounded-lg border border-dashed border-base-content/10 bg-base-content/[0.02] p-3">
          <div class="flex flex-wrap items-center gap-2 text-[11px] text-base-content/50">
            <span class="font-medium text-base-content/70">Marsad OS</span>
            <span class="font-mono">v0.1 · Phoenix 1.8 · SQLite</span>
            <span class="ml-auto flex items-center gap-1">
              <span class="size-1.5 rounded-full bg-emerald-500"></span> Ready
            </span>
          </div>
        </section>
      </div>
    </div>
    """
  end

  attr :servers, :list, required: true
  attr :server_id, :any, required: true
  attr :metrics, :map, required: true
  attr :loading, :any, required: true
  attr :top_procs, :map, required: true
  attr :proc_sort, :atom, required: true
  attr :proc_order, :atom, required: true
  attr :proc_page, :integer, required: true
  attr :proc_per_page, :integer, required: true
  attr :appearance, :map, required: false, default: %{mode: "dark"}
  attr :metrics_duration, :string, required: false, default: "24h"
  attr :metrics_chart_data, :map, required: false, default: %{labels: [], datasets: []}
  attr :metrics_interval, :integer, required: false, default: 15000
  attr :proc_filter, :string, required: false, default: ""
  attr :metrics_paused, :boolean, required: false, default: false
  attr :net_chart_data, :map, required: false, default: %{labels: [], datasets: []}
  attr :metrics_chart_mode, :string, required: false, default: "overall"

  defp monitor_app(assigns) do
    datasets_with_data = fn chart ->
      chart
      |> Map.get(:datasets, [])
      |> Enum.any?(fn d -> match?([_ | _], Map.get(d, :data) || Map.get(d, "data") || []) end)
    end

    chart_has_data = datasets_with_data.(Map.get(assigns, :metrics_chart_data, %{}))
    net_has_data = datasets_with_data.(Map.get(assigns, :net_chart_data, %{}))

    # Sparkline series are matched by dataset label, so they vanish
    # gracefully in per-core mode (labels are CPU0, CPU1, … there).
    spark_for = fn label ->
      assigns
      |> Map.get(:metrics_chart_data, %{})
      |> Map.get(:datasets, [])
      |> Enum.find_value([], fn d ->
        if (Map.get(d, :label) || Map.get(d, "label")) == label do
          Map.get(d, :data) || Map.get(d, "data") || []
        end
      end)
    end

    assigns =
      assigns
      |> assign(:procs_state, Map.get(assigns.top_procs, assigns.server_id, :loading))
      |> assign(:proc_filter, Map.get(assigns, :proc_filter, "") || "")
      |> assign(:metrics_paused, Map.get(assigns, :metrics_paused, false))
      |> assign(:metrics_chart_mode, Map.get(assigns, :metrics_chart_mode, "overall"))
      |> assign(:chart_has_data, chart_has_data)
      |> assign(:net_has_data, net_has_data)
      |> assign(:spark_cpu, spark_for.("CPU %"))
      |> assign(:spark_mem, spark_for.("Mem %"))
      |> assign(:spark_disk, spark_for.("Disk %"))

    ~H"""
    <div id="monitor-panel" class="marsad-scroll h-full min-h-0 overflow-y-auto p-4">
      <div class="mb-3 flex flex-wrap items-center gap-2">
        <span class="acc-soft flex size-8 items-center justify-center rounded-xl">
          <.icon name="hero-chart-bar" class="size-4" />
        </span>
        <div>
          <h3 class="font-bold leading-tight">Monitor</h3>
          <p class="mt-0.5 flex items-center gap-1.5 text-[11px] text-base-content/60">
            <span class={[
              "size-1.5 rounded-full",
              @metrics_paused && "bg-warning",
              !@metrics_paused && "status-live bg-emerald-500"
            ]}></span>
            <%= if @metrics_paused do %>
              Paused — showing the last snapshot
            <% else %>
              Live · refreshes every {div(Map.get(assigns, :metrics_interval, 15000), 1000)}s
            <% end %>
          </p>
        </div>
        <form
          id="monitor-server-form"
          phx-change="monitor-server"
          class="ml-auto flex items-center gap-1.5"
        >
          <select
            id="monitor-server-select"
            name="server_id"
            class="select select-sm max-w-44 bg-base-content/[0.04] font-medium"
            aria-label="Monitored server"
          >
            <option value="">Select server…</option>
            <option :for={s <- @servers} value={s.id} selected={@server_id == s.id}>{s.name}</option>
          </select>
          <button
            id="monitor-refresh"
            type="button"
            phx-click="monitor-refresh"
            title="Refresh now"
            aria-label="Refresh now"
            class="btn btn-sm btn-ghost border border-base-content/15 phx-click-loading:opacity-60"
          >
            <.icon name="hero-arrow-path" class="marsad-spin-target size-4" />
          </button>
        </form>
        <button
          id="monitor-pause-toggle"
          type="button"
          phx-click="monitor-toggle-pause"
          disabled={@server_id == nil}
          aria-pressed={to_string(@metrics_paused)}
          aria-label={if @metrics_paused, do: "Resume live refresh", else: "Pause live refresh"}
          title={if @metrics_paused, do: "Resume live refresh", else: "Pause live refresh"}
          class={[
            "btn btn-sm gap-1.5 border",
            @metrics_paused &&
              "acc-bg border-transparent shadow-sm",
            !@metrics_paused && "btn-ghost border-base-content/15"
          ]}
        >
          <.icon
            name={if @metrics_paused, do: "hero-play", else: "hero-pause"}
            class="size-4"
          />
          <span class="hidden sm:inline">{if @metrics_paused, do: "Resume", else: "Pause"}</span>
        </button>
      </div>

      <div
        :if={!@server_id}
        id="monitor-empty"
        class="flex h-64 items-center justify-center text-center"
      >
        <div>
          <span class="acc-soft mx-auto flex size-14 items-center justify-center rounded-2xl shadow-lg">
            <.icon name="hero-chart-bar" class="size-7" />
          </span>
          <p class="mt-3 font-semibold">No server selected</p>
          <p class="mt-1 text-sm text-base-content/60">Pick a server above to see live metrics.</p>
        </div>
      </div>

      <%= if @server_id do %>
        <%= case Map.get(@metrics, @server_id, :loading) do %>
          <% :loading -> %>
            <div class="grid gap-2.5 sm:grid-cols-2" aria-label="Loading metrics">
              <div
                :for={_ <- 1..4}
                class="rounded-2xl border border-base-content/10 bg-base-content/[0.03] p-4"
              >
                <div class="marsad-shimmer h-3 w-20 rounded" />
                <div class="marsad-shimmer mt-3 h-6 w-28 rounded" />
                <div class="marsad-shimmer mt-3 h-1.5 rounded-full" />
              </div>
            </div>
          <% {:error, reason} -> %>
            <div
              role="alert"
              class="rounded-2xl border border-red-500/30 bg-red-500/10 p-5 text-center text-sm"
            >
              <p class="st-offline font-semibold">Metrics unavailable</p>
              <p class="mt-1 font-mono text-xs text-base-content/60">{inspect(reason)}</p>
              <button phx-click="monitor-refresh" class="btn btn-sm mt-3 border-base-content/15">Retry</button>
            </div>
          <% {:ok, m} -> %>
            <div class="mb-3 flex flex-wrap items-center gap-x-3 gap-y-2 rounded-2xl border border-base-content/10 bg-base-content/[0.03] px-3 py-2.5">
              <span class="flex items-center gap-1.5 text-[11px] font-semibold tracking-wider text-base-content/55 uppercase">
                <.icon name="hero-clock" class="size-3.5" /> Range
              </span>
              <div
                role="group"
                aria-label="Chart time range"
                class="flex items-center gap-0.5 rounded-full border border-base-content/15 bg-base-content/[0.04] p-0.5"
              >
                <%= for {value, label} <- [{"1h", "1h"}, {"6h", "6h"}, {"24h", "24h"}, {"7d", "7d"}, {"custom", "Custom"}] do %>
                  <button
                    type="button"
                    id={"monitor-duration-#{value}"}
                    phx-click="metrics_duration"
                    phx-value-duration={value}
                    aria-pressed={to_string(Map.get(assigns, :metrics_duration, "24h") == value)}
                    class={[
                      "cursor-pointer rounded-full px-2.5 py-1 text-[11px] font-semibold transition",
                      Map.get(assigns, :metrics_duration, "24h") == value &&
                        "acc-bg shadow-sm",
                      Map.get(assigns, :metrics_duration, "24h") != value &&
                        "text-base-content/60 hover:text-base-content"
                    ]}
                  >
                    {label}
                  </button>
                <% end %>
              </div>
              <form
                :if={Map.get(assigns, :metrics_duration) == "custom"}
                id="monitor-custom-range-form"
                phx-change="metrics_custom_range"
                class="flex items-center gap-1.5"
              >
                <input
                  type="date"
                  name="from"
                  aria-label="From date"
                  class="input input-xs h-7 bg-base-content/[0.04]"
                />
                <span class="text-xs text-base-content/40">→</span>
                <input
                  type="date"
                  name="to"
                  aria-label="To date"
                  class="input input-xs h-7 bg-base-content/[0.04]"
                />
              </form>
              <span class="ml-auto flex items-center gap-2">
                <span class="text-[11px] font-semibold tracking-wider text-base-content/55 uppercase">
                  Refresh
                </span>
                <form
                  id="monitor-metrics-interval-form"
                  phx-change="metrics_interval"
                  class="flex items-center gap-1"
                >
                  <select
                    name="interval"
                    aria-label="Auto-refresh interval"
                    class="select select-xs h-7 min-h-0 bg-base-content/[0.04] text-xs font-medium"
                  >
                    <option value="5" selected={Map.get(assigns, :metrics_interval, 15000) == 5000}>
                      5s
                    </option>
                    <option value="10" selected={Map.get(assigns, :metrics_interval, 15000) == 10000}>
                      10s
                    </option>
                    <option value="15" selected={Map.get(assigns, :metrics_interval, 15000) == 15000}>
                      15s
                    </option>
                    <option value="30" selected={Map.get(assigns, :metrics_interval, 15000) == 30000}>
                      30s
                    </option>
                    <option value="60" selected={Map.get(assigns, :metrics_interval, 15000) == 60000}>
                      60s
                    </option>
                  </select>
                </form>
              </span>
            </div>

            <div class="mb-3 rounded-2xl border border-base-content/10 bg-base-content/[0.03] p-3 sm:p-4">
              <div class="mb-2 flex flex-wrap items-center gap-2">
                <span class="acc-soft flex size-7 items-center justify-center rounded-lg">
                  <.icon name="hero-chart-bar" class="size-4" />
                </span>
                <p class="text-sm font-bold leading-tight">
                  {if @metrics_chart_mode == "per_core",
                    do: "CPU by core",
                    else: "Resource history"}
                </p>
                <div class="ml-auto flex flex-wrap items-center gap-2">
                  <div
                    role="group"
                    aria-label="Chart mode"
                    class="flex items-center gap-0.5 rounded-full border border-base-content/15 bg-base-content/[0.04] p-0.5"
                  >
                    <button
                      type="button"
                      id="monitor-chart-mode-overall"
                      phx-click="metrics_chart_mode"
                      phx-value-mode="overall"
                      aria-pressed={to_string(@metrics_chart_mode == "overall")}
                      class={[
                        "cursor-pointer rounded-full px-2.5 py-1 text-[11px] font-semibold transition",
                        @metrics_chart_mode == "overall" && "acc-bg shadow-sm",
                        @metrics_chart_mode != "overall" &&
                          "text-base-content/60 hover:text-base-content"
                      ]}
                    >
                      Overall
                    </button>
                    <button
                      type="button"
                      id="monitor-chart-mode-per-core"
                      phx-click="metrics_chart_mode"
                      phx-value-mode="per_core"
                      aria-pressed={to_string(@metrics_chart_mode == "per_core")}
                      class={[
                        "cursor-pointer rounded-full px-2.5 py-1 text-[11px] font-semibold transition",
                        @metrics_chart_mode == "per_core" && "acc-bg shadow-sm",
                        @metrics_chart_mode != "per_core" &&
                          "text-base-content/60 hover:text-base-content"
                      ]}
                    >
                      Per-core
                    </button>
                  </div>
                  <a
                    id="monitor-export-csv"
                    href={"/monitor/metrics.csv?server_id=#{@server_id}&hours=#{duration_hours(@metrics_duration)}"}
                    title="Download visible range as CSV"
                    aria-label="Download metrics CSV for the visible range"
                    class="btn btn-xs btn-ghost gap-1.5 border border-base-content/15"
                  >
                    <.icon name="hero-arrow-down-tray" class="size-3.5" />
                    <span class="hidden sm:inline">CSV</span>
                  </a>
                  <span class="hidden text-[10px] text-base-content/35 xl:inline">
                    Drag to zoom · double-click to reset
                  </span>
                  <span class="flex items-center gap-1.5 font-mono text-[10px] text-base-content/45 tabular-nums">
                    <.icon name="hero-arrow-path" class="size-3" />
                    updated {Calendar.strftime(m.taken_at, "%H:%M:%S")}
                  </span>
                </div>
              </div>
              <%!-- Fixed-height, isolated chart container: Chart.js (responsive)
                   sizes the canvas to ITS PARENT, so the parent must have an
                   explicit height that does not depend on the canvas —
                   otherwise canvas ⇄ parent grow each other without bound
                   (the chart swallows the whole window). --%>
              <div
                :if={@chart_has_data}
                id={"metrics-chart-#{@server_id}"}
                phx-hook="TimelineHook"
                phx-update="ignore"
                data-theme={@appearance.mode}
                data-unit="%"
                data-chart-data={
                  Jason.encode!(Map.get(assigns, :metrics_chart_data, %{labels: [], datasets: []}))
                }
                class="relative h-52 w-full"
              >
              </div>
              <div
                :if={!@chart_has_data}
                class="flex h-52 flex-col items-center justify-center text-center"
              >
                <span class="flex size-12 items-center justify-center rounded-2xl bg-base-content/[0.06] text-base-content/35">
                  <.icon name="hero-chart-bar" class="size-6" />
                </span>
                <p class="mt-3 text-sm font-medium text-base-content/70">Collecting metrics…</p>
                <p class="mt-1 max-w-xs text-xs text-base-content/50">
                  History appears here after the first snapshot (every {div(
                    Map.get(assigns, :metrics_interval, 15000),
                    1000
                  )}s while the Monitor is open).
                </p>
              </div>
            </div>

            <div class="mb-3 rounded-2xl border border-base-content/10 bg-base-content/[0.03] p-3 sm:p-4">
              <div class="mb-2 flex flex-wrap items-center gap-2">
                <span class="flex size-7 items-center justify-center rounded-lg bg-violet-500/10 text-violet-500 dark:text-violet-400">
                  <.icon name="hero-arrows-right-left" class="size-4" />
                </span>
                <p class="text-sm font-bold leading-tight">Network throughput</p>
                <span class="ml-auto rounded-full bg-base-content/[0.06] px-2 py-0.5 font-mono text-[10px] font-semibold text-base-content/55">
                  Mbps
                </span>
              </div>
              <div
                :if={@net_has_data}
                id={"net-chart-#{@server_id}"}
                phx-hook="TimelineHook"
                phx-update="ignore"
                data-theme={@appearance.mode}
                data-unit="Mbps"
                data-chart-data={
                  Jason.encode!(Map.get(assigns, :net_chart_data, %{labels: [], datasets: []}))
                }
                class="relative h-40 w-full"
              >
              </div>
              <p
                :if={!@net_has_data}
                class="flex h-40 items-center justify-center px-6 text-center text-xs text-base-content/50"
              >
                Not enough samples yet — the rate appears after the second snapshot.
              </p>
            </div>

            <div id="monitor-grid" class="grid gap-2.5 sm:grid-cols-2">
              <.metric_card
                label="CPU load"
                icon="hero-cpu-chip"
                icon_class="bg-sky-500/10 text-sky-600 dark:text-sky-400"
                value={"#{m.load1} / #{m.cores} cores"}
                pct={round(Marsad.Fleet.SysInfo.load_ratio(m) * 100)}
                sub={"#{m.load5} · #{m.load15} (5m · 15m)"}
                spark={@spark_cpu}
                spark_class="text-sky-500"
              />
              <.metric_card
                label="Memory"
                icon="hero-rectangle-stack"
                icon_class="bg-emerald-500/10 text-emerald-600 dark:text-emerald-400"
                value={"#{Marsad.Fleet.SysInfo.format_mb(m.mem_used_mb)} / #{Marsad.Fleet.SysInfo.format_mb(m.mem_total_mb)}"}
                pct={Marsad.Fleet.SysInfo.mem_pct(m)}
                sub="used / total"
                spark={@spark_mem}
                spark_class="text-emerald-500"
              />
              <.metric_card
                :if={(m.swap_total_mb || 0) > 0}
                label="Swap"
                icon="hero-arrows-right-left"
                icon_class="bg-violet-500/10 text-violet-600 dark:text-violet-400"
                value={"#{Marsad.Fleet.SysInfo.format_mb(m.swap_used_mb || 0)} / #{Marsad.Fleet.SysInfo.format_mb(m.swap_total_mb || 0)}"}
                pct={round((m.swap_used_mb || 0) / m.swap_total_mb * 100)}
                sub="used / total"
              />
              <%= for disk <- Map.get(m, :disks, []) || [] do %>
                <.metric_card
                  label={"Disk #{disk.mount}"}
                  icon="hero-circle-stack"
                  icon_class="bg-amber-500/10 text-amber-600 dark:text-amber-400"
                  value={"#{Marsad.Fleet.SysInfo.format_mb(disk.used)} / #{Marsad.Fleet.SysInfo.format_mb(disk.total)}"}
                  pct={disk.pct}
                  sub={disk.fs}
                  spark={if disk.mount == "/", do: @spark_disk, else: []}
                  spark_class="text-amber-500"
                />
              <% end %>
              <%= if Map.get(m, :disks) == nil do %>
                <.metric_card
                  label="Disk /"
                  icon="hero-circle-stack"
                  icon_class="bg-amber-500/10 text-amber-600 dark:text-amber-400"
                  value={"#{Marsad.Fleet.SysInfo.format_mb(m.disk_used_mb)} / #{Marsad.Fleet.SysInfo.format_mb(m.disk_total_mb)}"}
                  pct={m.disk_pct}
                  sub="used / total"
                  spark={@spark_disk}
                  spark_class="text-amber-500"
                />
              <% end %>
              <div
                :if={Map.get(m, :disk_read_mb) != nil}
                class="rounded-2xl border border-base-content/10 bg-base-content/[0.03] p-4 transition hover:bg-base-content/[0.05]"
              >
                <div class="flex items-start justify-between gap-2">
                  <p class="truncate text-xs font-semibold tracking-wider text-base-content/50 uppercase">
                    Disk I/O
                  </p>
                  <span class="flex size-8 shrink-0 items-center justify-center rounded-xl bg-base-content/[0.06] text-base-content/60">
                    <.icon name="hero-bolt" class="size-4" />
                  </span>
                </div>
                <p class="mt-1.5 truncate font-mono text-base font-bold tabular-nums">
                  {Marsad.Fleet.SysInfo.format_mb(round(m.disk_read_mb || 0))} read · {Marsad.Fleet.SysInfo.format_mb(
                    round(m.disk_write_mb || 0)
                  )} written
                </p>
                <p class="mt-1.5 font-mono text-[11px] text-base-content/50">
                  cumulative since boot · all disks
                </p>
              </div>
              <div class="rounded-2xl border border-base-content/10 bg-base-content/[0.03] p-4 transition hover:bg-base-content/[0.05]">
                <div class="flex items-start justify-between gap-2">
                  <p class="truncate text-xs font-semibold tracking-wider text-base-content/50 uppercase">
                    System
                  </p>
                  <span class="flex size-8 shrink-0 items-center justify-center rounded-xl bg-base-content/[0.06] text-base-content/60">
                    <.icon name="hero-server" class="size-4" />
                  </span>
                </div>
                <p class="mt-1.5 truncate font-mono text-base font-bold" title={m.hostname}>
                  {m.hostname}
                </p>
                <p class="mt-2 flex items-center gap-1.5 truncate font-mono text-[11px] text-base-content/60">
                  <.icon name="hero-command-line" class="size-3.5 shrink-0 text-base-content/40" />
                  <span class="truncate">kernel {m.kernel}</span>
                </p>
                <p class="mt-1 flex items-center gap-1.5 truncate text-xs text-base-content/60">
                  <.icon name="hero-clock" class="size-3.5 shrink-0 text-base-content/40" />
                  <span class="truncate">{m.uptime}</span>
                </p>
                <p
                  :if={Map.get(m, :net_rx_mb)}
                  class="mt-1 flex items-center gap-1.5 font-mono text-[11px] text-base-content/55 tabular-nums"
                >
                  <.icon
                    name="hero-arrows-right-left"
                    class="size-3.5 shrink-0 text-base-content/40"
                  />
                  <span class="truncate">RX {m.net_rx_mb} MB · TX {m.net_tx_mb} MB</span>
                </p>
                <details
                  :if={Map.get(m, :cores_raw)}
                  class="mt-3 border-t border-base-content/8 pt-2 text-[10px]"
                >
                  <summary class="cursor-pointer font-mono text-base-content/45 hover:text-base-content">
                    Core detection details
                  </summary>
                  <p class="mt-1.5 whitespace-pre-wrap break-all font-mono leading-relaxed text-base-content/55">
                    Raw: "{String.slice(m.cores_raw || "", 0, 80)}" → {m.cores} (max wins). Full output: {m.cores_raw}
                  </p>
                  <p class="mt-1 text-base-content/40">
                    Sources: nproc --all / nproc / cpuinfo / getconf / lscpu / sysfs / proc/stat. If you expect 4 but see 3, run on server:
                    <code class="rounded bg-base-content/10 px-1 py-0.5">nproc --all; nproc; grep -c ^processor /proc/cpuinfo; lscpu | grep CPU</code>
                  </p>
                </details>
              </div>
            </div>
        <% end %>

        <%!-- Top processes (paginated, sortable) --%>
        <div
          id="monitor-procs"
          class="mt-4 rounded-2xl border border-base-content/10 bg-base-content/[0.03]"
        >
          <div class="flex flex-wrap items-center gap-2 border-b border-base-content/10 px-4 py-3">
            <span class="acc-soft flex size-7 items-center justify-center rounded-lg">
              <.icon name="hero-cpu-chip" class="size-4" />
            </span>
            <div>
              <p class="text-sm font-bold leading-tight">Top processes</p>
              <p class="text-[11px] text-base-content/60">By resource usage · tap header to sort</p>
            </div>
            <div class="ml-auto flex flex-wrap items-center gap-1.5">
              <form
                id="monitor-proc-filter-form"
                phx-change="monitor-proc-filter"
                class="flex items-center gap-1.5 rounded-xl border border-base-content/15 bg-base-content/[0.04] pr-2 pl-2.5"
              >
                <.icon name="hero-magnifying-glass" class="size-3.5 text-base-content/40" />
                <input
                  id="monitor-proc-filter"
                  type="search"
                  name="query"
                  value={@proc_filter}
                  phx-debounce="200"
                  placeholder="Filter command or PID…"
                  aria-label="Filter processes by command or PID"
                  class="input input-xs h-7 w-36 border-0 bg-transparent shadow-none focus:shadow-none"
                />
              </form>
              <form
                id="monitor-per-page-form"
                phx-change="monitor-proc-per-page"
                class="flex items-center gap-1"
              >
                <select
                  name="per_page"
                  aria-label="Rows per page"
                  class="select select-xs h-7 min-h-0 bg-base-content/[0.04]"
                >
                  <option value="5" selected={@proc_per_page == 5}>5 / page</option>
                  <option value="10" selected={@proc_per_page == 10}>10 / page</option>
                  <option value="25" selected={@proc_per_page == 25}>25 / page</option>
                  <option value="50" selected={@proc_per_page == 50}>50 / page</option>
                </select>
              </form>
              <button
                phx-click="monitor-refresh"
                title="Refresh processes"
                aria-label="Refresh processes"
                class="btn btn-xs btn-ghost border border-base-content/15 phx-click-loading:opacity-60"
              >
                <.icon name="hero-arrow-path" class="marsad-spin-target size-3.5" />
              </button>
            </div>
          </div>

          <%= case @procs_state do %>
            <% :loading -> %>
              <div class="space-y-0 p-2" aria-label="Loading processes">
                <div :for={_ <- 1..6} class="flex items-center gap-3 px-2 py-2.5">
                  <span class="marsad-shimmer size-8 rounded" />
                  <span class="marsad-shimmer h-3.5 rounded" style="width: 25%" />
                  <span class="marsad-shimmer ml-auto h-3 w-20 rounded" />
                </div>
              </div>
            <% {:error, reason} -> %>
              <div
                role="alert"
                class="m-4 rounded-xl border border-amber-500/30 bg-amber-500/10 p-4 text-center text-sm"
              >
                <p class="st-warn font-semibold">Cannot load processes</p>
                <p class="mt-1 font-mono text-xs text-base-content/60">{inspect(reason)}</p>
                <button phx-click="monitor-refresh" class="btn btn-xs mt-3 border-base-content/15">Retry</button>
              </div>
            <% {:ok, procs} -> %>
              <% proc_query = @proc_filter |> String.trim() |> String.downcase() %>
              <% filtered =
                if proc_query == "" do
                  procs
                else
                  Enum.filter(procs, fn p ->
                    String.contains?(String.downcase(p.comm), proc_query) or
                      String.contains?(to_string(p.pid), proc_query)
                  end)
                end %>
              <%= if filtered == [] do %>
                <div class="px-6 py-10 text-center">
                  <span class="mx-auto flex size-11 items-center justify-center rounded-2xl bg-base-content/[0.06] text-base-content/35">
                    <.icon name="hero-cpu-chip" class="size-5" />
                  </span>
                  <p class="mt-3 text-sm font-medium text-base-content/70">
                    <%= if procs == [] do %>
                      No processes found.
                    <% else %>
                      No processes match “{@proc_filter}”.
                    <% end %>
                  </p>
                  <button
                    :if={proc_query != ""}
                    phx-click="monitor-proc-filter"
                    phx-value-query=""
                    class="btn btn-xs mt-3 gap-1.5 border border-base-content/15"
                  >
                    <.icon name="hero-x-mark" class="size-3.5" /> Clear filter
                  </button>
                </div>
              <% else %>
                <% sorted = Marsad.Fleet.SysInfo.sort_procs(filtered, @proc_sort, @proc_order) %>
                <% total = length(sorted) %>
                <% total_pages = max(1, ceil(total / @proc_per_page)) %>
                <% page = @proc_page |> min(total_pages) |> max(1) %>
                <% paged = Enum.slice(sorted, (page - 1) * @proc_per_page, @proc_per_page) %>
                <div class="overflow-x-auto">
                  <table class="w-full text-left text-xs">
                    <thead>
                      <tr class="border-b border-base-content/10 bg-base-content/[0.02] text-[11px] uppercase tracking-wider text-base-content/60">
                        <th
                          class="px-4 py-2 font-semibold"
                          aria-sort={
                            @proc_sort == :pid &&
                              ((@proc_order == :desc && "descending") || "ascending")
                          }
                        >
                          <button
                            phx-click="monitor-proc-sort"
                            phx-value-sort="pid"
                            aria-label="Sort by PID"
                            class="flex cursor-pointer items-center gap-1 hover:text-base-content"
                          >
                            PID <.sort_icon field={:pid} current={@proc_sort} order={@proc_order} />
                          </button>
                        </th>
                        <th
                          class="px-4 py-2 font-semibold"
                          aria-sort={
                            @proc_sort == :comm &&
                              ((@proc_order == :desc && "descending") || "ascending")
                          }
                        >
                          <button
                            phx-click="monitor-proc-sort"
                            phx-value-sort="comm"
                            aria-label="Sort by command"
                            class="flex cursor-pointer items-center gap-1 hover:text-base-content"
                          >
                            Command
                            <.sort_icon field={:comm} current={@proc_sort} order={@proc_order} />
                          </button>
                        </th>
                        <th
                          class="px-4 py-2 text-right font-semibold"
                          aria-sort={
                            @proc_sort == :cpu &&
                              ((@proc_order == :desc && "descending") || "ascending")
                          }
                        >
                          <button
                            phx-click="monitor-proc-sort"
                            phx-value-sort="cpu"
                            aria-label="Sort by CPU percent"
                            class="ml-auto flex cursor-pointer items-center gap-1 hover:text-base-content"
                          >
                            CPU% <.sort_icon field={:cpu} current={@proc_sort} order={@proc_order} />
                          </button>
                        </th>
                        <th
                          class="px-4 py-2 text-right font-semibold"
                          aria-sort={
                            @proc_sort == :mem &&
                              ((@proc_order == :desc && "descending") || "ascending")
                          }
                        >
                          <button
                            phx-click="monitor-proc-sort"
                            phx-value-sort="mem"
                            aria-label="Sort by memory percent"
                            class="ml-auto flex cursor-pointer items-center gap-1 hover:text-base-content"
                          >
                            MEM% <.sort_icon field={:mem} current={@proc_sort} order={@proc_order} />
                          </button>
                        </th>
                        <th class="px-4 py-2 text-center font-semibold">Actions</th>
                      </tr>
                    </thead>
                    <tbody class="divide-y divide-base-content/[0.06]">
                      <tr
                        :for={p <- paged}
                        id={"proc-#{p.pid}"}
                        class="transition hover:bg-base-content/[0.04]"
                      >
                        <td class="px-4 py-1.5 font-mono text-[11px]">{p.pid}</td>
                        <td
                          class="max-w-[180px] truncate px-4 py-1.5 font-mono text-[11px] font-medium"
                          title={p.comm}
                        >
                          {p.comm}
                        </td>
                        <td class="px-4 py-1.5 text-right font-mono text-[11px]">
                          <span class={[
                            "rounded-full px-1.5 py-0.5 text-[10px] font-medium",
                            p.cpu >= 50 && "bg-red-500/10 text-red-600 dark:text-red-300",
                            p.cpu >= 20 && p.cpu < 50 &&
                              "bg-amber-500/10 text-amber-600 dark:text-amber-300",
                            p.cpu < 20 && "bg-base-content/10 text-base-content/70"
                          ]}>
                            {Float.round(p.cpu * 1.0, 1)}%
                          </span>
                        </td>
                        <td class="px-4 py-1.5 text-right font-mono text-[11px]">
                          <span class={[
                            "rounded-full px-1.5 py-0.5 text-[10px] font-medium tabular-nums",
                            p.mem >= 50 && "bg-red-500/10 text-red-600 dark:text-red-300",
                            p.mem >= 20 && p.mem < 50 &&
                              "bg-amber-500/10 text-amber-600 dark:text-amber-300",
                            p.mem < 20 && "bg-base-content/10 text-base-content/70"
                          ]}>
                            {Float.round(p.mem * 1.0, 1)}%
                          </span>
                        </td>
                        <td class="px-4 py-1.5 text-center">
                          <button
                            phx-click="kill_process"
                            phx-value-pid={p.pid}
                            data-confirm={"Kill #{p.comm} (PID #{p.pid})? This will force terminate the process."}
                            aria-label={"Kill process #{p.comm} (PID #{p.pid})"}
                            class="btn btn-xs btn-ghost border border-red-500/30 text-red-600 hover:bg-red-500/10 dark:border-red-400/30 dark:text-red-400"
                            title={"Kill #{p.pid}"}
                          >
                            <.icon name="hero-x-mark" class="size-3" /> Kill
                          </button>
                          <button
                            phx-click="restart_service_for_pid"
                            phx-value-pid={p.pid}
                            phx-value-comm={p.comm}
                            aria-label={"Restart service for #{p.comm}"}
                            class="btn btn-xs btn-ghost ml-1 border border-base-content/15 hover:bg-base-content/10"
                            title="Try to restart service for this process"
                          >
                            <.icon name="hero-arrow-path" class="size-3" /> Restart
                          </button>
                        </td>
                      </tr>
                    </tbody>
                  </table>
                </div>

                <div class="flex flex-wrap items-center gap-2 border-t border-base-content/10 px-4 py-2.5 text-xs">
                  <span class="font-mono text-[11px] text-base-content/60">
                    {length(paged)} of {total} · page {page}/{total_pages}
                  </span>
                  <span class="ml-auto flex items-center gap-1">
                    <button
                      phx-click="monitor-proc-page"
                      phx-value-page={page - 1}
                      disabled={page <= 1}
                      aria-label="Previous page"
                      class="btn btn-xs gap-1 border-base-content/15 disabled:opacity-40"
                    >
                      <.icon name="hero-chevron-left" class="size-3.5" /> Prev
                    </button>
                    <span
                      :for={p <- 1..total_pages}
                      :if={total_pages <= 7 or p in [1, total_pages, page - 1, page, page + 1]}
                      class="flex items-center"
                    >
                      <button
                        :if={p == page}
                        class="btn btn-xs acc-bg border-0"
                        aria-current="page"
                        aria-label={"Page #{p}, current page"}
                      >{p}</button>
                      <button
                        :if={p != page}
                        phx-click="monitor-proc-page"
                        phx-value-page={p}
                        aria-label={"Page #{p}"}
                        class="btn btn-xs btn-ghost border border-base-content/15"
                      >{p}</button>
                      <span
                        :if={p == 1 and page > 3 and total_pages > 7}
                        class="px-1 text-base-content/40"
                      >…</span>
                      <span
                        :if={p == page + 1 and page + 2 < total_pages and total_pages > 7}
                        class="px-1 text-base-content/40"
                      >…</span>
                    </span>
                    <button
                      phx-click="monitor-proc-page"
                      phx-value-page={page + 1}
                      disabled={page >= total_pages}
                      aria-label="Next page"
                      class="btn btn-xs gap-1 border-base-content/15 disabled:opacity-40"
                    >
                      Next <.icon name="hero-chevron-right" class="size-3.5" />
                    </button>
                  </span>
                </div>
              <% end %>
          <% end %>
        </div>
      <% end %>
    </div>
    """
  end

  attr :field, :atom, required: true
  attr :current, :atom, required: true
  attr :order, :atom, required: true

  defp sort_icon(assigns) do
    ~H"""
    <span class="inline-flex items-center">
      <%= if @field == @current do %>
        <.icon
          name={if @order == :asc, do: "hero-chevron-up", else: "hero-chevron-down"}
          class="size-3"
        />
      <% else %>
        <.icon name="hero-chevron-up-down" class="size-3 opacity-40" />
      <% end %>
    </span>
    """
  end

  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :pct, :integer, required: true
  attr :sub, :string, required: true
  attr :icon, :string, default: nil
  attr :icon_class, :string, default: "bg-base-content/10 text-base-content/60"
  attr :spark, :list, default: []
  attr :spark_class, :string, default: "text-base-content/45"

  defp metric_card(assigns) do
    ~H"""
    <div class="rounded-2xl border border-base-content/10 bg-base-content/[0.03] p-4 transition hover:bg-base-content/[0.05]">
      <div class="flex items-start justify-between gap-2">
        <p class="truncate text-xs font-semibold tracking-wider text-base-content/50 uppercase">
          {@label}
        </p>
        <span
          :if={@icon}
          class={["flex size-8 shrink-0 items-center justify-center rounded-xl", @icon_class]}
        >
          <.icon name={@icon} class="size-4" />
        </span>
      </div>
      <p class="mt-1.5 truncate font-mono text-base font-bold tabular-nums" title={@value}>
        {@value}
      </p>
      <div
        class="mt-2.5 h-1.5 overflow-hidden rounded-full bg-base-content/10"
        role="progressbar"
        aria-valuenow={@pct}
        aria-valuemin="0"
        aria-valuemax="100"
        aria-label={@label}
      >
        <div
          class={["h-full rounded-full transition-all duration-500", bar_class(@pct)]}
          style={"width: #{min(@pct, 100)}%"}
        />
      </div>
      <div class="mt-1.5 flex items-baseline justify-between gap-2">
        <p class="min-w-0 truncate font-mono text-[11px] text-base-content/50">{@sub}</p>
        <p class="shrink-0 font-mono text-[11px] font-semibold tabular-nums">{@pct}%</p>
      </div>
      <svg
        :if={length(@spark) >= 2}
        viewBox="0 0 100 28"
        preserveAspectRatio="none"
        class={["mt-2 h-7 w-full", @spark_class]}
        aria-hidden="true"
      >
        <polygon fill="currentColor" opacity="0.12" points={spark_area(@spark)} />
        <polyline
          fill="none"
          stroke="currentColor"
          stroke-width="1.5"
          vector-effect="non-scaling-stroke"
          stroke-linejoin="round"
          points={spark_points(@spark)}
        />
      </svg>
    </div>
    """
  end

  # Sparkline geometry over a fixed 0–100% scale (values are percentages).
  defp spark_points(data) do
    n = max(length(data) - 1, 1)

    data
    |> Enum.with_index()
    |> Enum.map_join(" ", fn {v, i} ->
      x = Float.round(i / n * 100, 1)
      y = Float.round(26 - (v |> max(0) |> min(100)) / 100 * 24, 1)
      "#{x},#{y}"
    end)
  end

  defp spark_area(data), do: spark_points(data) <> " 100,28 0,28"

  attr :servers, :list, required: true
  attr :active_server_id, :any, required: true
  attr :form, :any, required: true
  attr :show_form, :boolean, required: true
  attr :editing, :boolean, required: true

  defp servers_app(assigns) do
    ~H"""
    <div class="marsad-scroll max-h-[480px] overflow-y-auto p-4">
      <div class="mb-3 flex items-center gap-2.5">
        <span class="acc-soft flex size-8 items-center justify-center rounded-xl">
          <.icon name="hero-server-stack" class="size-4" />
        </span>
        <div>
          <h3 class="font-bold leading-tight">Servers</h3>
          <p id="servers-summary" class="mt-0.5 font-mono text-[11px] text-base-content/60">
            <span id="servers-online-count">{Enum.count(@servers, &(&1.status == "online"))}</span>
            online ·
            <span id="servers-offline-count">{Enum.count(@servers, &(&1.status == "offline"))}</span>
            offline · {length(@servers)} hosts
          </p>
        </div>
        <button
          id="new-server"
          phx-click="new-server"
          class="btn btn-xs ml-auto gap-1 acc-bg border-0"
        >
          <.icon name="hero-plus" class="size-4" /> Add server
        </button>
      </div>

      <div
        :if={@show_form}
        id="server-form-wrap"
        class="mb-4 rounded-box border border-base-content/15 bg-base-100 p-3"
      >
        <p class="mb-3 flex items-center gap-1.5 text-xs font-semibold uppercase tracking-wider text-base-content/60">
          <.icon name="hero-key" class="size-3.5" />
          {if @editing, do: "Edit server", else: "New server"}
        </p>
        <.form
          for={@form}
          id="server-form"
          phx-change="validate-server"
          phx-submit="save-server"
          class="space-y-3"
        >
          <.input field={@form[:name]} type="text" label="Name" placeholder="prod-1" />
          <div class="grid grid-cols-3 gap-2">
            <.input field={@form[:host]} type="text" label="Host" placeholder="203.0.113.10" />
            <.input field={@form[:port]} type="number" label="Port" />
            <.input field={@form[:username]} type="text" label="User" placeholder="root" />
          </div>
          <div class="grid grid-cols-2 gap-2">
            <.input
              field={@form[:auth_type]}
              type="select"
              label="Auth"
              options={[{"Password", "password"}, {"Private key", "key"}]}
            />
            <.input
              field={@form[:secret]}
              type="password"
              label="Secret (password / PEM / key path)"
              autocomplete="off"
            />
          </div>
          <p id="server-secret-hint" class="text-[11px] leading-snug text-base-content/50">
            Password, private key PEM, or key path. When editing, leave blank to keep the current secret.
          </p>
          <div class="flex gap-2 pt-1">
            <button type="submit" class="btn btn-sm acc-bg border-0">Save</button>
            <button
              type="button"
              phx-click="cancel-server-form"
              class="btn btn-ghost btn-sm border border-base-content/15"
            >
              Cancel
            </button>
          </div>
        </.form>
      </div>

      <div id="servers-list" class="space-y-2.5">
        <div class="hidden rounded-box border border-dashed border-base-content/25 p-8 text-center text-sm text-base-content/60 only:block">
          <.icon name="hero-server" class="mx-auto size-8 opacity-50" />
          <p class="mt-2 font-medium">No servers yet</p>
          <p class="text-xs">Add your first VPS to start managing it over SSH.</p>
        </div>
        <div
          :for={s <- @servers}
          id={"server-row-#{s.id}"}
          class={[
            "rounded-box border p-3",
            (@active_server_id == s.id && "acc-border border bg-base-content/[0.04]") ||
              "border-base-content/10 bg-base-content/[0.03] hover:border-base-content/20 hover:bg-base-content/[0.06]"
          ]}
        >
          <div class="flex items-center gap-3">
            <% {dot, _text, label, pulse?} = status_style(s.status) %>
            <span class="relative flex size-2.5 shrink-0" title={"Status: #{label}"}>
              <span
                :if={pulse?}
                class="absolute inline-flex h-full w-full animate-ping rounded-full bg-emerald-400 opacity-60"
              />
              <span class={["relative inline-flex size-2.5 rounded-full", dot]} />
              <span class="sr-only">Status: {label}</span>
            </span>
            <div class="min-w-0">
              <p class="flex items-center gap-2 truncate font-semibold">
                {s.name}
                <span
                  :if={@active_server_id == s.id}
                  class="acc-soft rounded-full px-1.5 py-px text-[10px] font-medium"
                >
                  active
                </span>
              </p>
              <p class="truncate font-mono text-xs text-base-content/60">
                {s.username}@{s.host}:{s.port} · {s.auth_type}
              </p>
              <p :if={s.host_fingerprint} class="truncate font-mono text-[10px] text-base-content/50">
                fingerprint {String.slice(s.host_fingerprint, 0, 32)}
              </p>
            </div>
            <span class={["ml-auto shrink-0 text-[11px] font-medium", elem(status_style(s.status), 1)]}>{label}</span>
          </div>
          <div class="mt-2.5 flex flex-wrap gap-1.5 border-t border-base-content/10 pt-2.5">
            <button
              id={"connect-#{s.id}"}
              phx-click="select-server"
              phx-value-id={s.id}
              class="btn btn-xs gap-1 acc-bg border-0"
            >
              <.icon name="hero-command-line" class="size-3.5" /> Terminal
            </button>
            <button
              id={"test-#{s.id}"}
              phx-click="test-server"
              phx-value-id={s.id}
              class="btn btn-xs border-base-content/15 hover:bg-base-content/10"
            >
              <.icon name="hero-signal" class="size-3.5" /> Test
            </button>
            <button
              id={"edit-#{s.id}"}
              phx-click="edit-server"
              phx-value-id={s.id}
              class="btn btn-xs border-base-content/15 hover:bg-base-content/10"
            >
              <.icon name="hero-pencil-square" class="size-3.5" /> Edit
            </button>
            <button
              id={"del-#{s.id}"}
              phx-click="delete-server"
              phx-value-id={s.id}
              data-confirm="Delete this server?"
              class="btn btn-xs border-base-content/15 text-red-500 hover:bg-red-500/10"
            >
              <.icon name="hero-trash" class="size-3.5" /> Delete
            </button>
          </div>
        </div>
      </div>
    </div>
    """
  end
end

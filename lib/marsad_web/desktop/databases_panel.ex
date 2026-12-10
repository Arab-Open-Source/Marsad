defmodule MarsadWeb.Desktop.DatabasesPanel do
  @moduledoc """
  Databases app: detected PostgreSQL / MySQL / MariaDB engines on the
  selected server, SQLite database files found on the host, their
  databases with sizes and connection counts, and service-level
  controls (start/stop/restart, terminate idle sessions).

  Mirrors `DockerPanel`: the panel renders from `@state`, all IO happens
  in `DesktopLive` through tasks that report back tagged messages, and
  this module only owns state shape, spawning and rendering.
  """

  use MarsadWeb, :html

  import MarsadWeb.Components.EmptyState
  import MarsadWeb.Components.LoadingState

  alias Marsad.Fleet.Databases
  alias Marsad.Helpers.Text

  attr :servers, :list, required: true
  attr :state, :map, required: true

  def panel(assigns) do
    ~H"""
    <div id="databases-panel" class="flex h-full min-h-0 flex-col">
      <div class="flex items-center gap-2 border-b border-base-content/10 px-3 py-2">
        <form id="databases-server-form" phx-change="db-server" class="flex items-center gap-2">
          <.icon name="hero-server-stack" class="size-4 text-base-content/50" />
          <select
            id="databases-server"
            name="server_id"
            class="select select-sm select-bordered max-w-44"
            aria-label="Database host"
          >
            <option value="">Select server…</option>
            <option :for={s <- @servers} value={s.id} selected={@state.server_id == s.id}>
              {s.name}
            </option>
          </select>
        </form>
        <button
          :if={@state.server_id}
          id="db-refresh"
          phx-click="db-refresh"
          title="Refresh"
          class="btn btn-xs btn-ghost border border-base-content/15 phx-click-loading:opacity-60"
        >
          <.icon name="hero-arrow-path" class="marsad-spin-target size-3.5" />
        </button>
        <span
          :if={@state.busy}
          id="db-busy"
          class="ml-auto flex shrink-0 items-center gap-1.5 text-[11px] text-base-content/60"
        >
          <span class="loading loading-spinner loading-xs" /> {busy_text(@state.busy)}…
        </span>
        <span
          :if={!@state.busy && match?({:ok, _}, @state.data)}
          class="ml-auto font-mono text-[11px] text-base-content/50"
        >
          {length(elem(@state.data, 1))} engines
        </span>
      </div>

      <.empty_state
        :if={!@state.server_id}
        id="db-empty"
        icon="hero-circle-stack"
        title="No server selected"
        description="Pick a server above to inspect its databases."
      />

      <div :if={@state.server_id} class="min-h-0 flex-1 overflow-y-auto p-4">
        <div :if={@state.data == nil} id="db-loading" class="py-10">
          <.loading_spinner text="Detecting database engines…" />
        </div>

        <div :if={@state.data == {:error, :timeout}} class="py-10 text-center">
          <p class="text-sm font-medium">Server did not answer in time</p>
          <p class="mt-1 text-xs text-base-content/55">
            The SSH session timed out. Check the host is reachable, then refresh.
          </p>
        </div>

        <div
          :if={match?({:error, reason} when reason not in [:timeout], @state.data)}
          class="py-10 text-center"
        >
          <p class="text-sm font-medium">Could not inspect databases</p>
          <p class="mt-1 font-mono text-[11px] text-base-content/55">
            {inspect(elem(@state.data, 1))}
          </p>
        </div>

        <div :if={match?({:ok, engines} when engines != [], @state.data)} class="space-y-4">
          <.engine_card :for={engine <- elem(@state.data, 1)} engine={engine} state={@state} />
        </div>

        <div :if={@state.data == {:ok, []}} class="py-10 text-center">
          <p class="text-sm font-medium">No database engines detected</p>
          <p class="mt-1 text-xs text-base-content/55">
            PostgreSQL or MySQL/MariaDB isn't running on this server — or isn't installed —
            and no SQLite database files were found under the usual roots.
          </p>
        </div>
      </div>
    </div>
    """
  end

  defp engine_card(assigns) do
    assigns = assign(assigns, :db_rows, database_rows(assigns.engine, assigns.state))

    ~H"""
    <section
      id={"db-engine-#{engine_key(@engine)}"}
      class="overflow-hidden rounded-xl border border-base-content/10 bg-base-content/[0.03]"
    >
      <header class="flex flex-wrap items-center gap-2 border-b border-base-content/10 px-3 py-2.5">
        <.icon name="hero-circle-stack" class="size-4 text-base-content/50" />
        <h3 class="text-sm font-semibold">{@engine.label}</h3>
        <span :if={@engine.version} class="font-mono text-[11px] text-base-content/55">{@engine.version}</span>
        <span :if={@engine.port} class="font-mono text-[11px] text-base-content/45">:{@engine.port}</span>
        <span
          :if={@engine.source == :docker}
          class="inline-flex items-center gap-1 rounded-full bg-sky-500/15 px-2 py-0.5 text-[11px] font-medium text-sky-600 dark:text-sky-400"
          title="Runs inside a Docker container on this server"
        >
          <.icon name="hero-cube" class="size-3" /> Docker · {@engine.container}
        </span>
        <span class={[
          "ml-auto inline-flex items-center gap-1.5 rounded-full px-2 py-0.5 text-[11px] font-medium",
          status_class(@engine.status)
        ]}>
          <span class={["size-1.5 rounded-full", status_dot_class(@engine.status)]} />
          {status_label(@engine.status)}
        </span>
      </header>

      <p
        :if={@engine.detail_error}
        class="border-b border-base-content/10 bg-amber-500/10 px-3 py-2 text-xs text-amber-700 dark:text-amber-300"
      >
        Details unavailable: <span class="font-mono text-[11px]">{@engine.detail_error}</span>
      </p>

      <div :if={@engine.clusters != []} class="border-b border-base-content/10 px-3 py-2">
        <p :for={c <- @engine.clusters} class="font-mono text-[11px] text-base-content/60">
          cluster {c.version}-{c.name} · {c.status} · {c.datadir}
        </p>
      </div>

      <div class="overflow-x-auto">
        <table class="w-full text-left text-xs">
          <thead>
            <tr class="border-b border-base-content/10 text-base-content/50">
              <th class="px-3 py-2 font-medium">Database</th>
              <th class="px-3 py-2 text-right font-medium">Size</th>
              <th class="px-3 py-2 text-right font-medium">Connections</th>
            </tr>
          </thead>
          <tbody>
            <tr :if={@engine.databases == []} class="text-base-content/50">
              <td colspan="3" class="px-3 py-3 text-center">
                No databases reported (service stopped or access denied).
              </td>
            </tr>
            <tr
              :for={row <- @db_rows}
              class="border-b border-base-content/5 last:border-0 hover:bg-base-content/[0.04]"
            >
              <td class="px-3 py-2 align-top">
                <div class="flex items-center gap-2">
                  <span class="font-mono font-medium">{row.db.name}</span>
                  <button
                    id={"db-open-#{dom_id(row.key)}"}
                    phx-click="db-tables"
                    phx-value-kind={@engine.kind}
                    phx-value-container={@engine.container}
                    phx-value-database={row.db.name}
                    disabled={@state.busy != nil}
                    class="btn btn-xs btn-ghost border border-base-content/15 disabled:opacity-40"
                    title="List tables in this database"
                  >
                    <.icon
                      name={if(row.entry.open, do: "hero-chevron-up", else: "hero-chevron-down")}
                      class="size-3.5"
                    /> Tables
                  </button>
                </div>
                <div
                  :if={row.entry.open}
                  class="mt-2 space-y-1 rounded-lg border border-base-content/10 bg-base-content/[0.02] p-2"
                >
                  <p
                    :if={row.entry.loading_tables}
                    class="flex items-center gap-1.5 text-[11px] text-base-content/55"
                  >
                    <span class="loading loading-spinner loading-xs" /> Loading tables…
                  </p>
                  <p :if={row.entry.tables_error} class="text-[11px] text-red-500">
                    Could not list tables: {error_text(row.entry.tables_error)}
                  </p>
                  <p
                    :if={row.entry.tables == []}
                    class="text-[11px] text-base-content/50"
                  >
                    No tables in this database.
                  </p>
                  <div :for={table <- row.entry.tables || []}>
                    <div class="flex items-center gap-2">
                      <button
                        id={"db-table-#{dom_id(row.key)}-#{table.name}"}
                        phx-click="db-describe"
                        phx-value-kind={@engine.kind}
                        phx-value-container={@engine.container}
                        phx-value-database={row.db.name}
                        phx-value-schema={table.schema}
                        phx-value-table={table.name}
                        disabled={@state.busy != nil}
                        class="btn btn-xs btn-ghost px-1 font-mono normal-case disabled:opacity-40"
                        title="Describe this table"
                      >
                        <.icon
                          name={
                            if(table_open?(row.entry, row.key, table),
                              do: "hero-chevron-up",
                              else: "hero-chevron-down"
                            )
                          }
                          class="size-3.5"
                        /> {table.name}
                      </button>
                      <span class="ml-auto font-mono text-[11px] text-base-content/50">
                        {format_size(table.size_bytes)} · {table.row_estimate || "—"} rows
                      </span>
                    </div>
                    <div
                      :if={table_open?(row.entry, row.key, table)}
                      id={
                        "db-schema-#{dom_id(table_key(row.key, table.schema, table.name))}"
                      }
                      class="mt-1.5 mb-2 ml-4 space-y-2 rounded-lg border border-base-content/10 bg-base-content/[0.03] p-2"
                    >
                      <p
                        :if={row.entry.loading_description}
                        class="flex items-center gap-1.5 text-[11px] text-base-content/55"
                      >
                        <span class="loading loading-spinner loading-xs" /> Loading schema…
                      </p>
                      <p :if={row.entry.description_error} class="text-[11px] text-red-500">
                        Could not describe table: {error_text(row.entry.description_error)}
                      </p>
                      <div :if={row.entry.description} class="space-y-2">
                        <table class="w-full text-left text-[11px]">
                          <thead>
                            <tr class="text-base-content/50">
                              <th class="py-1 pr-2 font-medium">Column</th>
                              <th class="py-1 pr-2 font-medium">Type</th>
                              <th class="py-1 pr-2 font-medium">Null</th>
                              <th class="py-1 pr-2 font-medium">Key</th>
                              <th class="py-1 font-medium">Default</th>
                            </tr>
                          </thead>
                          <tbody>
                            <tr
                              :for={col <- row.entry.description.columns}
                              class="border-t border-base-content/5"
                            >
                              <td class="py-1 pr-2 font-mono">{col.name}</td>
                              <td class="py-1 pr-2 font-mono text-base-content/70">{col.type}</td>
                              <td class="py-1 pr-2">
                                {if(col.nullable, do: "NULL", else: "NOT NULL")}
                              </td>
                              <td class="py-1 pr-2 font-mono">{Map.get(col, :key) || "—"}</td>
                              <td class="py-1 font-mono text-base-content/70">
                                {col[:default] || "—"}
                              </td>
                            </tr>
                          </tbody>
                        </table>
                        <div :if={row.entry.description.indexes != []}>
                          <p class="text-[11px] font-medium text-base-content/60">Indexes</p>
                          <p
                            :for={idx <- row.entry.description.indexes}
                            class="font-mono text-[11px] text-base-content/70"
                          >
                            {idx.name}
                            <span
                              :if={idx.primary}
                              class="ml-1 rounded-full bg-sky-500/15 px-1.5 py-0.5 text-[10px] font-medium text-sky-600 dark:text-sky-400"
                            >
                              PK
                            </span>
                            <span
                              :if={idx.unique && !idx.primary}
                              class="ml-1 rounded-full bg-violet-500/15 px-1.5 py-0.5 text-[10px] font-medium text-violet-600 dark:text-violet-400"
                            >
                              unique
                            </span>
                            ({Enum.join(idx.columns, ", ")})
                          </p>
                        </div>
                      </div>
                    </div>
                  </div>
                </div>
              </td>
              <td class="px-3 py-2 text-right align-top font-mono">
                {format_size(row.db.size_bytes)}
              </td>
              <td class="px-3 py-2 text-right align-top font-mono">
                {row.db.connections || "—"}
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <footer class="flex flex-wrap items-center gap-1.5 border-t border-base-content/10 px-3 py-2">
        <span
          :if={@engine.total_connections != nil}
          class="mr-1 font-mono text-[11px] text-base-content/50"
        >
          {@engine.total_connections} connections total
        </span>
        <span :if={@state.busy} class="mr-1 flex items-center gap-1 text-[11px] text-base-content/50">
          <span class="loading loading-spinner loading-xs" /> working…
        </span>
        <span class="ml-auto flex flex-wrap items-center gap-1.5">
          <button
            :if={@engine.unit && @engine.status == :stopped}
            id={"db-start-#{engine_key(@engine)}"}
            phx-click="db-action"
            phx-value-action="start"
            phx-value-unit={@engine.unit}
            disabled={@state.busy != nil}
            class="btn btn-xs btn-ghost border border-base-content/15 disabled:opacity-40"
          >
            Start
          </button>
          <button
            :if={@engine.unit && @engine.status == :running}
            id={"db-stop-#{engine_key(@engine)}"}
            phx-click="db-action"
            phx-value-action="stop"
            phx-value-unit={@engine.unit}
            disabled={@state.busy != nil}
            class="btn btn-xs btn-ghost border border-base-content/15 text-red-500 disabled:opacity-40"
          >
            Stop
          </button>
          <button
            :if={@engine.unit && @engine.status == :running}
            id={"db-restart-#{engine_key(@engine)}"}
            phx-click="db-action"
            phx-value-action="restart"
            phx-value-unit={@engine.unit}
            disabled={@state.busy != nil}
            class="btn btn-xs btn-ghost border border-base-content/15 disabled:opacity-40"
          >
            Restart
          </button>
          <button
            :if={@engine.source == :docker && @engine.status == :stopped}
            id={"db-docker-start-#{engine_key(@engine)}"}
            phx-click="db-container-action"
            phx-value-action="start"
            phx-value-container={@engine.container}
            disabled={@state.busy != nil}
            class="btn btn-xs btn-ghost border border-base-content/15 disabled:opacity-40"
          >
            Start container
          </button>
          <button
            :if={@engine.source == :docker && @engine.status == :running}
            id={"db-docker-stop-#{engine_key(@engine)}"}
            phx-click="db-container-action"
            phx-value-action="stop"
            phx-value-container={@engine.container}
            disabled={@state.busy != nil}
            class="btn btn-xs btn-ghost border border-base-content/15 text-red-500 disabled:opacity-40"
          >
            Stop container
          </button>
          <button
            :if={@engine.source == :docker && @engine.status == :running}
            id={"db-docker-restart-#{engine_key(@engine)}"}
            phx-click="db-container-action"
            phx-value-action="restart"
            phx-value-container={@engine.container}
            disabled={@state.busy != nil}
            class="btn btn-xs btn-ghost border border-base-content/15 disabled:opacity-40"
          >
            Restart container
          </button>
          <button
            :if={@engine.status == :running && @engine.kind != :sqlite}
            id={"db-terminate-#{engine_key(@engine)}"}
            phx-click="db-terminate-idle"
            phx-value-kind={@engine.kind}
            phx-value-container={@engine.container}
            disabled={@state.busy != nil}
            class="btn btn-xs btn-ghost border border-base-content/15 text-amber-600 disabled:opacity-40"
            title="Terminate idle sessions only — active work is untouched"
          >
            Terminate idle
          </button>
        </span>
      </footer>
    </section>
    """
  end

  # -- state + spawning (called from DesktopLive) --------------------------------

  def fresh_state(server_id) do
    %{
      server_id: server_id,
      data: nil,
      overview_ref: nil,
      busy: nil,
      action_ref: nil,
      tables_ref: nil,
      describe_ref: nil,
      expanded: %{}
    }
  end

  def spawn_overview(parent, server_id) do
    ref = make_ref()

    Task.start(fn ->
      send(parent, {:db_overview, ref, server_id, Databases.overview(server_id)})
    end)

    ref
  end

  def spawn_service_action(parent, server_id, unit, action) do
    ref = make_ref()

    Task.start(fn ->
      send(
        parent,
        {:db_action_done, ref, server_id, action, unit,
         Databases.service_action(server_id, unit, action)}
      )
    end)

    ref
  end

  def spawn_container_action(parent, server_id, container, action) do
    ref = make_ref()

    Task.start(fn ->
      send(
        parent,
        {:db_action_done, ref, server_id, action, container,
         Databases.container_action(server_id, container, action)}
      )
    end)

    ref
  end

  def spawn_terminate_idle(parent, server_id, kind, container \\ nil) do
    ref = make_ref()

    Task.start(fn ->
      send(
        parent,
        {:db_terminate_done, ref, server_id, kind,
         Databases.terminate_idle(server_id, kind, container)}
      )
    end)

    ref
  end

  def spawn_tables(parent, server_id, kind, container, database) do
    ref = make_ref()

    Task.start(fn ->
      send(
        parent,
        {:db_tables, ref, server_id, Databases.tables(server_id, kind, database, container)}
      )
    end)

    ref
  end

  def spawn_describe(parent, server_id, kind, container, database, schema, table) do
    ref = make_ref()

    Task.start(fn ->
      send(
        parent,
        {:db_describe, ref, server_id,
         Databases.describe_table(server_id, kind, database, schema, table, container)}
      )
    end)

    ref
  end

  # Identity of one expanded database / table inside `state.expanded`.
  # `DesktopLive` rebuilds the same keys from event params, so both
  # sides must go through these functions.
  def db_key(kind, container, database), do: "#{kind}-#{container || "host"}:#{database}"

  def table_key(db_key, schema, table), do: "#{db_key}:#{schema}.#{table}"

  # Toggles a database open/closed. Returns `{state, :load}` when the
  # caller must spawn the tables query, `:close` when the cached list
  # was simply hidden, and `:ignore` while a query is in flight.
  def toggle_database(state, key) do
    entry = entry_for(state, key)

    cond do
      entry.loading_tables or entry.loading_description ->
        {state, :ignore}

      entry.open and entry.tables != nil ->
        {put_entry(state, key, %{entry | open: false}), :close}

      true ->
        updated = %{entry | open: true, loading_tables: true, tables_error: nil}
        {put_entry(state, key, updated), :load}
    end
  end

  def toggle_table(state, key, table_key) do
    entry = entry_for(state, key)

    cond do
      entry.loading_description ->
        {state, :ignore}

      entry.open_table == table_key and entry.description != nil ->
        updated = %{entry | open_table: nil, description: nil, description_error: nil}
        {put_entry(state, key, updated), :close}

      true ->
        updated = %{
          entry
          | open_table: table_key,
            loading_description: true,
            description: nil,
            description_error: nil
        }

        {put_entry(state, key, updated), :load}
    end
  end

  def finish_tables(state, key, result) do
    entry = entry_for(state, key)

    updated =
      case result do
        {:ok, tables} -> %{entry | loading_tables: false, tables: tables, tables_error: nil}
        {:error, reason} -> %{entry | loading_tables: false, tables: nil, tables_error: reason}
      end

    put_entry(state, key, updated)
  end

  def finish_describe(state, key, table_key, result) do
    entry = entry_for(state, key)

    updated =
      if entry.open_table == table_key do
        case result do
          {:ok, description} ->
            %{
              entry
              | loading_description: false,
                description: description,
                description_error: nil
            }

          {:error, reason} ->
            %{entry | loading_description: false, description: nil, description_error: reason}
        end
      else
        entry
      end

    put_entry(state, key, updated)
  end

  defp fresh_entry do
    %{
      open: false,
      tables: nil,
      tables_error: nil,
      loading_tables: false,
      open_table: nil,
      description: nil,
      description_error: nil,
      loading_description: false
    }
  end

  defp entry_for(state, key), do: Map.get(Map.get(state, :expanded) || %{}, key, fresh_entry())

  defp put_entry(state, key, entry) do
    Map.put(state, :expanded, Map.put(Map.get(state, :expanded) || %{}, key, entry))
  end

  # -- helpers -------------------------------------------------------------------

  defp engine_key(engine), do: "#{engine.kind}-#{engine.container || "host"}"

  # Precomputed in `engine_card/1` so the `:for` loop only reads fields.
  defp database_rows(engine, state) do
    Enum.map(engine.databases, fn db ->
      key = db_key(engine.kind, engine.container, db.name)
      %{db: db, key: key, entry: entry_for(state, key)}
    end)
  end

  defp table_open?(entry, db_key, table) do
    entry.open_table != nil and
      entry.open_table == table_key(db_key, table.schema, table.name)
  end

  # SQLite database names are absolute paths, so `/` must go too —
  # otherwise the ids are unusable as CSS selectors.
  defp dom_id(key), do: String.replace(key, [":", ".", "/"], "-")

  defp error_text(reason) when is_binary(reason), do: reason
  defp error_text(reason), do: inspect(reason)

  defp status_label(:running), do: "Running"
  defp status_label(:stopped), do: "Stopped"
  defp status_label(_), do: "Unknown"

  defp status_class(:running), do: "bg-emerald-500/15 text-emerald-600 dark:text-emerald-400"
  defp status_class(:stopped), do: "bg-red-500/15 text-red-600 dark:text-red-400"
  defp status_class(_), do: "bg-base-content/10 text-base-content/60"

  defp status_dot_class(:running), do: "bg-emerald-500"
  defp status_dot_class(:stopped), do: "bg-red-500"
  defp status_dot_class(_), do: "bg-base-content/40"

  defp format_size(nil), do: "—"
  defp format_size(bytes), do: Text.format_size(bytes)

  defp busy_text(%{action: action}), do: "Running #{action}"
  defp busy_text(_), do: "Working"
end

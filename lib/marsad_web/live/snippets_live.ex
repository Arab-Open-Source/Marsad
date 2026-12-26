defmodule MarsadWeb.SnippetsLive do
  @moduledoc "Saved commands/runbooks with variables and multi-server execution."

  use MarsadWeb, :live_view

  alias Marsad.Fleet
  alias Marsad.Snippets
  alias Marsad.Snippets.Snippet

  @empty %{
    "name" => "",
    "description" => "",
    "category" => "general",
    "command" => "",
    "variables" => ""
  }

  @impl true
  def mount(params, _session, socket) do
    snippets = Snippets.list_snippets()

    selected =
      if id = params["run"],
        do: Enum.find(snippets, &("#{&1.id}" == "#{id}")),
        else: List.first(snippets)

    {:ok,
     socket
     |> assign(:page_title, "Runbooks")
     |> assign(:snippets, snippets)
     |> assign(:servers, Fleet.list_servers())
     |> assign(:selected, selected)
     |> assign(:form, to_form(@empty))
     |> assign(:editing_id, nil)
     |> assign(:show_form, false)
     |> assign(:values, %{})
     |> assign(:targets, %{})
     |> assign(:run_form, to_form(%{}))
     |> assign(:results, nil)
     |> assign(:run_busy, false)}
  end

  @impl true
  def handle_event("new", _params, socket) do
    {:noreply,
     socket
     |> assign(:form, to_form(@empty))
     |> assign(:editing_id, nil)
     |> assign(:show_form, true)}
  end

  def handle_event("edit", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.snippets, &("#{&1.id}" == "#{id}")) do
      nil ->
        {:noreply, socket}

      snippet ->
        attrs = %{
          "name" => snippet.name,
          "description" => snippet.description || "",
          "category" => snippet.category || "general",
          "command" => snippet.command,
          "variables" => snippet.variables || ""
        }

        {:noreply,
         socket
         |> assign(:form, to_form(attrs))
         |> assign(:editing_id, snippet.id)
         |> assign(:show_form, true)}
    end
  end

  def handle_event("cancel-form", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_form, false)
     |> assign(:form, to_form(@empty))
     |> assign(:editing_id, nil)}
  end

  def handle_event("save", %{"snippet" => attrs}, socket) do
    attrs = Map.put_new(attrs, "variables", "")

    result =
      if id = socket.assigns.editing_id do
        Snippets.update_snippet(Snippets.get_snippet!(id), attrs)
      else
        Snippets.create_snippet(attrs)
      end

    case result do
      {:ok, snippet} ->
        {:noreply,
         socket
         |> assign(:snippets, Snippets.list_snippets())
         |> assign(:selected, snippet)
         |> assign(:show_form, false)
         |> assign(:editing_id, nil)
         |> assign(:form, to_form(@empty))
         |> assign(:values, %{})
         |> put_flash(:info, "Runbook #{snippet.name} saved.")}

      {:error, changeset} ->
        {:noreply,
         socket
         |> assign(:form, to_form(changeset))
         |> put_flash(:error, "Could not save: #{inspect(changeset.errors)}")}
    end
  end

  def handle_event("delete", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.snippets, &("#{&1.id}" == "#{id}")) do
      nil ->
        {:noreply, socket}

      snippet ->
        {:ok, _} = Snippets.delete_snippet(snippet)
        snippets = Snippets.list_snippets()

        {:noreply,
         socket
         |> assign(:snippets, snippets)
         |> assign(
           :selected,
           if(socket.assigns.selected && socket.assigns.selected.id == snippet.id,
             do: List.first(snippets),
             else: socket.assigns.selected
           )
         )
         |> put_flash(:info, "Runbook #{snippet.name} deleted.")}
    end
  end

  def handle_event("select", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.snippets, &("#{&1.id}" == "#{id}")) do
      nil ->
        {:noreply, socket}

      snippet ->
        {:noreply,
         socket |> assign(:selected, snippet) |> assign(:values, %{}) |> assign(:results, nil)}
    end
  end

  def handle_event("run-input", params, socket) do
    values = for {k, v} <- params, k not in ["_csrf_token", "servers"], into: %{}, do: {k, v}

    targets =
      Map.get(params, "servers", %{}) |> Map.new(fn {k, v} -> {k, v != "false" and v != nil} end)

    {:noreply, socket |> assign(:values, values) |> assign(:targets, targets)}
  end

  def handle_event("run", _params, socket) do
    snippet = socket.assigns.selected

    if is_nil(snippet) do
      {:noreply, put_flash(socket, :error, "Select a runbook first.")}
    else
      command = Snippets.render(snippet.command, socket.assigns.values)

      server_ids =
        socket.assigns.targets
        |> Enum.filter(fn {_id, on?} -> on? end)
        |> Enum.map(fn {id, _} -> id end)

      if server_ids == [] do
        {:noreply, put_flash(socket, :error, "Select at least one server.")}
      else
        lv = self()
        servers = socket.assigns.servers
        ref = make_ref()

        Task.start(fn ->
          results =
            server_ids
            |> Task.async_stream(
              fn sid ->
                server = Enum.find(servers, &("#{&1.id}" == "#{sid}"))

                case Fleet.exec(String.to_integer(sid), command, 30_000) do
                  {:ok, result} ->
                    %{
                      server: (server && server.name) || sid,
                      ok: true,
                      output: result.stdout <> result.stderr
                    }

                  {:error, reason} ->
                    %{
                      server: (server && server.name) || sid,
                      ok: false,
                      output: "error: #{inspect(reason)}"
                    }
                end
              end,
              timeout: 45_000,
              ordered: true
            )
            |> Enum.map(fn {:ok, result} -> result end)

          send(lv, {:run_done, ref, results})
        end)

        {:noreply, socket |> assign(:run_busy, true) |> assign(:results, nil)}
      end
    end
  end

  @impl true
  def handle_info({:run_done, _ref, results}, socket) do
    {:noreply, socket |> assign(:run_busy, false) |> assign(:results, results)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} show_nav active_nav={:snippets}>
      <div id="snippets-page" class="marsad-page-in w-full">
        <div class="flex flex-wrap items-end justify-between gap-4">
          <div>
            <p class="marsad-eyebrow">Marsad · Fleet</p>
            <h1 class="marsad-page-title">Runbooks</h1>
            <p class="marsad-page-sub">
              Reusable commands with variables — run them on one or many servers.
            </p>
          </div>
          <div class="flex flex-wrap gap-2">
            <button id="snippet-new" phx-click="new" class="btn btn-primary gap-2 shadow-sm">
              <.icon name="hero-plus" class="size-4" /> New runbook
            </button>
            <.link
              navigate={~p"/desktop"}
              id="snippets-back-desktop"
              class="btn btn-ghost gap-2 border border-base-content/15"
            >
              <.icon name="hero-arrow-left" class="size-4" /> Desktop
            </.link>
          </div>
        </div>

        <%= if @show_form do %>
          <.form
            for={@form}
            id="snippet-form"
            phx-submit="save"
            class="marsad-card mt-6 grid gap-4 p-5 sm:p-6 md:grid-cols-2"
          >
            <label>
              <span class="mb-1.5 block text-[11px] font-semibold tracking-wider text-base-content/55 uppercase">
                Name
              </span>
              <.input field={@form[:name]} placeholder="e.g. Check disk usage" />
            </label>
            <label>
              <span class="mb-1.5 block text-[11px] font-semibold tracking-wider text-base-content/55 uppercase">
                Category
              </span>
              <.input field={@form[:category]} placeholder="general" />
            </label>
            <label class="md:col-span-2">
              <span class="mb-1.5 block text-[11px] font-semibold tracking-wider text-base-content/55 uppercase">
                Description
              </span>
              <.input field={@form[:description]} placeholder="What does this runbook do?" />
            </label>
            <label class="md:col-span-2">
              <span class="mb-1.5 block text-[11px] font-semibold tracking-wider text-base-content/55 uppercase">
                Command — use <code class="font-mono normal-case">{"{{name}}"}</code> for variables
              </span>
              <.input field={@form[:command]} type="textarea" rows={4} class="font-mono" />
            </label>
            <label class="md:col-span-2">
              <span class="mb-1.5 block text-[11px] font-semibold tracking-wider text-base-content/55 uppercase">
                Variables (auto-detected from command, or comma-separated)
              </span>
              <.input field={@form[:variables]} placeholder="host, path" />
            </label>
            <div class="flex gap-2 md:col-span-2">
              <button type="submit" id="snippet-save" class="btn btn-primary btn-sm shadow-sm">
                <.icon name="hero-check" class="size-4" /> Save runbook
              </button>
              <button
                type="button"
                id="snippet-cancel"
                phx-click="cancel-form"
                class="btn btn-ghost btn-sm border border-base-content/15"
              >
                Cancel
              </button>
            </div>
          </.form>
        <% end %>

        <div class="mt-6 grid gap-5 lg:grid-cols-[320px_1fr]">
          <%!-- Runbook list --%>
          <div id="snippet-list" class="marsad-card h-fit overflow-hidden">
            <div
              :for={snippet <- @snippets}
              id={"snippet-#{snippet.id}"}
              class={[
                "flex items-start gap-1.5 border-b border-base-content/8 p-3 transition-colors last:border-0 hover:bg-base-content/[0.03] sm:p-3.5",
                @selected && @selected.id == snippet.id &&
                  "bg-[color:var(--marsad-accent,var(--color-primary))]/10 shadow-[inset_3px_0_0_var(--marsad-accent,var(--color-primary))]"
              ]}
            >
              <button
                phx-click="select"
                phx-value-id={snippet.id}
                aria-current={@selected && @selected.id == snippet.id && "true"}
                class="min-w-0 flex-1 rounded-md text-left"
              >
                <span class="flex items-center gap-2">
                  <span class="min-w-0 flex-1 truncate text-sm font-semibold">{snippet.name}</span>
                  <span
                    :if={snippet.category}
                    class="shrink-0 rounded-full bg-base-200 px-2 py-0.5 text-[10px] font-semibold tracking-wide text-base-content/55 uppercase"
                  >
                    {snippet.category}
                  </span>
                </span>
                <span class="mt-0.5 block truncate text-xs text-base-content/50">
                  {snippet.description}
                </span>
              </button>
              <button
                id={"snippet-edit-#{snippet.id}"}
                phx-click="edit"
                phx-value-id={snippet.id}
                title="Edit"
                aria-label={"Edit runbook #{snippet.name}"}
                class="grid size-8 shrink-0 cursor-pointer place-items-center rounded-lg text-base-content/50 transition hover:bg-base-content/10 hover:text-base-content"
              >
                <.icon name="hero-pencil" class="size-4" />
              </button>
              <button
                id={"snippet-delete-#{snippet.id}"}
                phx-click="delete"
                phx-value-id={snippet.id}
                title="Delete"
                aria-label={"Delete runbook #{snippet.name}"}
                class="grid size-8 shrink-0 cursor-pointer place-items-center rounded-lg text-base-content/50 transition hover:bg-error/10 hover:text-error"
              >
                <.icon name="hero-trash" class="size-4" />
              </button>
            </div>
            <div :if={@snippets == []} class="px-6 py-12 text-center">
              <span class="mx-auto flex size-12 items-center justify-center rounded-2xl bg-primary/10 text-primary">
                <.icon name="hero-command-line" class="size-6" />
              </span>
              <p class="mt-3 text-sm font-medium text-base-content/70">No runbooks yet</p>
              <p class="mt-1 text-sm text-base-content/50">
                Create your first reusable command with “New runbook”.
              </p>
            </div>
          </div>

          <%!-- Run panel --%>
          <div :if={@selected} id="snippet-run-panel" class="marsad-card p-5 sm:p-6">
            <div class="flex flex-wrap items-start gap-3">
              <div class="min-w-0 flex-1">
                <h2 class="text-xl font-semibold tracking-tight">{@selected.name}</h2>
                <p :if={@selected.description} class="mt-1 text-sm text-base-content/60">
                  {@selected.description}
                </p>
              </div>
              <span
                :if={@selected.category}
                class="badge badge-ghost badge-sm font-medium uppercase"
              >
                {@selected.category}
              </span>
            </div>

            <div class="mt-4 flex items-center gap-2 text-[11px] font-semibold tracking-wider text-base-content/45 uppercase">
              <.icon name="hero-command-line" class="size-4" /> Command
            </div>
            <pre class="marsad-codeblock mt-2"><code>{@selected.command}</code></pre>

            <.form
              for={@run_form}
              id="snippet-run-form"
              phx-change="run-input"
              phx-submit="run"
              class="mt-6 grid gap-5"
            >
              <div>
                <span class="mb-2.5 block text-[11px] font-semibold tracking-wider text-base-content/55 uppercase">
                  Target servers
                </span>
                <div class="flex flex-wrap gap-2.5">
                  <label
                    :for={server <- @servers}
                    class="flex cursor-pointer items-center gap-2 rounded-xl border border-base-content/12 bg-base-200/50 px-3 py-2 text-sm transition hover:border-base-content/25 has-checked:border-primary has-checked:bg-primary/10"
                  >
                    <input
                      type="checkbox"
                      name={"servers[#{server.id}]"}
                      value="true"
                      checked={Map.get(@targets, to_string(server.id), false)}
                      class="checkbox checkbox-sm checkbox-primary"
                    />
                    {server.name}
                  </label>
                  <span :if={@servers == []} class="text-sm text-base-content/50">
                    No servers configured.
                  </span>
                </div>
              </div>

              <div :if={Snippet.variable_list(@selected) != []} class="grid gap-3 sm:grid-cols-2">
                <label :for={var <- Snippet.variable_list(@selected)}>
                  <span class="mb-1.5 inline-block rounded-md bg-base-200 px-1.5 py-0.5 font-mono text-xs text-base-content/70">
                    {var}
                  </span>
                  <input
                    type="text"
                    name={var}
                    value={Map.get(@values, var, "")}
                    placeholder={var}
                    class="input input-sm w-full font-mono"
                  />
                </label>
              </div>

              <div class="flex items-center gap-3 border-t border-base-content/10 pt-5">
                <button
                  type="submit"
                  id="snippet-run"
                  phx-disable-with="Running…"
                  class="btn btn-primary gap-2 shadow-sm"
                  disabled={@run_busy}
                >
                  <.icon name="hero-play" class="size-4" /> Run on selected servers
                </button>
                <span :if={@run_busy} class="flex items-center gap-2 text-sm text-base-content/55">
                  <.icon name="hero-arrow-path" class="size-4 motion-safe:animate-spin" /> Running…
                </span>
              </div>
            </.form>

            <div :if={@results} id="snippet-results" class="mt-6 space-y-3">
              <div
                :for={result <- @results}
                class="marsad-card overflow-hidden"
              >
                <div class="flex items-center justify-between gap-3 border-b border-base-content/8 bg-base-200/60 px-4 py-2.5">
                  <span class="flex min-w-0 items-center gap-2 text-sm font-semibold">
                    <.icon name="hero-server" class="size-4 shrink-0 text-base-content/40" />
                    <span class="truncate">{result.server}</span>
                  </span>
                  <span class={[
                    "badge badge-sm gap-1.5 font-medium",
                    result.ok && "badge-success",
                    !result.ok && "badge-error"
                  ]}>
                    <span class="size-1.5 rounded-full bg-current"></span>
                    {if result.ok, do: "ok", else: "failed"}
                  </span>
                </div>
                <pre class="marsad-codeblock max-h-72 overflow-auto rounded-none whitespace-pre-wrap shadow-none"><code>{result.output}</code></pre>
              </div>
            </div>
          </div>

          <div
            :if={!@selected}
            class="marsad-card border-dashed p-10 text-center text-sm text-base-content/50"
          >
            Select a runbook to run it.
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end
end

defmodule MarsadWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use MarsadWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://phoenix.hexdocs.pm/scopes.html)"

  attr :fluid, :boolean,
    default: false,
    doc: "when true, content fills the viewport (used by the desktop OS shell)"

  attr :show_nav, :boolean,
    default: false,
    doc: "when true, renders the primary app navigation (authenticated pages only)"

  attr :active_nav, :atom,
    default: nil,
    doc: "which nav entry is current (:overview, :desktop, :activity, :snippets)"

  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <header
      :if={!@fluid}
      class="navbar px-4 sm:px-6 lg:px-8 bg-base-100 border-b border-base-content/10"
    >
      <div class="flex-1">
        <a href="/" class="flex-1 flex w-fit items-center gap-3">
          <img
            src={~p"/images/logo.png"}
            width="52"
            height="52"
            class="hidden size-[52px] object-contain [[data-theme=dark]_&]:block"
            alt="Marsad logo"
          />
          <img
            src={~p"/images/logo-light.png"}
            width="52"
            height="52"
            class="hidden size-[52px] rounded-lg object-contain ring-1 ring-base-content/10 [[data-theme=light]_&]:block"
            alt="Marsad logo"
          />
          <span class="text-lg font-bold tracking-tight acc-text">Marsad</span>
        </a>
      </div>
      <div class="flex-none flex items-center gap-2">
        <nav
          :if={@show_nav}
          id="app-nav"
          aria-label="Primary"
          class="hidden items-center gap-1 md:flex"
        >
          <.link
            navigate={~p"/overview"}
            id="nav-overview"
            aria-current={@active_nav == :overview && "page"}
            class={[
              "btn btn-ghost btn-sm",
              @active_nav == :overview && "bg-base-200 font-semibold"
            ]}
          >
            Overview
          </.link>
          <.link
            navigate={~p"/desktop"}
            id="nav-desktop"
            aria-current={@active_nav == :desktop && "page"}
            class={[
              "btn btn-ghost btn-sm",
              @active_nav == :desktop && "bg-base-200 font-semibold"
            ]}
          >
            Desktop
          </.link>
          <.link
            navigate={~p"/activity"}
            id="nav-activity"
            aria-current={@active_nav == :activity && "page"}
            class={[
              "btn btn-ghost btn-sm",
              @active_nav == :activity && "bg-base-200 font-semibold"
            ]}
          >
            Activity
          </.link>
          <.link
            navigate={~p"/snippets"}
            id="nav-snippets"
            aria-current={@active_nav == :snippets && "page"}
            class={[
              "btn btn-ghost btn-sm",
              @active_nav == :snippets && "bg-base-200 font-semibold"
            ]}
          >
            Runbooks
          </.link>
          <.link
            navigate={~p"/reports"}
            id="nav-reports"
            aria-current={@active_nav == :reports && "page"}
            class={[
              "btn btn-ghost btn-sm",
              @active_nav == :reports && "bg-base-200 font-semibold"
            ]}
          >
            Reports
          </.link>
        </nav>
        <ul class="flex items-center gap-2 px-1">
          <li>
            <.theme_toggle />
          </li>
        </ul>
      </div>
    </header>

    <main :if={!@fluid} class="px-4 py-6 sm:px-6 lg:px-8">
      <div class="space-y-4">
        {render_slot(@inner_block)}
      </div>
    </main>

    <div :if={@fluid} class="h-screen w-screen overflow-hidden">
      {render_slot(@inner_block)}
    </div>

    <.flash_group flash={@flash} />
    """
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={
          show(".phx-client-error #client-error")
          |> JS.remove_attribute("hidden", to: ".phx-client-error #client-error")
        }
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={
          show(".phx-server-error #server-error")
          |> JS.remove_attribute("hidden", to: ".phx-server-error #server-error")
        }
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div class="card relative flex flex-row items-center border-2 border-base-300 bg-base-300 rounded-full">
      <div class="absolute w-1/3 h-full rounded-full border-1 border-base-200 bg-base-100 brightness-200 left-0 [[data-theme=light]_&]:left-1/3 [[data-theme=dark]_&]:left-2/3 [[data-theme-source=system]_&]:!left-0 transition-[left]" />

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
      >
        <.icon name="hero-computer-desktop-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
      >
        <.icon name="hero-sun-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
      >
        <.icon name="hero-moon-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>
    </div>
    """
  end
end

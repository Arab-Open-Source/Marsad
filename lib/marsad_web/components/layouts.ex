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
    <a
      :if={!@fluid}
      href="#main-content"
      class="sr-only focus:not-sr-only focus:absolute focus:top-3 focus:left-3 focus:z-50 focus:rounded-lg focus:bg-primary focus:px-4 focus:py-2 focus:text-sm focus:font-semibold focus:text-primary-content"
    >
      Skip to content
    </a>

    <header
      :if={!@fluid}
      class="sticky top-0 z-40 border-b border-base-content/10 bg-base-100/85 backdrop-blur-md"
    >
      <div class="mx-auto flex h-16 w-full max-w-[1400px] items-center gap-3 px-4 sm:px-6 lg:px-8">
        <a href="/" class="flex shrink-0 items-center gap-2.5" aria-label="Marsad — fleet overview">
          <img
            src={~p"/images/logo.png"}
            width="36"
            height="36"
            class="hidden size-9 object-contain [[data-theme=dark]_&]:block"
            alt=""
          />
          <img
            src={~p"/images/logo-light.png"}
            width="36"
            height="36"
            class="hidden size-9 rounded-[0.625rem] object-contain ring-1 ring-base-content/10 [[data-theme=light]_&]:block"
            alt=""
          />
          <span class="flex flex-col leading-none">
            <span class="text-[17px] font-bold tracking-tight acc-text">Marsad</span>
            <span class="mt-1 hidden text-[10px] font-semibold tracking-[0.18em] text-base-content/45 uppercase lg:block">
              Fleet console
            </span>
          </span>
        </a>

        <div class="ml-auto flex items-center gap-2 sm:gap-3">
          <nav
            :if={@show_nav}
            id="app-nav"
            aria-label="Primary"
            class="hidden items-center gap-1 rounded-full border border-base-content/10 bg-base-200/70 p-1 md:flex"
          >
            <.link
              navigate={~p"/overview"}
              id="nav-overview"
              aria-current={@active_nav == :overview && "page"}
              class={[
                "flex items-center gap-1.5 rounded-full px-3.5 py-1.5 text-sm font-medium whitespace-nowrap text-base-content/65 transition hover:bg-base-content/10 hover:text-base-content",
                @active_nav == :overview &&
                  "bg-base-content font-semibold text-base-100 shadow-sm hover:text-base-100"
              ]}
            >
              <.icon name="hero-squares-2x2" class="size-4" /> Overview
            </.link>
            <.link
              navigate={~p"/desktop"}
              id="nav-desktop"
              aria-current={@active_nav == :desktop && "page"}
              class={[
                "flex items-center gap-1.5 rounded-full px-3.5 py-1.5 text-sm font-medium whitespace-nowrap text-base-content/65 transition hover:bg-base-content/10 hover:text-base-content",
                @active_nav == :desktop &&
                  "bg-base-content font-semibold text-base-100 shadow-sm hover:text-base-100"
              ]}
            >
              <.icon name="hero-computer-desktop" class="size-4" /> Desktop
            </.link>
            <.link
              navigate={~p"/activity"}
              id="nav-activity"
              aria-current={@active_nav == :activity && "page"}
              class={[
                "flex items-center gap-1.5 rounded-full px-3.5 py-1.5 text-sm font-medium whitespace-nowrap text-base-content/65 transition hover:bg-base-content/10 hover:text-base-content",
                @active_nav == :activity &&
                  "bg-base-content font-semibold text-base-100 shadow-sm hover:text-base-100"
              ]}
            >
              <.icon name="hero-clock" class="size-4" /> Activity
            </.link>
            <.link
              navigate={~p"/snippets"}
              id="nav-snippets"
              aria-current={@active_nav == :snippets && "page"}
              class={[
                "flex items-center gap-1.5 rounded-full px-3.5 py-1.5 text-sm font-medium whitespace-nowrap text-base-content/65 transition hover:bg-base-content/10 hover:text-base-content",
                @active_nav == :snippets &&
                  "bg-base-content font-semibold text-base-100 shadow-sm hover:text-base-100"
              ]}
            >
              <.icon name="hero-command-line" class="size-4" /> Runbooks
            </.link>
            <.link
              navigate={~p"/reports"}
              id="nav-reports"
              aria-current={@active_nav == :reports && "page"}
              class={[
                "flex items-center gap-1.5 rounded-full px-3.5 py-1.5 text-sm font-medium whitespace-nowrap text-base-content/65 transition hover:bg-base-content/10 hover:text-base-content",
                @active_nav == :reports &&
                  "bg-base-content font-semibold text-base-100 shadow-sm hover:text-base-100"
              ]}
            >
              <.icon name="hero-document-chart-bar" class="size-4" /> Reports
            </.link>
          </nav>
          <.theme_toggle />
        </div>
      </div>

      <nav
        :if={@show_nav}
        id="app-nav-mobile"
        aria-label="Primary"
        class="marsad-no-scrollbar mx-auto flex w-full max-w-[1400px] gap-1.5 overflow-x-auto px-4 pb-3 sm:px-6 md:hidden lg:px-8"
      >
        <.link
          navigate={~p"/overview"}
          id="nav-overview-mobile"
          aria-current={@active_nav == :overview && "page"}
          class={[
            "flex shrink-0 items-center gap-1.5 rounded-full border border-base-content/10 bg-base-200/70 px-3 py-1.5 text-sm font-medium whitespace-nowrap text-base-content/70 transition",
            @active_nav == :overview &&
              "border-base-content bg-base-content font-semibold text-base-100"
          ]}
        >
          <.icon name="hero-squares-2x2" class="size-4" /> Overview
        </.link>
        <.link
          navigate={~p"/desktop"}
          id="nav-desktop-mobile"
          aria-current={@active_nav == :desktop && "page"}
          class={[
            "flex shrink-0 items-center gap-1.5 rounded-full border border-base-content/10 bg-base-200/70 px-3 py-1.5 text-sm font-medium whitespace-nowrap text-base-content/70 transition",
            @active_nav == :desktop &&
              "border-base-content bg-base-content font-semibold text-base-100"
          ]}
        >
          <.icon name="hero-computer-desktop" class="size-4" /> Desktop
        </.link>
        <.link
          navigate={~p"/activity"}
          id="nav-activity-mobile"
          aria-current={@active_nav == :activity && "page"}
          class={[
            "flex shrink-0 items-center gap-1.5 rounded-full border border-base-content/10 bg-base-200/70 px-3 py-1.5 text-sm font-medium whitespace-nowrap text-base-content/70 transition",
            @active_nav == :activity &&
              "border-base-content bg-base-content font-semibold text-base-100"
          ]}
        >
          <.icon name="hero-clock" class="size-4" /> Activity
        </.link>
        <.link
          navigate={~p"/snippets"}
          id="nav-snippets-mobile"
          aria-current={@active_nav == :snippets && "page"}
          class={[
            "flex shrink-0 items-center gap-1.5 rounded-full border border-base-content/10 bg-base-200/70 px-3 py-1.5 text-sm font-medium whitespace-nowrap text-base-content/70 transition",
            @active_nav == :snippets &&
              "border-base-content bg-base-content font-semibold text-base-100"
          ]}
        >
          <.icon name="hero-command-line" class="size-4" /> Runbooks
        </.link>
        <.link
          navigate={~p"/reports"}
          id="nav-reports-mobile"
          aria-current={@active_nav == :reports && "page"}
          class={[
            "flex shrink-0 items-center gap-1.5 rounded-full border border-base-content/10 bg-base-200/70 px-3 py-1.5 text-sm font-medium whitespace-nowrap text-base-content/70 transition",
            @active_nav == :reports &&
              "border-base-content bg-base-content font-semibold text-base-100"
          ]}
        >
          <.icon name="hero-document-chart-bar" class="size-4" /> Reports
        </.link>
      </nav>
    </header>

    <main
      :if={!@fluid}
      id="main-content"
      class="mx-auto w-full max-w-[1400px] px-4 py-6 sm:px-6 lg:px-8 lg:py-8"
    >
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
    <div
      role="group"
      aria-label="Theme"
      class="relative flex items-center rounded-full border border-base-content/15 bg-base-200 p-1"
    >
      <div
        aria-hidden="true"
        class="absolute top-1 bottom-1 left-1 w-8 rounded-full bg-base-100 shadow-sm ring-1 ring-base-content/10 transition-all duration-200 [[data-theme=light]_&]:left-[2.25rem] [[data-theme=dark]_&]:left-[4.25rem] [[data-theme-source=system]_&]:left-1"
      />

      <button
        type="button"
        aria-label="Use system theme"
        class="relative z-10 grid size-8 cursor-pointer place-items-center rounded-full text-base-content/70 transition hover:text-base-content"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
      >
        <.icon name="hero-computer-desktop-micro" class="size-4" />
      </button>

      <button
        type="button"
        aria-label="Use light theme"
        class="relative z-10 grid size-8 cursor-pointer place-items-center rounded-full text-base-content/70 transition hover:text-base-content"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
      >
        <.icon name="hero-sun-micro" class="size-4" />
      </button>

      <button
        type="button"
        aria-label="Use dark theme"
        class="relative z-10 grid size-8 cursor-pointer place-items-center rounded-full text-base-content/70 transition hover:text-base-content"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
      >
        <.icon name="hero-moon-micro" class="size-4" />
      </button>
    </div>
    """
  end
end

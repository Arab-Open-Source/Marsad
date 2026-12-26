defmodule MarsadWeb.Components.EmptyState do
  use Phoenix.Component
  import MarsadWeb.CoreComponents

  attr :icon, :string, required: true
  attr :title, :string, required: true
  attr :description, :string, required: true
  attr :action, :map, default: nil
  attr :class, :string, default: ""
  attr :id, :string, default: nil

  def empty_state(assigns) do
    ~H"""
    <div
      id={@id}
      class={["flex flex-col items-center justify-center px-4 py-16 text-center", @class]}
    >
      <div class="mb-4 flex size-16 items-center justify-center rounded-2xl bg-base-content/[0.06] ring-1 ring-base-content/10">
        <.icon name={@icon} class="size-8 text-base-content/40" />
      </div>
      <h3 class="mb-2 text-base font-semibold tracking-tight text-base-content">{@title}</h3>
      <p class="mb-6 max-w-md text-sm text-base-content/60">{@description}</p>
      <.action_button :if={@action} action={@action} />
    </div>
    """
  end

  defp action_button(%{action: action} = assigns) when is_map(action) do
    ~H"""
    <button phx-click={@action.event} class="btn btn-primary">
      <.icon :if={@action.icon} name={@action.icon} class="w-4 h-4 mr-2" />
      {@action.label}
    </button>
    """
  end

  defp action_button(assigns), do: ~H""
end

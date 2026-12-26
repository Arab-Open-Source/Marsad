defmodule MarsadWeb.Components.StatusBadge do
  use Phoenix.Component

  attr :status, :string, required: true
  attr :size, :atom, default: :md, values: [:sm, :md, :lg]
  attr :class, :string, default: ""

  def status_badge(assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center gap-1.5 rounded-full font-medium",
      badge_size(@size),
      badge_color(@status),
      @class
    ]}>
      <span class="w-1.5 h-1.5 rounded-full bg-current"></span>
      {format_status(@status)}
    </span>
    """
  end

  defp badge_size(:sm), do: "px-2 py-0.5 text-xs"
  defp badge_size(:md), do: "px-2.5 py-1 text-xs"
  defp badge_size(:lg), do: "px-3 py-1.5 text-sm"

  # Theme-aware tones: mid-dark hues for light surfaces, bright hues in dark.
  defp badge_color("running"), do: "bg-emerald-600/10 text-emerald-700 dark:text-emerald-400"
  defp badge_color("stopped"), do: "bg-zinc-600/10 text-zinc-600 dark:text-zinc-400"
  defp badge_color("restarting"), do: "bg-amber-600/10 text-amber-700 dark:text-amber-400"
  defp badge_color("paused"), do: "bg-sky-600/10 text-sky-700 dark:text-sky-400"
  defp badge_color("exited"), do: "bg-red-600/10 text-red-700 dark:text-red-400"
  defp badge_color("dead"), do: "bg-red-600/10 text-red-700 dark:text-red-400"
  defp badge_color("active"), do: "bg-emerald-600/10 text-emerald-700 dark:text-emerald-400"
  defp badge_color("inactive"), do: "bg-zinc-600/10 text-zinc-600 dark:text-zinc-400"
  defp badge_color("failed"), do: "bg-red-600/10 text-red-700 dark:text-red-400"
  defp badge_color(_), do: "bg-zinc-600/10 text-zinc-600 dark:text-zinc-400"

  defp format_status(status) do
    status
    |> String.replace("_", " ")
    |> String.capitalize()
  end
end

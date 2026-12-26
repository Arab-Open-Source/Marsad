// DockTooltip — floating hover card for the desktop dock.
//
// The tooltip element lives OUTSIDE the dock in the desktop shell
// (#dock-tooltip), positioned `fixed` next to the hovered app button.
// It must not be a child of the glass dock: the dock is a scroll
// container (clips overflow) with backdrop-filter (creates a containing
// block for fixed descendants), so an in-dock tooltip would be clipped.
export const DockTooltip = {
  mounted() {
    this._tip = document.getElementById("dock-tooltip")
    this._title = document.getElementById("dock-tooltip-title")
    this._desc = document.getElementById("dock-tooltip-desc")
    if (!this._tip) return

    this._onOver = (event) => {
      const btn = event.target.closest("[data-tooltip-title]")
      if (!btn) {
        this._hide()
        return
      }
      this._title.textContent = btn.dataset.tooltipTitle || ""
      this._desc.textContent = btn.dataset.tooltipDesc || ""
      const rect = btn.getBoundingClientRect()
      this._tip.style.left = `${rect.right + 14}px`
      this._tip.style.top = `${rect.top + rect.height / 2}px`
      this._tip.style.transform = "translateY(-50%)"
      this._tip.style.opacity = "1"
      this._tip.style.visibility = "visible"
    }
    this._onLeave = () => this._hide()
    this._onScroll = () => this._hide()

    // Palette changes are pushed from DesktopLive (Settings picker);
    // this hook lives on the always-mounted dock, so it doubles as the
    // palette sync point for the whole page (<html data-palette>).
    this.handleEvent("set_palette", ({ palette }) => {
      if (!palette) return
      try {
        localStorage.setItem("phx:palette", palette)
      } catch (_e) {}
      document.documentElement.setAttribute("data-palette", palette)
    })

    this.el.addEventListener("mouseover", this._onOver)
    this.el.addEventListener("mouseleave", this._onLeave)
    this.el.addEventListener("scroll", this._onScroll, { passive: true })
  },

  destroyed() {
    this.el.removeEventListener("mouseover", this._onOver)
    this.el.removeEventListener("mouseleave", this._onLeave)
    this.el.removeEventListener("scroll", this._onScroll)
    this._hide()
  },

  _hide() {
    if (this._tip) {
      this._tip.style.opacity = "0"
      this._tip.style.visibility = "hidden"
    }
  }
}

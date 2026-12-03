// Foreman's admin UI. theme.js loads separately, synchronously in <head>,
// so the theme is set before first paint.
import "phoenix_html"
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as colocatedHooks} from "phoenix-colocated/foreman"
import topbar from "../vendor/topbar"

// Keeps a log pinned to its newest line while the reader is at the
// bottom; scrolling up to read stops the pinning until they come back.
const LogTail = {
  mounted() {
    this.pinned = true
    const encoder = new TextEncoder()
    const placeholder = this.el.querySelector("span")
    let bytes = placeholder ? 0 : encoder.encode(this.el.textContent).length
    const output = document.createTextNode(placeholder ? "" : this.el.textContent)
    if (!placeholder) this.el.replaceChildren(output)
    this.handleEvent("operation-log", ({cursor, text, reset}) => {
      if (cursor !== this.el.dataset.cursor) return
      if (!output.parentNode) this.el.replaceChildren(output)
      if (reset) {
        bytes = 0
        output.data = ""
      }
      output.appendData(text)
      bytes += encoder.encode(text).length
      if (bytes > 400000) {
        const encoded = encoder.encode(output.data)
        let start = encoded.length - 300000
        while ((encoded[start] & 0xc0) === 0x80) start++
        output.data = new TextDecoder().decode(encoded.subarray(start))
        bytes = encoded.length - start
      }
      this.scroll()
    })
    this.el.addEventListener("scroll", () => {
      const gap = this.el.scrollHeight - this.el.scrollTop - this.el.clientHeight
      this.pinned = gap < 24
    })
    this.scroll()
  },
  updated() {
    this.scroll()
  },
  scroll() {
    if (this.pinned) this.el.scrollTop = this.el.scrollHeight
  },
}

// Copies data-copy (or the text of the element named by data-copy-from)
// and flips the button's label for a moment.
// Delegate clicks so the same command component works in LiveViews and
// controller-rendered pages such as Connected apps.
document.addEventListener("click", async event => {
  const button = event.target.closest("button[data-copy], button[data-copy-from]")
  if (!button) return
  const source = button.dataset.copyFrom && document.getElementById(button.dataset.copyFrom)
  const text = button.dataset.copy ?? source?.innerText ?? ""
  try {
    await navigator.clipboard.writeText(text.trim())
    const label = button.querySelector("[data-copy-label]")
    if (label && label.textContent !== "Copied") {
      const before = label.textContent
      label.textContent = "Copied"
      setTimeout(() => (label.textContent = before), 1500)
    }
  } catch (_error) {
    // Clipboard access needs a secure context; the text is still selectable.
  }
})

// Native forms keep their submitter enabled so its name/value still goes
// to the server (for example Approve vs Deny). Guard the form's next submit.
window.addEventListener("submit", event => {
  const form = event.target
  if (event.defaultPrevented || form.hasAttribute("phx-submit")) return
  if (form.hasAttribute("data-submitting")) {
    event.preventDefault()
    return
  }
  const button = event.submitter
  if (!button?.matches(".request-button")) return
  form.setAttribute("data-submitting", "")
  button.classList.add("is-submitting")
  button.setAttribute("aria-disabled", "true")
})

window.addEventListener("pageshow", event => {
  if (!event.persisted) return
  document.querySelectorAll("form[data-submitting]").forEach(form => form.removeAttribute("data-submitting"))
  document.querySelectorAll("button.is-submitting").forEach(button => {
    button.classList.remove("is-submitting")
    button.removeAttribute("aria-disabled")
  })
})

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 2500,
  params: {_csrf_token: csrfToken},
  hooks: {...colocatedHooks, LogTail},
})

topbar.config({barColors: {0: "#5b50e8"}, shadowColor: "rgba(0, 0, 0, .15)"})
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

liveSocket.connect()
window.liveSocket = liveSocket

if (process.env.NODE_ENV === "development") {
  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    reloader.enableServerLogs()
  })
}

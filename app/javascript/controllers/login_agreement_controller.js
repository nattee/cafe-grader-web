import { Controller } from "@hotwired/stimulus"

// The login form's usage-agreement checkbox (main/_login_box). The form is
// `novalidate`, so the browser's own "please check this box" bubble never
// shows; a phone browser showed none at all and Login silently did nothing.
// This controller refuses the submit itself and shows the page's own message
// (.invalid-feedback under the checkbox) on every browser. With
// right.bypass_agreement on there is no checkbox and it does nothing.
export default class extends Controller {
  static targets = ["checkbox"]

  check(event) {
    if (!this.hasCheckboxTarget || this.checkboxTarget.checked) return

    // Stop here too: rails-ujs disables the submit button (data-disable-with)
    // from a document-level submit listener that ignores preventDefault, so
    // Login would stay greyed out after the box is ticked.
    event.preventDefault()
    event.stopImmediatePropagation()
    this.checkboxTarget.classList.add("is-invalid")
    this.checkboxTarget.scrollIntoView({ block: "center" })
    this.checkboxTarget.focus()
  }

  clear() {
    if (this.checkboxTarget.checked) this.checkboxTarget.classList.remove("is-invalid")
  }
}

// A form inside a Bootstrap modal whose response replaces the page area that
// holds the modal (a turbo stream). Closes the modal when the form is
// submitted, and cleans up a backdrop left behind if the modal is removed from
// the page while it was still fading out.
import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  close() {
    const modal = this.element.closest('.modal')
    const instance = modal && bootstrap.Modal.getInstance(modal)
    if (instance) instance.hide()
  }

  disconnect() {
    // the modal is gone with its card: leave no backdrop or locked scrolling
    setTimeout(() => {
      if (document.querySelector('.modal.show')) return
      document.querySelectorAll('.modal-backdrop').forEach(el => el.remove())
      document.body.classList.remove('modal-open')
      document.body.style.removeProperty('overflow')
      document.body.style.removeProperty('padding-right')
    }, 400)
  }
}

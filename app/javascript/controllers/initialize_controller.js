// this should be added to <body> and it will connect only once
// its use is to setup any client side initialization
import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  connect() {
    // This 'connect' method runs when the controller is attached to an element.
    // For this global override, you'd attach it to <body> or <html>.
    this.setupTurboConfirm();
  }

  // this setup the Turbo confirmation to use Bootstrap Modal
  setupTurboConfirm() {
    Turbo.config.forms.confirm = (dataConfirmMessage, element) => {
    //Turbo.setConfirmMethod((dataConfirmMessage, element) => {
      return new Promise((resolve) => {
        let modalTitle = 'Confirmation'; // Default title
        let modalBody = String(dataConfirmMessage); // Default body (if not an object)
        let parseError = ''; // To hold parsing errors
        // Optional "type this to confirm" (JSON confirm_text) and button label
        // (JSON confirm_label), e.g. "Finish open vivas" on a running contest.
        let confirmText = null;
        let confirmLabel = 'Confirm';

        try {
          const parsedMessage = JSON.parse(dataConfirmMessage);

          if (typeof parsedMessage === 'object' && parsedMessage !== null) {
            // read these whatever the title/body, so a malformed message that
            // asks for a typed confirmation still guards its Confirm button
            if (parsedMessage.confirm_text) confirmText = String(parsedMessage.confirm_text);
            if (parsedMessage.confirm_label) confirmLabel = String(parsedMessage.confirm_label);
            // It's an object, check for title and body
            if (parsedMessage.title && parsedMessage.body) {
              modalTitle = String(parsedMessage.title);
              modalBody = String(parsedMessage.body);
            } else {
              // Object but not in {title: ..., body: ...} format
              modalBody = `The provided object is not in the expected {title: "...", body: "..."} format.<br>
                           Content: <code>${JSON.stringify(parsedMessage, null, 2)}</code>`;
              modalTitle = 'Invalid Confirmation Format'; // Set a more informative title
            }
          }
          // If parsedMessage is not an object (e.g., a number or boolean string),
          // it falls through to use dataConfirmMessage as the body.
        } catch (e) {
          // dataConfirmMessage was not valid JSON, use it as a plain string body
          // No need to set modalBody again, as it's already `String(dataConfirmMessage)`
        }

        // 1. Create a div element for the modal
        const modalDiv = document.createElement('div');
        modalDiv.classList.add('modal', 'fade');
        modalDiv.setAttribute('tabindex', '-1');
        modalDiv.setAttribute('aria-labelledby', 'customConfirmModalLabel');
        modalDiv.setAttribute('aria-hidden', 'true');

        // 2. Populate the modal with Bootstrap's structure
        modalDiv.innerHTML = `
          <div class="modal-dialog modal-dialog-centered">
            <div class="modal-content">
              <div class="modal-header">
                <h5 class="modal-title${confirmText !== null ? ' text-danger' : ''}" id="customConfirmModalLabel">${modalTitle}</h5>
                <button type="button" class="btn-close" data-bs-dismiss="modal" aria-label="Close"></button>
              </div>
              <div class="modal-body">
                ${modalBody}
              </div>
              <div class="modal-footer">
                <button type="button" class="btn btn-secondary" data-behavior="confirm-cancel">Cancel</button>
                <button type="button" class="btn ${confirmText !== null ? 'btn-danger' : 'btn-primary'}" data-behavior="confirm-accept"></button>
              </div>
            </div>
          </div>
        `;

        // 3. Append the modal to the body
        document.body.appendChild(modalDiv);

        // 4. Initialize Bootstrap's Modal instance
        const customConfirmModal = new bootstrap.Modal(modalDiv);

        // 5. Get references to our custom buttons
        const confirmButton = modalDiv.querySelector('[data-behavior="confirm-accept"]');
        const cancelButton = modalDiv.querySelector('[data-behavior="confirm-cancel"]');
        confirmButton.textContent = confirmLabel;

        // 5b. Typed confirmation: Confirm stays disabled until the input
        // matches confirm_text (surrounding spaces ignored, case kept). The
        // input is built as a node, never through innerHTML.
        let confirmInput = null;
        if (confirmText !== null) {
          confirmInput = document.createElement('input');
          confirmInput.type = 'text';
          confirmInput.className = 'form-control font-monospace mt-2';
          // no placeholder: a grey copy of the name read as already typed on a
          // phone. And a phone keyboard must not capitalise or "correct" it.
          for (const [name, value] of [['autocomplete', 'off'], ['autocapitalize', 'off'], ['autocorrect', 'off'], ['spellcheck', 'false']]) {
            confirmInput.setAttribute(name, value);
          }
          confirmInput.setAttribute('aria-label', `Type ${confirmText} to confirm`);
          modalDiv.querySelector('.modal-body').appendChild(confirmInput);
          const typedMatches = () => confirmInput.value.trim() === confirmText;
          confirmButton.disabled = true;
          confirmInput.addEventListener('input', () => { confirmButton.disabled = !typedMatches(); });
          confirmInput.addEventListener('keydown', (event) => {
            if (event.key !== 'Enter') return;
            event.preventDefault();
            if (typedMatches()) confirmButton.click();
          });
          modalDiv.addEventListener('shown.bs.modal', () => confirmInput.focus(), { once: true });
        }

        // The typed text must reach the server (it checks it too). Turbo built
        // the request body before asking for confirmation, so a field filled
        // now would not be sent; put it into the body (or, for a GET form,
        // the URL) when Turbo is about to send it — turbo:before-fetch-request
        // fires on the form after this dialog resolves.
        const passTypedText = () => {
          if (confirmInput === null || !(element instanceof HTMLFormElement)) return;
          const typed = confirmInput.value.trim();
          element.addEventListener('turbo:before-fetch-request', (event) => {
            const body = event.detail.fetchOptions.body;
            if (body && typeof body.set === 'function') body.set('confirm_text', typed);
            else if (event.detail.url) event.detail.url.searchParams.set('confirm_text', typed);
          }, { once: true });
        };

        // 6. Every way of closing (Confirm, Cancel, the X, a tap on the
        // backdrop, Escape) goes through Bootstrap's hide, and the dialog
        // settles in ONE hidden.bs.modal listener registered up front. The
        // earlier one-shot backdrop listener was used up by any tap inside
        // the dialog (e.g. into the name box), after which a backdrop tap
        // closed it through Bootstrap alone: the hidden dialog stayed in the
        // page and the promise never settled (review of 2026-12-04).
        let result = false;
        modalDiv.addEventListener('hidden.bs.modal', () => {
          modalDiv.remove();
          resolve(result);
        }, { once: true });

        // 7. Confirm is the only path that answers yes; Cancel hides.
        // Bootstrap itself hides on the X (data-bs-dismiss), the backdrop and
        // Escape (the Modal defaults backdrop: true, keyboard: true).
        confirmButton.addEventListener('click', () => {
          passTypedText();
          result = true;
          customConfirmModal.hide();
        }, { once: true });
        cancelButton.addEventListener('click', () => customConfirmModal.hide());

        // 8. Show the modal
        customConfirmModal.show();
      });
    }
  }


}

/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/.
 *
 * This Source Code Form is "Incompatible With Secondary Licenses", as
 * defined by the Mozilla Public License, v. 2.0. */

/**
 * Helpful and Not helpful buttons on a Hackbot comment. A rating is sent as soon as it is clicked; the panel that
 * opens with it adds optional categories and text. Clicking the pressed button again takes the rating back. Each send
 * replaces the reader's earlier feedback on the comment.
 */
class HackbotFeedback {
  static placeholders = {
    helpful: 'What was helpful? (optional)',
    not_helpful: 'Add feedback (optional)',
  };

  /** @type {string | null} */
  rating = null;

  /** Whether a request is in flight. */
  busy = false;

  /**
   * @param {HTMLElement} $wrapper The `.hackbot-feedback` element of a comment.
   */
  constructor($wrapper) {
    this.$wrapper = $wrapper;
    this.commentId = Number($wrapper.dataset.commentId);
    /** @type {HTMLButtonElement[]} */
    this.$ratings = [...$wrapper.querySelectorAll('.hackbot-feedback-rating')];
    this.$status = $wrapper.querySelector('.hackbot-feedback-status');
    // Not a form: comments sit inside the bug's edit form, which must never be submitted from here.
    /** @type {HTMLElement} */
    this.$panel = $wrapper.querySelector('.hackbot-feedback-panel');
    this.$categories = this.$panel.querySelector('.hackbot-feedback-categories');
    /** @type {HTMLInputElement} */
    this.$text = this.$panel.querySelector('.hackbot-feedback-text');

    this.$ratings.forEach(($button) => {
      $button.addEventListener('click', () => this.rate($button.dataset.rating));
    });
    this.$panel.querySelector('.hackbot-feedback-submit').addEventListener('click', () => this.submit());
    this.$panel.querySelector('.hackbot-feedback-close').addEventListener('click', () => this.closePanel());
    this.$panel.addEventListener('keydown', (event) => {
      // Enter and Escape while an input method is composing confirm or cancel the conversion.
      if (event.isComposing || event.keyCode === 229) {
        return;
      }

      // Enter in any field would otherwise submit the bug's edit form.
      if (event.key === 'Enter' && event.target instanceof HTMLInputElement) {
        event.preventDefault();

        if (event.target === this.$text) {
          this.submit();
        }
      }

      if (event.key === 'Escape') {
        event.stopPropagation();
        this.closePanel();
      }
    });
  }

  /** @type {string[]} */
  get categories() {
    if (!this.$categories || this.rating !== 'not_helpful') {
      return [];
    }

    return [...this.$categories.querySelectorAll('input:checked')].map(($input) => $input.value);
  }

  /**
   * Send a rating, or take it back when the pressed button is clicked again.
   * @param {string} rating `helpful` or `not_helpful`.
   */
  async rate(rating) {
    if (this.busy) {
      return;
    }

    const next = rating === this.rating ? null : rating;
    const previous = this.rating;

    this.rating = next;

    if (!(await this.send())) {
      this.rating = previous;
      return;
    }

    this.updateButtons();

    if (next) {
      this.openPanel();
      this.setStatus('');
    } else {
      this.closePanel();
      this.$text.value = '';
      this.$categories?.querySelectorAll('input').forEach(($input) => {
        $input.checked = false;
      });
      this.setStatus('Rating removed.');
    }
  }

  async submit() {
    if (this.busy) {
      return;
    }

    if (await this.send()) {
      this.closePanel();
      this.setStatus('Thanks for your feedback.');
    }
  }

  /**
   * Send the current rating, categories and text.
   * @returns {Promise<boolean>} Whether Bugzilla accepted it.
   */
  async send() {
    this.setBusy(true);

    try {
      await Bugzilla.API.post(`hackbot/comment_feedback/${this.commentId}`, {
        rating: this.rating,
        categories: this.categories,
        text: this.rating ? this.$text.value : '',
      });

      return true;
    } catch ({ name, message }) {
      // Only an API error carries a message meant for the reader.
      this.setStatus(name === 'APIError' ? message : 'Your feedback could not be sent. Try again later.', true);

      return false;
    } finally {
      this.setBusy(false);
    }
  }

  updateButtons() {
    this.$ratings.forEach(($button) => {
      $button.setAttribute('aria-pressed', String($button.dataset.rating === this.rating));
    });
  }

  openPanel() {
    if (this.$categories) {
      this.$categories.hidden = this.rating !== 'not_helpful';
    }

    this.$text.placeholder = HackbotFeedback.placeholders[this.rating];
    this.$panel.hidden = false;
    this.$text.focus();
  }

  closePanel() {
    const hadFocus = this.$panel.contains(document.activeElement);

    this.$panel.hidden = true;

    if (hadFocus) {
      (this.$ratings.find(($button) => $button.dataset.rating === this.rating) ?? this.$ratings[0]).focus();
    }
  }

  /**
   * @param {boolean} busy Whether a request is in flight.
   */
  setBusy(busy) {
    this.busy = busy;
    this.$wrapper.setAttribute('aria-busy', String(busy));
    // Not `disabled`: a disabled button loses focus to the page, so the busy guard blocks repeats instead.
    this.$wrapper.querySelectorAll('button').forEach(($button) => {
      $button.setAttribute('aria-disabled', String(busy));
    });
  }

  /**
   * @param {string} message Text to show beside the buttons, or an empty string to clear it.
   * @param {boolean} [isError] Whether the message reports a failure.
   */
  setStatus(message, isError = false) {
    this.$status.textContent = message;
    this.$status.classList.toggle('error', isError);
  }
}

/**
 * Set up the feedback controls in `$root` that aren't set up yet.
 * @param {ParentNode} $root Element or document to search.
 */
const initHackbotFeedback = ($root) => {
  /** @type {HTMLElement[]} */
  const $wrappers = [
    ...($root instanceof Element && $root.matches('.hackbot-feedback') ? [$root] : []),
    ...$root.querySelectorAll('.hackbot-feedback'),
  ];

  $wrappers.forEach(($wrapper) => {
    if (!('hackbotFeedbackReady' in $wrapper.dataset)) {
      $wrapper.dataset.hackbotFeedbackReady = '';
      new HackbotFeedback($wrapper);
    }
  });
};

window.addEventListener('DOMContentLoaded', () => {
  initHackbotFeedback(document);

  // After a comment is posted, BugModal adds the new change sets without reloading the page and without an event to
  // hook into, so watch for them.
  new MutationObserver((records) => {
    records.forEach(({ addedNodes }) => {
      addedNodes.forEach(($node) => {
        if ($node instanceof Element) {
          initHackbotFeedback($node);
        }
      });
    });
  }).observe(document.body, { childList: true, subtree: true });
});

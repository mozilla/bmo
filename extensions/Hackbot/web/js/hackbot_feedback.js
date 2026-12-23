/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/.
 *
 * This Source Code Form is "Incompatible With Secondary Licenses", as
 * defined by the Mozilla Public License, v. 2.0. */

/**
 * Feedback controls on a Hackbot comment. Helpful and Not helpful send a rating as soon as they are clicked; it can be
 * changed but not taken back. Add feedback opens a panel for a longer answer, with or without a rating. Hackbot keeps
 * the two apart: a new rating replaces the reader's old one, while everything submitted from the panel is kept.
 */
class HackbotFeedback {
  static placeholders = {
    helpful: 'What was helpful?',
    not_helpful: 'Add feedback',
    none: 'Add feedback',
  };

  /** @type {string | null} */
  rating = null;

  /** Whether a request is in flight. */
  busy = false;

  /**
   * Rating button whose request is in flight, so that a double click on it counts once.
   * @type {string | null}
   */
  sendingRating = null;

  /**
   * Rating button clicked while a request was in flight, to be handled after it.
   * @type {string | null}
   */
  queuedRating = null;

  /** Whether the panel was submitted while a rating was in flight, to be handled after it. */
  submitQueued = false;

  /**
   * @param {HTMLElement} $wrapper The `.hackbot-feedback` element of a comment.
   */
  constructor($wrapper) {
    this.$wrapper = $wrapper;
    this.commentId = Number($wrapper.dataset.commentId);
    /** @type {HTMLButtonElement[]} */
    this.$ratings = [...$wrapper.querySelectorAll('.hackbot-feedback-rating')];
    this.$status = $wrapper.querySelector('.hackbot-feedback-status');
    /** @type {HTMLButtonElement} */
    this.$toggle = $wrapper.querySelector('.hackbot-feedback-toggle');
    // Not a form: comments sit inside the bug's edit form, which must never be submitted from here.
    /** @type {HTMLElement} */
    this.$panel = $wrapper.querySelector('.hackbot-feedback-panel');
    this.$categories = this.$panel.querySelector('.hackbot-feedback-categories');
    /** @type {HTMLInputElement} */
    this.$text = this.$panel.querySelector('.hackbot-feedback-text');

    this.$ratings.forEach(($button) => {
      $button.addEventListener('click', () => this.rate($button.dataset.rating));
    });
    this.$toggle.addEventListener('click', () => {
      if (this.$panel.hidden) {
        this.openPanel();
      } else {
        this.closePanel();
      }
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

  /**
   * Whether the panel offers categories: the agent has some, and the rating is Not helpful.
   * @type {boolean}
   */
  get offersCategories() {
    return !!this.$categories && this.rating === 'not_helpful';
  }

  /** @type {string[]} */
  get categories() {
    if (!this.offersCategories) {
      return [];
    }

    return [...this.$categories.querySelectorAll('input:checked')].map(($input) => $input.value);
  }

  /**
   * What the panel holds. The text is trimmed.
   * @type {{ categories: string[], text: string }}
   */
  get details() {
    return { categories: this.categories, text: this.$text.value.trim() };
  }

  /**
   * Whether the panel holds any text or categories.
   * @type {boolean}
   */
  get hasDetails() {
    const { categories, text } = this.details;

    return !!text || !!categories.length;
  }

  /**
   * Send a rating, unless it is the current one.
   * @param {string} rating `helpful` or `not_helpful`.
   */
  async rate(rating) {
    if (this.busy) {
      this.queuedRating = rating === this.sendingRating ? null : rating;
      return;
    }

    if (rating !== this.rating) {
      this.sendingRating = rating;

      const sent = await this.send('rating', { rating });

      this.sendingRating = null;

      if (!sent) {
        this.queuedRating = null;
        this.submitQueued = false;
        return;
      }

      this.rating = rating;
      this.updateControls();
      this.setStatus(
        !this.$panel.hidden && this.hasDetails
          ? 'Rating sent. Press Submit to send your details.'
          : 'Thanks for your feedback.',
      );
    }

    await this.handleQueued();
  }

  /**
   * Send the details in the panel.
   */
  async submit() {
    if (this.busy) {
      this.submitQueued = true;
      return;
    }

    if (!this.hasDetails) {
      this.setStatus(
        this.offersCategories ? 'Choose an item or enter your feedback first.' : 'Enter your feedback first.',
        true,
      );
      this.$text.focus();
      return;
    }

    const { details } = this;
    const sent = await this.send('comment', details);

    // Pressing Submit again meanwhile needs no second request; changes made since are handled below.
    this.submitQueued = false;

    if (!sent) {
      this.queuedRating = null;
      return;
    }

    // The fields stay editable during the request, so don't throw away changes that weren't part of it.
    if (JSON.stringify(this.details) !== JSON.stringify(details)) {
      this.setStatus('Sent, but without your latest changes. Submit again to send them too.');
    } else {
      this.clearDetails();
      this.closePanel();
      this.setStatus('Thanks for your feedback.');
    }

    await this.handleQueued();
  }

  /**
   * Handle what was clicked while a request was in flight: the rating first, then the panel, which goes with it.
   */
  async handleQueued() {
    const { queuedRating } = this;

    if (queuedRating) {
      this.queuedRating = null;
      await this.rate(queuedRating);
    } else if (this.submitQueued) {
      this.submitQueued = false;
      await this.submit();
    }
  }

  /**
   * Send feedback.
   * @param {'rating' | 'comment'} type Type of feedback.
   * @param {object} feedback Feedback to send.
   * @returns {Promise<boolean>} Whether Bugzilla accepted it.
   */
  async send(type, feedback) {
    this.setBusy(true);

    try {
      await Bugzilla.API.post(`hackbot/comment_feedback/${this.commentId}/${type}`, feedback);

      return true;
    } catch ({ name, message }) {
      // Only an API error carries a message meant for the reader.
      this.setStatus(name === 'APIError' ? message : 'Your feedback could not be sent. Try again later.', true);

      return false;
    } finally {
      this.setBusy(false);
    }
  }

  /**
   * Match the buttons and the panel, which may be open, to the current rating.
   */
  updateControls() {
    this.$ratings.forEach(($button) => {
      $button.setAttribute('aria-pressed', String($button.dataset.rating === this.rating));
    });

    if (this.$categories) {
      this.$categories.hidden = !this.offersCategories;
    }

    // With categories to choose from, the text can be left out.
    this.$text.placeholder =
      HackbotFeedback.placeholders[this.rating ?? 'none'] + (this.offersCategories ? ' (optional)' : '');
  }

  /**
   * Empty the panel once its details are sent, so that they aren't sent a second time.
   */
  clearDetails() {
    this.$text.value = '';
    this.$categories?.querySelectorAll('input').forEach(($input) => {
      $input.checked = false;
    });
  }

  openPanel() {
    this.updateControls();
    this.setStatus('');
    this.$panel.hidden = false;
    this.$toggle.setAttribute('aria-expanded', 'true');
    this.$text.focus();
  }

  closePanel() {
    const hadFocus = this.$panel.contains(document.activeElement);

    this.$panel.hidden = true;
    this.setStatus('');
    this.$toggle.setAttribute('aria-expanded', 'false');

    if (hadFocus) {
      this.$toggle.focus();
    }
  }

  /**
   * @param {boolean} busy Whether a request is in flight.
   */
  setBusy(busy) {
    this.busy = busy;
    // The buttons stay enabled: a disabled one loses focus to the page, and clicks meanwhile are queued.
    this.$wrapper.setAttribute('aria-busy', String(busy));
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

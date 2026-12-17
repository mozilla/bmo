/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/.
 *
 * This Source Code Form is "Incompatible With Secondary Licenses", as
 * defined by the Mozilla Public License, v. 2.0. */

/**
 * Feedback controls on a Hackbot comment. Helpful and Not helpful send a rating as soon as they are clicked, and
 * clicking the pressed one again takes it back. Add feedback opens a panel for a longer answer, with or without a
 * rating. Each send replaces the reader's earlier feedback on the comment, so it carries both parts.
 */
class HackbotFeedback {
  static placeholders = {
    helpful: 'What was helpful?',
    not_helpful: 'Add feedback',
    none: 'Add feedback',
  };

  /** @type {string | null} */
  rating = null;

  /**
   * Details submitted from the panel, sent again with a later rating. What is typed but not submitted stays out of it.
   * @type {{ categories: string[], text: string }}
   */
  submitted = { categories: [], text: '' };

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
   * Whether the panel holds text or categories that differ from what was last submitted.
   * @type {boolean}
   */
  get hasUnsentDetails() {
    return (
      this.$text.value.trim() !== this.submitted.text ||
      (this.offersCategories && this.categories.join() !== this.submitted.categories.join())
    );
  }

  /**
   * Send a rating, or take it back when the pressed button is clicked again.
   * @param {string} rating `helpful` or `not_helpful`.
   */
  async rate(rating) {
    if (this.busy) {
      this.queuedRating = rating === this.sendingRating ? null : rating;
      return;
    }

    const next = rating === this.rating ? null : rating;
    const { categories, text } = this.submitted;

    this.sendingRating = rating;

    const sent = await this.send({ rating: next, categories: next === 'not_helpful' ? categories : [], text });

    this.sendingRating = null;

    if (!sent) {
      this.queuedRating = null;
      this.submitQueued = false;
      return;
    }

    this.rating = next;
    this.updateControls();

    if (this.queuedRating || this.submitQueued) {
      await this.handleQueued();
    } else if (!this.$panel.hidden && this.hasUnsentDetails) {
      this.setStatus(`${next ? 'Rating sent.' : 'Rating removed.'} Press Submit to send your details.`);
    } else {
      this.setStatus(next ? 'Thanks for your feedback.' : 'Rating removed.');
    }
  }

  /**
   * Send the details in the panel along with the current rating.
   */
  async submit() {
    if (this.busy) {
      this.submitQueued = true;
      return;
    }

    const { rating, categories } = this;
    const text = this.$text.value.trim();

    // Emptying the panel takes back details submitted earlier; otherwise there is nothing to send.
    if (!text && !categories.length && !this.hasUnsentDetails) {
      this.setStatus(
        this.offersCategories ? 'Choose an item or enter your feedback first.' : 'Enter your feedback first.',
        true,
      );
      this.$text.focus();
      return;
    }

    const sent = await this.send({ rating, categories, text });

    // Pressing Submit again meanwhile needs no second request; changes made since are handled below.
    this.submitQueued = false;

    if (!sent) {
      this.queuedRating = null;
    } else {
      // Categories are only offered, and only sent, with Not helpful. Otherwise keep those submitted before.
      this.submitted = { categories: rating === 'not_helpful' ? categories : this.submitted.categories, text };

      // The fields stay editable during the request, so don't hide changes that weren't part of it.
      if (this.hasUnsentDetails) {
        this.setStatus('Sent, but without your latest changes. Submit again to include them.');
      } else {
        this.closePanel();
        this.setStatus(text || categories.length ? 'Thanks for your feedback.' : 'Details removed.');
      }

      await this.handleQueued();
    }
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
   * Send feedback, replacing what was sent before.
   * @param {{ rating: string | null, categories: string[], text: string }} feedback Feedback to send.
   * @returns {Promise<boolean>} Whether Bugzilla accepted it.
   */
  async send(feedback) {
    this.setBusy(true);

    try {
      await Bugzilla.API.post(`hackbot/comment_feedback/${this.commentId}`, feedback);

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

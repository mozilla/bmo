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

  /**
   * Rating Hackbot has, as far as this page knows.
   * @type {string | null}
   */
  rating = null;

  /**
   * Rating clicked last, which differs from `rating` until it's sent.
   * @type {string | null}
   */
  wantedRating = null;

  /** Whether a rating is being sent. */
  isRating = false;

  /** Whether the details in the panel are being sent. */
  isSubmitting = false;

  /**
   * Type of feedback whose error is shown, so that the other type's success doesn't hide it.
   * @type {'rating' | 'comment' | null}
   */
  failedType = null;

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

    return this.checkedCategories;
  }

  /**
   * Categories ticked, whether or not they are offered at the moment.
   * @type {string[]}
   */
  get checkedCategories() {
    return [...(this.$categories?.querySelectorAll('input:checked') ?? [])].map(($input) => $input.value);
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
   * Send a rating. While one is being sent, only the last one clicked is sent after it.
   * @param {string} rating `helpful` or `not_helpful`.
   */
  async rate(rating) {
    this.wantedRating = rating;

    if (this.isRating) {
      return;
    }

    this.isRating = true;

    while (this.wantedRating !== this.rating) {
      const sending = this.wantedRating;

      if (await this.send('rating', { rating: sending })) {
        this.rating = sending;
        this.updateControls();
        this.reportSuccess(
          'rating',
          !this.$panel.hidden && this.hasDetails && !this.isSubmitting
            ? 'Rating sent. Press Submit to send your details.'
            : 'Thanks for your feedback.',
        );
      } else {
        this.wantedRating = this.rating;
      }
    }

    this.isRating = false;
  }

  /**
   * Send the details in the panel.
   */
  async submit() {
    if (this.isSubmitting) {
      return;
    }

    if (!this.hasDetails) {
      // This replaces any error on screen, which then no longer needs to be kept.
      this.failedType = null;
      this.setStatus(
        this.offersCategories ? 'Choose an item or enter your feedback first.' : 'Enter your feedback first.',
        true,
      );
      this.$text.focus();
      return;
    }

    const getFields = () => JSON.stringify([this.$text.value.trim(), this.checkedCategories]);
    const fields = getFields();

    this.isSubmitting = true;

    const sent = await this.send('comment', this.details);

    this.isSubmitting = false;

    if (!sent) {
      return;
    }

    // The fields stay editable during the request, so don't throw away changes that weren't part of it.
    if (getFields() !== fields) {
      this.reportSuccess('comment', 'Sent, but without your latest changes. Submit again to send them too.');
      return;
    }

    this.clearDetails();
    this.hidePanel();
    this.reportSuccess('comment', 'Thanks for your feedback.');
  }

  /**
   * Send feedback, and show an error if that fails.
   * @param {'rating' | 'comment'} type Type of feedback.
   * @param {object} feedback Feedback to send.
   * @returns {Promise<boolean>} Whether Bugzilla accepted it.
   */
  async send(type, feedback) {
    // The buttons stay enabled: a disabled one would lose focus to the page.
    this.$wrapper.setAttribute('aria-busy', 'true');

    if (this.failedType === type) {
      this.failedType = null;
    }

    try {
      await Bugzilla.API.post(`hackbot/comment_feedback/${this.commentId}/${type}`, feedback);

      return true;
    } catch ({ name, message }) {
      // Only an API error carries a message meant for the reader. The other type may well have been sent.
      const fallback = `Your ${type === 'rating' ? 'rating' : 'details'} could not be sent. Try again later.`;

      this.setStatus(name === 'APIError' ? message : fallback, true);
      this.failedType = type;

      return false;
    } finally {
      const isOtherBusy = type === 'rating' ? this.isSubmitting : this.isRating;

      this.$wrapper.setAttribute('aria-busy', String(isOtherBusy));
    }
  }

  /**
   * Show that feedback was sent, unless an error about the other type is showing.
   * @param {'rating' | 'comment'} type Type of feedback.
   * @param {string} message Message to show.
   */
  reportSuccess(type, message) {
    if (!this.failedType || this.failedType === type) {
      this.setStatus(message);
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
    this.clearStatus();
    this.$panel.hidden = false;
    this.$toggle.setAttribute('aria-expanded', 'true');
    this.$text.focus();
  }

  /**
   * Close the panel at the reader's request. Messages about it go too.
   */
  closePanel() {
    this.hidePanel();
    this.clearStatus();
  }

  hidePanel() {
    const hadFocus = this.$panel.contains(document.activeElement);

    this.$panel.hidden = true;
    this.$toggle.setAttribute('aria-expanded', 'false');

    if (hadFocus) {
      this.$toggle.focus();
    }
  }

  clearStatus() {
    this.failedType = null;
    this.setStatus('');
  }

  /**
   * @param {string} message Text to show beside the buttons.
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

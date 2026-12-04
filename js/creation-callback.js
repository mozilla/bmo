/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/.
 *
 * This Source Code Form is "Incompatible With Secondary Licenses", as
 * defined by the Mozilla Public License, v. 2.0. */

/**
 * Carry enter_bug.cgi's `creation_callback` to post_bug.cgi from every bug
 * entry form on the page, whichever format rendered it, and show the user where
 * their browser will be redirected. The callback and the notice come from
 * template/en/default/bug/create/creation-callback.html.tmpl.
 */
window.addEventListener('DOMContentLoaded', () => {
  const callback = document.querySelector('meta[name="creation-callback"]')?.content;
  const notice = document.querySelector('#creation-callback-notice');

  if (!callback || !notice) {
    return;
  }

  for (const form of document.querySelectorAll('form[action$="post_bug.cgi"]')) {
    if (form.elements.namedItem('creation_callback')) {
      continue;
    }

    const input = document.createElement('input');

    input.type = 'hidden';
    input.name = 'creation_callback';
    input.value = callback;

    // Put the notice next to the submit button, where the user will see it
    // before submitting, or at the end of a form without one.
    const submit = [...form.querySelectorAll('[type="submit"], button:not([type])')].pop();

    if (submit) {
      submit.before(input, notice.content.cloneNode(true));
    } else {
      form.append(input, notice.content.cloneNode(true));
    }
  }
});

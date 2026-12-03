/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this file,
 * You can obtain one at http://mozilla.org/MPL/2.0/.
 *
 * This Source Code Form is "Incompatible With Secondary Licenses", as
 * defined by the Mozilla Public License, v. 2.0. */

// Copy the selected application's product, component and security group into the
// hidden fields that get submitted. These values are rendered onto each <option>
// by the template from the product's server-side default_security_group
function updateScope() {
  var select = document.getElementById('scope');
  if (!select) return;
  var option = select.options[select.selectedIndex];
  if (!option) return;
  document.getElementById('product').value   = option.dataset.product;
  document.getElementById('component').value = option.dataset.component;
  document.getElementById('groups').value    = option.dataset.group;
}

// An attachment with an empty description is rejected by the server, which fails
// silently (the bug is still created, but the file is dropped). If a file has been
// chosen without a description, default it to the file's name so the upload succeeds.
function ensureAttachmentDescription() {
  var file = document.getElementById('data');
  var desc = document.getElementById('description');
  if (!file || !desc) return;
  if (file.files && file.files.length > 0 && desc.value.trim() === '') {
    desc.value = file.files[0].name || 'Attachment';
  }
}

function validateAndSubmit() {
  var alert_text = '';
  if (!isFilledOut('short_desc')) alert_text += 'Please enter a value for title.\n';
  var description_el = document.getElementById('comment');
  if (!isFilledOut('comment')) {
    alert_text += 'Please enter a value for description.\n';
  }
  else if (description_el.value == description_el.defaultValue) {
    alert_text += 'Please replace the bug template with details about the issue.\n';
  }
  if (alert_text != '') {
    alert(alert_text);
    return false;
  }
  return true;
}

// Wire up event handlers here rather than via inline attributes so the page is
// compatible with a Content-Security-Policy that disallows inline scripts.
document.addEventListener('DOMContentLoaded', function () {
  var scope = document.getElementById('scope');
  if (scope) {
    scope.addEventListener('change', updateScope);
    updateScope();
  }

  var form = document.getElementById('web_bounty_form');
  if (form) {
    form.addEventListener('submit', function (event) {
      ensureAttachmentDescription();
      if (!validateAndSubmit()) {
        event.preventDefault();
      }
    });
  }
});

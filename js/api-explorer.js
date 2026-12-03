/*
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */

/**
 * Mount Swagger UI on the REST API Explorer page (/docs/en/api-explorer),
 * loading the OpenAPI document from the container's data-spec-url.
 */
window.addEventListener('DOMContentLoaded', () => {
  'use strict';

  const container = document.getElementById('api-explorer');

  if (!container || typeof window.SwaggerUIBundle !== 'function') {
    return;
  }

  // Swagger UI's dark theme applies under html.dark-mode. Follow the OS
  // colour scheme, as the rest of BMO does, including changes while the page
  // is open.
  const darkScheme = window.matchMedia('(prefers-color-scheme: dark)');
  const applyColorScheme = () => {
    document.documentElement.classList.toggle('dark-mode', darkScheme.matches);
  };

  applyColorScheme();
  darkScheme.addEventListener('change', applyColorScheme);

  window.SwaggerUIBundle({
    url: container.dataset.specUrl,
    domNode: container,
    deepLinking: true,
    presets: [window.SwaggerUIBundle.presets.apis],
    layout: 'BaseLayout',
    // The forms are opt-in per operation, and an API key entered under
    // Authorize lasts only as long as the page rather than being saved in
    // localStorage.
    tryItOutEnabled: false,
    persistAuthorization: false,
    // Don't send the spec URL to the public validator at swagger.io.
    validatorUrl: null,
  });
});

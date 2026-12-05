document.addEventListener('DOMContentLoaded', function () {
  // Bot trap: sign-up forms only pass if a browser ran this script.
  document.querySelectorAll('form[data-nonce]').forEach(function (form) {
    form.addEventListener('submit', function () {
      var field = form.querySelector('input[name="js_check"]');
      if (field) field.value = form.dataset.nonce.split('').reverse().join('');
    });
  });

  // Ask before destructive actions.
  document.querySelectorAll('form[data-confirm]').forEach(function (form) {
    form.addEventListener('submit', function (event) {
      if (!window.confirm(form.dataset.confirm)) event.preventDefault();
    });
  });

  // Copy-to-clipboard buttons.
  document.querySelectorAll('[data-copy]').forEach(function (button) {
    button.addEventListener('click', function () {
      var input = document.getElementById(button.dataset.copy);
      var label = button.textContent;
      function done() {
        button.textContent = 'Copied!';
        setTimeout(function () { button.textContent = label; }, 1800);
      }
      function fallback() {
        input.select();
        try { document.execCommand('copy'); done(); } catch (e) { /* leave text selected */ }
      }
      if (navigator.clipboard && window.isSecureContext) {
        navigator.clipboard.writeText(input.value).then(done, fallback);
      } else {
        fallback();
      }
    });
  });

  // Table filter on the admin page.
  document.querySelectorAll('input[data-filter]').forEach(function (input) {
    var table = document.getElementById(input.dataset.filter);
    input.addEventListener('input', function () {
      var term = input.value.trim().toLowerCase();
      table.querySelectorAll('tbody tr').forEach(function (row) {
        row.hidden = term !== '' && row.textContent.toLowerCase().indexOf(term) === -1;
      });
    });
  });
});

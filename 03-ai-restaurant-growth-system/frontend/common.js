// Shared helpers for all pages. No framework, no build step.
(function () {
  const cfg = window.RG_CONFIG;

  /** Calls an n8n webhook. Always resolves to the JSON body plus `http` (the HTTP status). */
  async function api(path, body, { method = 'POST', headers = {} } = {}) {
    try {
      const res = await fetch(`${cfg.API_BASE}/${path}`, {
        method,
        headers: method === 'GET' ? headers : { 'content-type': 'application/json', ...headers },
        body: method === 'GET' ? undefined : JSON.stringify(body || {}),
      });
      let json = {};
      try { json = await res.json(); } catch { /* empty or non-JSON body */ }
      return { ...json, http: res.status };
    } catch (e) {
      return { ok: false, http: 0, error: 'network', message: 'Cannot reach the server. Please ask a member of staff.' };
    }
  }

  const store = {
    get(k) { try { return localStorage.getItem(k); } catch { return null; } },
    set(k, v) { try { localStorage.setItem(k, v); } catch { /* private mode */ } },
    del(k) { try { localStorage.removeItem(k); } catch { /* ignore */ } },
  };

  const uuid = () => (crypto.randomUUID ? crypto.randomUUID()
    : 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, (c) => {
      const r = (Math.random() * 16) | 0; return (c === 'x' ? r : (r & 0x3) | 0x8).toString(16);
    }));

  const euros = (cents) => `€${(cents / 100).toFixed(2)}`;
  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const $ = (sel, root = document) => root.querySelector(sel);
  const $$ = (sel, root = document) => [...root.querySelectorAll(sel)];
  const params = new URLSearchParams(location.search);

  function toast(msg, kind = 'info') {
    let el = $('#toast');
    if (!el) { el = document.createElement('div'); el.id = 'toast'; el.setAttribute('role', 'status'); document.body.append(el); }
    el.textContent = msg; el.className = `toast show ${kind}`;
    clearTimeout(el._t); el._t = setTimeout(() => el.classList.remove('show'), 3500);
  }

  const ALLERGEN_LABELS = {
    gluten: 'Gluten', crustaceans: 'Crustaceans', eggs: 'Eggs', fish: 'Fish', peanuts: 'Peanuts', soybeans: 'Soy',
    milk: 'Milk', nuts: 'Tree nuts', celery: 'Celery', mustard: 'Mustard', sesame: 'Sesame', sulphites: 'Sulphites',
    lupin: 'Lupin', molluscs: 'Molluscs',
  };
  function allergenHtml(d) {
    if (!d.allergen_info_verified) return '<p class="allergen warn">Allergen info not verified: please ask staff.</p>';
    const c = (d.allergens_contains || []).map((a) => ALLERGEN_LABELS[a] || a);
    const m = (d.allergens_may_contain || []).map((a) => ALLERGEN_LABELS[a] || a);
    return `<p class="allergen">${c.length ? `Contains: ${esc(c.join(', '))}` : 'No listed allergens'}${m.length ? ` · May contain: ${esc(m.join(', '))}` : ''}</p>`;
  }

  window.RG = { cfg, api, store, uuid, euros, esc, $, $$, params, toast, allergenHtml };
})();

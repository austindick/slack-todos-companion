// Slack To-dos companion — runs inside app.slack.com and trims the client down to the To-dos view.
//
// Strategy: open the To-dos tab, find its view by the "To-dos" heading, then "isolate" that view:
// pin it to the full window and hide every sibling on the path up to the app root. Slack's own
// popovers, menus and dialogs live in body-level portal layers, which are left alone, so every
// To-dos control keeps working. Nothing here depends on Slack's CSS class names.
(() => {
  'use strict';
  if (window.top !== window || window.__companion) return;

  const cfg = Object.assign({ trim: true, dev: false, css: '' }, window.__companionConfig || {});
  const LS_PATH = 'slackTodosCompanion.todosPath';
  const SEARCH_TIMEOUT_MS = 12000;
  const MAX_RAIL_CLICKS = 3;
  const TODOS_LABEL = /^to[\s-]?dos?\b/i;           // "To-dos", "To-dos, 3 items", "Todos"
  const TODOS_EXACT = /^to[\s-]?dos$/i;              // the view heading
  const CONVERSATION_PATH = /^\/client\/[TE][A-Z0-9]{6,}\/[CDG][A-Z0-9]{6,}/;
  const SKIP_TAGS = new Set(['SCRIPT', 'STYLE', 'LINK', 'META', 'TEMPLATE', 'NOSCRIPT']);

  const state = {
    trim: !!cfg.trim,
    status: 'starting',
    detail: '',
    rail: null,
    container: null,
    todosPath: safeGet(LS_PATH),
    lastPath: location.pathname,
    startedAt: Date.now(),
    railClicks: 0,
    railClickedAt: 0,
    lastIsolatedAt: 0,
    lastTodosCheckAt: 0,
    missingChecks: 0,      // consecutive checks where the To-dos heading wasn't visible
    lostSince: 0,          // when the heading first went missing (0 = not lost)
    reportedTeams: null,
    teamsTriedAt: 0,
    lastSearchAt: 0,
    suppressRouteUntil: 0,
    lastBg: null,
    banner: null,
    bannerDismissed: false,
    lastError: null,
  };

  // ---------------------------------------------------------------- utilities

  function safeGet(k) { try { return localStorage.getItem(k); } catch (e) { return null; } }
  function safeSet(k, v) { try { localStorage.setItem(k, v); } catch (e) { /* ignore */ } }
  function post(msg) { try { window.webkit.messageHandlers.companion.postMessage(msg); } catch (e) { /* ignore */ } }
  function log() { if (cfg.dev) post({ type: 'log', message: Array.from(arguments).map(String).join(' ') }); }
  function rect(el) { return el.getBoundingClientRect(); }
  // cfg.test is only set by Tests/mock/slack-mock.html.
  function isClient() { return cfg.test || (location.hostname === 'app.slack.com' && location.pathname.startsWith('/client')); }
  function describe(el) {
    if (!el) return null;
    const r = rect(el);
    const cls = typeof el.className === 'string' ? el.className.trim().split(/\s+/).slice(0, 4).join('.') : '';
    return {
      tag: el.tagName.toLowerCase(), cls, qa: el.getAttribute('data-qa'), role: el.getAttribute('role'),
      label: (el.getAttribute('aria-label') || '').slice(0, 48),
      rect: [Math.round(r.left), Math.round(r.top), Math.round(r.width), Math.round(r.height)],
      connected: el.isConnected,
    };
  }

  function setStatus(status, detail) {
    if (state.status === status && state.detail === (detail || '')) return;
    state.status = status;
    state.detail = detail || '';
    post({ type: 'status', status, detail: state.detail });
  }

  function ensureStyle() {
    // Slack desktop's card corner radius (see companion.css).
    const radius = typeof cfg.cornerRadius === 'number' ? cfg.cornerRadius + 'px' : '';
    if (radius && document.documentElement.style.getPropertyValue('--stc-corner-radius') !== radius) {
      document.documentElement.style.setProperty('--stc-corner-radius', radius);
    }
    if (!cfg.css || document.getElementById('stc-style')) return;
    const s = document.createElement('style');
    s.id = 'stc-style';
    s.textContent = cfg.css;
    (document.head || document.documentElement).appendChild(s);
  }

  // ---------------------------------------------------------------- finding things

  /** The To-dos button in Slack's left tab rail. Cached, because it is hidden once trimmed. */
  function findRailButton() {
    if (state.rail && state.rail.isConnected) return state.rail;
    const candidates = document.querySelectorAll(
      '[data-qa*="todo" i], button[aria-label], a[aria-label], [role="tab"], [role="button"][aria-label]');
    for (const el of candidates) {
      const btn = el.closest('button, a, [role="tab"], [role="button"]') || el;
      const label = (btn.getAttribute('aria-label') || btn.textContent || '').trim();
      const qa = btn.getAttribute('data-qa') || '';
      if (!TODOS_LABEL.test(label) && !/todo/i.test(qa)) continue;
      const r = rect(btn);
      // The rail is the narrow strip on the far left.
      if (r.width === 0 || r.width > 160 || r.left > 160) continue;
      state.rail = btn;
      log('rail button', JSON.stringify(describe(btn)));
      return btn;
    }
    return null;
  }

  /** The "To-dos" view heading (largest visible "To-dos" text near the top, outside the rail). */
  function findHeading(scope) {
    const root = scope || document.body;
    if (!root) return null;
    // Fast path: Slack's view-header title (seen in the 2026 client). Falls through if renamed.
    let sawTitle = false;
    for (const el of root.querySelectorAll('.p-ia__view_header__title')) {
      const r = rect(el);
      if (r.width === 0 || r.height === 0) continue;
      sawTitle = true;
      if (TODOS_EXACT.test((el.textContent || '').trim())) return el;
    }
    // Slack's view titles are there and none says To-dos: skip the walk over every text node.
    if (sawTitle) return null;
    const railRight = state.rail && state.rail.isConnected && !state.container ? rect(state.rail).right : 0;
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
      acceptNode: (n) => (n.nodeValue.length < 40 && TODOS_EXACT.test(n.nodeValue.trim()))
        ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP,
    });
    let best = null;
    for (let n = walker.nextNode(); n; n = walker.nextNode()) {
      const el = n.parentElement;
      if (!el) continue;
      if (state.rail && state.rail.contains(el)) continue;
      if (el.closest('[role="tablist"], [role="tooltip"], [role="menu"], [role="dialog"], [role="treeitem"], [role="option"], a')) continue;
      const r = rect(el);
      if (r.width === 0 || r.height === 0 || r.top > 260 || r.left < railRight) continue;
      const fs = parseFloat(getComputedStyle(el).fontSize) || 0;
      if (fs < 14) continue;
      if (!best || fs > best.fs) best = { el, fs };
    }
    return best ? best.el : null;
  }

  /**
   * Climb from the heading to the view's column: stop when the parent also holds another tall
   * column side by side (e.g. a message pane), or holds the tab rail.
   */
  function containerFrom(heading) {
    const vh = window.innerHeight;
    let el = heading;
    for (let guard = 0; el.parentElement && el.parentElement !== document.body && guard < 60; guard++) {
      const parent = el.parentElement;
      if (state.rail && parent.contains(state.rail)) break;
      const er = rect(el);
      let split = false;
      if (er.height >= vh * 0.4) {
        for (const sib of parent.children) {
          if (sib === el || SKIP_TAGS.has(sib.tagName)) continue;
          const sr = rect(sib);
          if (sr.width < 120 || sr.height < vh * 0.4) continue;
          if (sr.left >= er.right - 4 || sr.right <= er.left + 4) { split = true; break; }
        }
      }
      if (split) break;
      el = parent;
    }
    return el;
  }

  // ---------------------------------------------------------------- trimming

  function applyTrim(container) {
    clearTrim();
    state.container = container;
    container.setAttribute('data-stc', 'target');
    let el = container;
    // Stop below <body>: body-level siblings are Slack's portal layers (menus, dialogs, toasts).
    while (el.parentElement && el.parentElement !== document.body) {
      const parent = el.parentElement;
      parent.setAttribute('data-stc', 'path');
      for (const sib of parent.children) {
        if (sib !== el && !SKIP_TAGS.has(sib.tagName)) sib.setAttribute('data-stc', 'hidden');
      }
      el = parent;
    }
    document.documentElement.classList.add('stc-trim');
    state.lastIsolatedAt = Date.now();
  }

  function clearTrim() {
    document.documentElement.classList.remove('stc-trim');
    document.querySelectorAll('[data-stc]').forEach((e) => e.removeAttribute('data-stc'));
    state.container = null;
  }

  /** True when the isolation markers are all still in place (React can add new siblings). */
  function trimIntact() {
    const c = state.container;
    if (!c || !c.isConnected || c.getAttribute('data-stc') !== 'target') return false;
    if (!document.documentElement.classList.contains('stc-trim')) return false;
    let el = c;
    while (el.parentElement && el.parentElement !== document.body) {
      const parent = el.parentElement;
      if (parent.getAttribute('data-stc') !== 'path') return false;
      for (const sib of parent.children) {
        if (sib !== el && !SKIP_TAGS.has(sib.tagName) && sib.getAttribute('data-stc') !== 'hidden') return false;
      }
      el = parent;
    }
    return true;
  }

  function containerStillTodos() {
    return !!(state.container && state.container.isConnected && findHeading(state.container));
  }

  /** True while the address is still the To-dos route (Slack may show a panel over the list there). */
  function onTodosRoute() {
    const p = location.pathname;
    return !!state.todosPath && (p === state.todosPath || p.startsWith(state.todosPath + '/'));
  }

  /** A dialog, menu or picker is open; the heading may be covered or inert, which isn't "leaving". */
  function overlayOpen() {
    for (const el of document.querySelectorAll('[role="dialog"], [aria-modal="true"], [role="menu"], [role="listbox"]')) {
      const r = rect(el);
      if (r.width > 0 && r.height > 0) return true;
    }
    return false;
  }

  /**
   * Tell Swift, for deep links: which workspace (T…) belongs to each Enterprise Grid org (E…) in
   * client URLs ('' when an org has several), and which team each workspace web address belongs
   * to (so a message link from another workspace opens there). Only IDs and domains are read.
   */
  function reportTeams() {
    if (state.reportedTeams || Date.now() - state.teamsTriedAt < 10000) return;
    state.teamsTriedAt = Date.now();
    let teams;
    try { teams = Object.values(JSON.parse(localStorage.getItem('localConfig_v2') || '{}').teams || {}); } catch (e) { return; }
    const orgs = {}, hosts = {};
    const slackHost = (h) => typeof h === 'string' && /^[a-z0-9-]+(\.enterprise)?\.slack\.com$/.test(h) && h !== 'app.slack.com';
    for (const t of teams) {
      if (!t || typeof t.id !== 'string') continue;
      if (typeof t.enterprise_id === 'string' && t.enterprise_id) (orgs[t.enterprise_id] = orgs[t.enterprise_id] || []).push(t.id);
      let host = typeof t.domain === 'string' && t.domain ? t.domain.toLowerCase() + '.slack.com' : '';
      if (!slackHost(host)) { try { host = new URL(t.url).hostname.toLowerCase(); } catch (e) { host = ''; } }
      if (slackHost(host)) hosts[host] = t.id;
      if (t.enterprise_id && typeof t.enterprise_domain === 'string' && t.enterprise_domain) {
        const org = t.enterprise_domain.toLowerCase() + '.enterprise.slack.com';
        if (slackHost(org)) hosts[org] = t.enterprise_id;
      }
    }
    if (!teams.length) return;   // not loaded yet; try again shortly
    const pairs = Object.entries(orgs).map(([e, ids]) => [e, ids.length === 1 ? ids[0] : '']);
    state.reportedTeams = pairs;
    post({ type: 'workspaceTeams', pairs, hosts: Object.entries(hosts) });
  }

  function learnPath() {
    const p = location.pathname;
    if (!p.startsWith('/client/') || CONVERSATION_PATH.test(p)) return;
    if (p !== state.todosPath) {
      state.todosPath = p;
      safeSet(LS_PATH, p);
      post({ type: 'todosPath', path: p });
    }
  }

  function clickRail(reason) {
    const rail = findRailButton();
    if (!rail || state.railClicks >= MAX_RAIL_CLICKS || Date.now() - state.railClickedAt < 2500) return false;
    state.railClicks++;
    state.railClickedAt = Date.now();
    state.suppressRouteUntil = Date.now() + 1500;
    log('clicking To-dos rail button:', reason);
    rail.click();
    return true;
  }

  // ---------------------------------------------------------------- fallback banner

  function showBanner() {
    if (state.banner || state.bannerDismissed || !document.body) return;
    const b = document.createElement('div');
    b.id = 'stc-banner';
    b.setAttribute('role', 'status');
    const text = document.createElement('span');
    text.textContent = 'Couldn’t isolate To-dos — showing full Slack. Open To-dos and the companion will lock onto it.';
    const close = document.createElement('button');
    close.type = 'button';
    close.setAttribute('aria-label', 'Dismiss');
    close.textContent = '×';
    close.addEventListener('click', () => { state.bannerDismissed = true; hideBanner(); });
    b.append(text, close);
    document.body.appendChild(b);
    state.banner = b;
  }

  function hideBanner() {
    if (state.banner) state.banner.remove();
    state.banner = null;
  }

  // ---------------------------------------------------------------- main loop

  function tick() {
    try {
      ensureStyle();
      reportBackground();
      if (location.pathname.startsWith('/ssb/redirect')) return followSsbRedirect();
      if (!isClient()) { hideBanner(); return setStatus('signin', location.hostname); }
      if (!state.trim) { hideBanner(); if (state.container) clearTrim(); return setStatus('untrimmed'); }

      reportTeams();

      if (state.container && !state.container.isConnected) {
        // Slack replaced the view: drop the old markers (they'd hide the new view) and look again,
        // with a fresh search window before falling back.
        log('isolated view was replaced; searching again');
        clearTrim();
        state.startedAt = Date.now();
      }
      if (state.container) {
        if (!trimIntact()) applyTrim(state.container);
        state.lastIsolatedAt = Date.now();
        // Every ~1.5s make sure the isolated view is still To-dos (Slack reuses its columns).
        if (Date.now() - state.lastTodosCheckAt > 1500) {
          state.lastTodosCheckAt = Date.now();
          if (containerStillTodos() || overlayOpen()) {
            state.missingChecks = 0;
            state.lostSince = 0;
          } else {
            handleMissingHeading();
            if (state.status === 'fallback') return;
          }
        }
        return setStatus('isolated', state.lostSince ? 'heading not visible' : '');
      }

      // Searching the whole page is the expensive part; once fallen back, look every few seconds.
      if (state.status === 'fallback' && Date.now() - state.lastSearchAt < 3000) return;
      state.lastSearchAt = Date.now();
      findRailButton();
      const heading = findHeading();
      if (heading) {
        applyTrim(containerFrom(heading));
        learnPath();
        hideBanner();
        state.missingChecks = 0;
        state.lostSince = 0;
        log('isolated', JSON.stringify(describe(state.container)));
        return setStatus('isolated');
      }

      // Opening straight onto the To-dos route: give Slack a moment to render before clicking anything.
      const settling = onTodosRoute() && Date.now() - state.startedAt < 5000;
      if (!settling && clickRail('not on To-dos')) return setStatus('navigating');
      if (Date.now() - state.startedAt > SEARCH_TIMEOUT_MS) {
        if (document.documentElement.classList.contains('stc-trim')) clearTrim();
        showBanner();
        return setStatus('fallback', state.rail ? 'no To-dos heading' : 'no To-dos tab found');
      }
      setStatus('searching');
    } catch (e) {
      state.lastError = String((e && e.stack) || e);
      log('tick error', state.lastError);
    }
  }

  /**
   * The isolated view no longer shows the To-dos heading. Stay calm: keep the trim in place, and
   * never interfere while the address is still the To-dos route (a details panel or an inline
   * editor may have taken over the view). Only steer back when Slack navigated elsewhere, and only
   * fall back to full Slack after SEARCH_TIMEOUT_MS of being genuinely lost.
   */
  function handleMissingHeading() {
    if (!state.lostSince) {
      state.lostSince = Date.now();
      state.railClicks = 0;
    }
    state.missingChecks++;
    // The heading may simply be in another container now (Slack re-rendered the view).
    const heading = findHeading();
    if (heading) {
      applyTrim(containerFrom(heading));
      state.missingChecks = 0;
      state.lostSince = 0;
      return;
    }
    if (onTodosRoute()) return;
    if (state.missingChecks >= 2) clickRail('left To-dos');
    if (Date.now() - state.lostSince > SEARCH_TIMEOUT_MS) {
      clearTrim();
      showBanner();
      setStatus('fallback', 'lost To-dos');
    }
  }

  let tickTimer = null;
  function scheduleTick() {
    if (tickTimer) return;
    tickTimer = setTimeout(() => { tickTimer = null; tick(); }, 250);
  }

  // ---------------------------------------------------------------- message to-dos open in Slack desktop

  // Slack opens a clicked message inside the To-dos view itself (no route change). Instead, catch
  // the click before Slack sees it and hand the message to Slack desktop. Each row's React
  // component holds the to-do (props.item); message to-dos carry the conversation (itemId) and the
  // message timestamp (ts). Custom to-dos, and anything this can't read, fall through to Slack.
  const MSG_CHANNEL = /^[CDG][A-Z0-9]{6,}$/;
  const MSG_TS = /^\d{9,11}\.\d{6}$/;
  // The row's own buttons (complete, reminder, clear, more actions), links, mentions and fields.
  const ROW_CONTROLS = 'button, a, input, select, textarea, label, [role="button"], [role="checkbox"], ' +
    '[role="link"], [role="menuitem"], [role="switch"], [contenteditable="true"]';

  function reactItem(el) {
    const key = Object.keys(el).find((k) => k.startsWith('__reactFiber$') || k.startsWith('__reactInternalInstance$'));
    let fiber = key ? el[key] : null;
    for (let i = 0; i < 15 && fiber; i++, fiber = fiber.return) {
      const p = fiber.memoizedProps;
      if (p && p.item && typeof p.item === 'object') return p.item;
    }
    return null;
  }

  function messageOf(item) {
    if (!item || (item.itemType && item.itemType !== 'message')) return null;
    const channel = item.itemId || item.channelId || item.channel;
    const ts = item.ts || item.messageTs;
    if (typeof channel !== 'string' || !MSG_CHANNEL.test(channel) || typeof ts !== 'string' || !MSG_TS.test(ts)) return null;
    const thread = [item.threadTs, item.thread_ts, item.rootTs, item.parentTs]
      .find((v) => typeof v === 'string' && MSG_TS.test(v) && v !== ts);
    return { channel, ts, thread };
  }

  function messageForEvent(ev) {
    if (!state.trim || !state.container || !(ev.target instanceof Element)) return null;
    const row = ev.target.closest('[role="listitem"]');
    if (!row || !state.container.contains(row)) return null;
    const control = ev.target.closest(ROW_CONTROLS);
    if (control && control !== row && row.contains(control)) return null;
    try { return messageOf(reactItem(row)); } catch (e) { return null; }
  }

  function openMessageInSlack(m) {
    // Same shape as a Slack permalink; Swift turns it into slack://channel?team=…&id=…&message=…
    let url = 'https://app.slack.com/archives/' + m.channel + '/p' + m.ts.replace('.', '');
    if (m.thread) url += '?thread_ts=' + m.thread + '&cid=' + m.channel;
    log('open in Slack', m.channel, m.ts, m.thread || '');
    post({ type: 'openInSlack', url });
  }

  // Links in a to-do's text to a Slack conversation or message (e.g. a permalink to a thread):
  // Slack would open those inside this window too, so they go to Slack desktop as well. Other
  // links (web pages) are left to Slack, which opens them in your browser.
  function isSlackConversationLink(u) {
    if (u.protocol !== 'https:' || !(u.hostname === 'slack.com' || u.hostname.endsWith('.slack.com'))) return false;
    const parts = u.pathname.split('/').filter(Boolean);
    const i = parts.indexOf('archives');
    if (i !== -1) return MSG_CHANNEL.test(parts[i + 1] || '');
    return parts[0] === 'client' && /^[TE][A-Z0-9]{6,}$/.test(parts[1] || '') && MSG_CHANNEL.test(parts[2] || '');
  }
  function slackLinkForEvent(ev) {
    if (!state.trim || !state.container || !(ev.target instanceof Element)) return null;
    const a = ev.target.closest('a[href]');
    if (!a || !state.container.contains(a)) return null;
    try {
      const u = new URL(a.getAttribute('href'), location.href);
      return isSlackConversationLink(u) ? u.href : null;
    } catch (e) { return null; }
  }

  // Window-level capture runs before React's listener on Slack's root, so Slack never sees the click.
  function interceptRowActivation(ev) {
    if (ev.type === 'keydown' && (ev.key !== 'Enter' || ev.isComposing || ev.altKey || ev.ctrlKey || ev.metaKey || ev.shiftKey)) return;
    if (ev.type === 'click' && ev.button !== 0) return;
    const link = slackLinkForEvent(ev);
    if (link) {
      ev.preventDefault();
      ev.stopImmediatePropagation();
      log('open link in Slack');
      post({ type: 'openInSlack', url: link });
      return;
    }
    const m = messageForEvent(ev);
    if (!m) return;
    ev.preventDefault();
    ev.stopImmediatePropagation();
    openMessageInSlack(m);
  }
  window.addEventListener('click', interceptRowActivation, true);
  window.addEventListener('keydown', interceptRowActivation, true);

  // The window doesn't take the keyboard when clicked (so Slack desktop keeps focus). Tell the app
  // when a text field is focused so it can take the keyboard for typing, and when typing is done.
  const TEXT_INPUT = /^(text|search|email|url|tel|password|number|date|time|datetime-local)$/;
  function isTextField(el) {
    if (!el || el === document.body) return false;
    if (el.isContentEditable || el.tagName === 'TEXTAREA') return true;
    return el.tagName === 'INPUT' && TEXT_INPUT.test(el.type || 'text');
  }
  let typing = false;
  function setTyping(on) {
    if (!on && !typing) return;
    // "wanted" is always sent: the app may have handed the keyboard back since the last one.
    typing = on;
    post({ type: 'keyboard', wanted: on });
  }
  /** The focused field holds text you haven't sent (a to-do being written, a password…). */
  function hasDraft() {
    const el = document.activeElement;
    if (!isTextField(el)) return false;
    if (el.isContentEditable) return !el.classList.contains('ql-blank') && !!(el.textContent || '').trim();
    return !!(el.value || '').trim();
  }
  document.addEventListener('focusin', (ev) => { if (isTextField(ev.target)) setTyping(true); }, true);
  // Clicking a text field that already has focus fires no focusin (e.g. after the app handed the
  // keyboard back to Slack while the field stayed focused), so ask again on every press.
  document.addEventListener('pointerdown', (ev) => {
    const field = ev.target instanceof Element && ev.target.closest('input, textarea, [contenteditable=""], [contenteditable="true"]');
    if (field && isTextField(field)) { typing = true; post({ type: 'keyboard', wanted: true }); }
  }, true);
  document.addEventListener('focusout', () => {
    setTimeout(() => setTyping(isTextField(document.activeElement)), 0);
  }, true);

  // After adding a to-do, go back to the list so you can see it. Slack's Add To-do screen is a
  // secondary view (header with a back arrow, a composer, an Add button) and stays open after you
  // submit. When Add is clicked or Return pressed in that composer, wait for the box to empty
  // (the to-do was created; a Return that only picked a mention or emoji leaves text behind),
  // then press the view's back button.
  const SECONDARY_VIEW = '.p-view_contents--secondary';
  const COMPOSER_INPUT = '[data-qa="texty_input"]';
  function addViewOf(el) {
    const view = el instanceof Element && el.closest(`[data-stc="target"] ${SECONDARY_VIEW}`);
    return view && view.querySelector('[data-qa="texty_send_button"]') ? view : null;
  }
  function backButtonOf(view) {
    const header = view.querySelector('[data-qa="view_header"]') ||
      document.querySelector('[data-stc="target"] [data-qa="view_header"]');
    if (!header) return null;
    const icon = header.querySelector('[data-qa="caret-left-full"]');
    return (icon && icon.closest('button, [role=button]')) ||
      [...header.querySelectorAll('button')].find((b) => /close|back/i.test(b.getAttribute('aria-label') || ''));
  }
  let watchingAdd = false;
  function returnToListAfterAdd(view) {
    const editor = view.querySelector(COMPOSER_INPUT);
    if (!editor || watchingAdd || !(editor.textContent || '').trim()) return;
    watchingAdd = true;
    const started = Date.now();
    (function check() {
      const empty = !editor.isConnected || editor.classList.contains('ql-blank') || !(editor.textContent || '').trim();
      if (empty || Date.now() - started > 3000) {
        watchingAdd = false;
        const back = empty && editor.isConnected && backButtonOf(view);
        if (back) { log('to-do added; back to the list'); back.click(); }
        return;
      }
      setTimeout(check, 100);
    })();
  }
  document.addEventListener('click', (ev) => {
    const send = ev.target instanceof Element && ev.target.closest('[data-qa="texty_send_button"]');
    const view = send && addViewOf(send);
    if (view) returnToListAfterAdd(view);
  }, true);
  document.addEventListener('keydown', (ev) => {
    if (ev.key !== 'Enter' || ev.shiftKey || ev.altKey || ev.isComposing) return;
    const input = ev.target instanceof Element && ev.target.closest(COMPOSER_INPUT);
    const view = input && addViewOf(input);
    if (view) returnToListAfterAdd(view);
  }, true);

  // To-dos changed elsewhere: Slack gets the event but doesn't reliably apply it (a cleared row
  // stays; other edits can leave one to-do missing and another shown twice. See the early script
  // in WebViewController), so reload once things settle. Skipped when the change came from this
  // window (Slack applies its own changes): you clicked or typed here moments before. Held while
  // you're writing something here, while a menu or dialog is open, and while Show Full Slack is
  // on. (The app also holds it while the window is hidden.)
  let lastOwnInputAt = 0, refreshTimer = null, refreshPending = false, refreshWaitingSince = 0;
  const OWN_CHANGE_WINDOW = 5000;
  const noteOwnInput = (ev) => { if (ev.isTrusted) lastOwnInputAt = Date.now(); };
  document.addEventListener('pointerdown', noteOwnInput, true);
  document.addEventListener('keydown', noteOwnInput, true);
  /** A menu, picker or dialog of Slack's is open (outside the To-dos view itself). */
  function popupOpen() {
    for (const el of document.querySelectorAll('[role="dialog"], [aria-modal="true"], [role="menu"], [role="listbox"]')) {
      if (el.closest('[data-stc="target"]')) continue;
      const r = rect(el);
      if (r.width > 0 && r.height > 0) return true;
    }
    return false;
  }
  function scheduleRefresh(delay) {
    clearTimeout(refreshTimer);
    refreshTimer = setTimeout(attemptRefresh, delay);
  }
  function attemptRefresh() {
    refreshTimer = null;
    if (!refreshPending) return;
    if (Date.now() - lastOwnInputAt < OWN_CHANGE_WINDOW) { refreshPending = false; return; }
    if (!state.trim) return;   // setTrim(true) tries again
    // A popup only holds it for 2 minutes, in case something always-open looks like one.
    const popup = Date.now() - refreshWaitingSince < 120000 && popupOpen();
    if (watchingAdd || hasDraft() || (typing && isTextField(document.activeElement)) || popup) {
      scheduleRefresh(2000);
      return;
    }
    refreshPending = false;
    log('to-do changed elsewhere; refreshing');
    post({ type: 'refreshTodos' });
  }
  window.__stcOnSavedChange = (type) => {
    const own = Date.now() - lastOwnInputAt < OWN_CHANGE_WINDOW;
    log('to-do event', String(type).slice(0, 40), own ? '(from this window)' : '(from elsewhere)');
    if (own) return;
    if (!refreshPending) refreshWaitingSince = Date.now();
    refreshPending = true;
    scheduleRefresh(1000);  // one refresh for a burst (e.g. Clean up)
  };

  // Submenus in a narrow window. Slack opens a submenu (e.g. Clean up → Move/Complete/Clear) to
  // the right of its menu and, when there's no room, slides it back over the menu, hiding the
  // items. Move it beside the menu on whichever side fits; if neither does, put it on the roomier
  // side and narrow it to fit (its items are short).
  const SUBMENU_GAP = 4, SUBMENU_MIN = 120;
  function fitSubmenu(container) {
    const menu = container.querySelector('.c-menu');
    const parentMenu = container.parentElement && container.parentElement.closest('.c-menu');
    if (!menu || !parentMenu) return;
    const vw = document.documentElement.clientWidth;
    const P = parentMenu.getBoundingClientRect();
    const S0 = container.getBoundingClientRect();
    const overlap = Math.min(S0.right, P.right) - Math.max(S0.left, P.left);
    if (!container.dataset.stcFitted && overlap <= 8) return;   // Slack placed it fine
    container.dataset.stcFitted = '1';
    if (!menu.dataset.stcWidth) menu.dataset.stcWidth = String(menu.getBoundingClientRect().width);
    const natural = parseFloat(menu.dataset.stcWidth);
    let left, width = natural;
    if (P.right + natural <= vw - SUBMENU_GAP) {
      left = P.right;
    } else if (P.left - natural >= SUBMENU_GAP) {
      left = P.left - natural;
    } else {
      const roomLeft = P.left - SUBMENU_GAP, roomRight = vw - SUBMENU_GAP - P.right;
      if (Math.max(roomLeft, roomRight) < SUBMENU_MIN) return;   // nothing better than Slack's
      if (roomLeft >= roomRight) { width = roomLeft; left = SUBMENU_GAP; } else { width = roomRight; left = P.right; }
    }
    left = Math.round(left); width = Math.floor(width);
    const S = container.getBoundingClientRect();
    if (Math.abs(S.left - left) < 1 && Math.abs(S.width - width) < 1) return;
    container.style.setProperty('left', left + 'px', 'important');
    if (width !== natural) {
      menu.style.setProperty('width', width + 'px', 'important');
      menu.style.setProperty('min-width', '0', 'important');
    }
    if (cfg.dev) {
      const cut = [...menu.querySelectorAll('[role^=menuitem]')].filter((i) => i.scrollWidth > i.clientWidth + 1).length;
      log('submenu fitted: left', left, 'width', width, 'of', natural, 'truncated items', cut);
    }
  }
  // Runs straight from the observer (before the next paint), so the overlap is never drawn. Its
  // own style changes re-trigger the observer, but fitSubmenu returns early once in place.
  const submenus = document.getElementsByClassName('c-submenu__container');
  new MutationObserver((records) => {
    if (!submenus.length) return;
    if (!records.some((r) => r.addedNodes.length || (r.target.closest && r.target.closest('.c-menu, .c-submenu__container')))) return;
    for (const c of [...submenus]) { try { fitSubmenu(c); } catch (e) { /* ignore */ } }
  }).observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['style'] });

  // Dev only: does mouse movement reach the page, and does WebKit apply :hover? (See README.)
  if (cfg.dev && typeof window.__stcRealHasFocus === 'function') {
    let inactiveMoves = 0, lastReport = 0;
    window.addEventListener('mousemove', () => {
      inactiveMoves++;
      if (Date.now() - lastReport > 5000) { lastReport = Date.now(); log('page mouse moves:', inactiveMoves, 'hover:', document.querySelectorAll(':hover').length); }
    }, true);
  }

  // ---------------------------------------------------------------- routes: conversations open in Slack desktop

  // Fallback for anything that still navigates to a conversation while To-dos is showing.
  function onRouteChange() {
    const path = location.pathname;
    if (path === state.lastPath) return;
    state.lastPath = path;
    if (!state.trim || Date.now() < state.suppressRouteUntil) return;
    if (Date.now() - state.lastIsolatedAt > 1500) return;   // only while To-dos was showing
    if (!CONVERSATION_PATH.test(path)) return;

    post({ type: 'openInSlack', url: location.href });
    // If the To-dos view was replaced by the conversation, go back to it.
    setTimeout(() => {
      if (!containerStillTodos()) {
        state.railClicks = 0;
        if (!clickRail('returning from conversation')) history.back();
      }
    }, 400);
  }

  for (const name of ['pushState', 'replaceState']) {
    const original = history[name];
    history[name] = function () {
      const result = original.apply(this, arguments);
      try { onRouteChange(); } catch (e) { /* ignore */ }
      return result;
    };
  }
  window.addEventListener('popstate', onRouteChange);

  // ---------------------------------------------------------------- sign-in helpers

  let ssbHandled = false;
  function followSsbRedirect() {
    // Slack's "launching the desktop app…" page: continue in this window instead.
    setStatus('signin', 'ssb redirect');
    if (ssbHandled) return;
    ssbHandled = true;
    setTimeout(() => {
      const link = Array.from(document.querySelectorAll('a[href]')).find((a) =>
        /app\.slack\.com\/client/.test(a.href) || /browser/i.test(a.textContent || ''));
      if (link) link.click();
      else location.href = 'https://app.slack.com/client';
    }, 1500);
  }

  // ---------------------------------------------------------------- theme color

  function painted(bg) { return bg && bg !== 'transparent' && !/rgba\(\s*0,\s*0,\s*0,\s*0\s*\)/.test(bg); }

  // Slack's theme color: what it paints behind the sidebar, top bar and workspace card.
  // (Hidden elements still report their computed color.)
  function themeChrome() {
    if (!isClient()) return null;
    const el = document.querySelector('[data-qa="theme-background"], .p-theme_background');
    const bg = el && getComputedStyle(el).backgroundColor;
    return painted(bg) ? bg : null;
  }

  function pageTopColor() {
    let el = document.elementFromPoint(Math.floor(window.innerWidth / 2), 2);
    while (el) {
      const bg = getComputedStyle(el).backgroundColor;
      if (painted(bg)) return bg;
      el = el.parentElement;
    }
    // Nothing painted a background: the page shows the browser's default white canvas.
    return 'rgb(255, 255, 255)';
  }

  // The window's toolbar strip and the gutter around the To-dos card use the theme color, like
  // Slack desktop; sign-in pages (no theme) use the page's own color.
  function reportBackground() {
    const chrome = themeChrome();
    if (chrome && document.documentElement.style.getPropertyValue('--stc-chrome') !== chrome) {
      document.documentElement.style.setProperty('--stc-chrome', chrome);
    }
    const color = chrome || pageTopColor();
    if (color !== state.lastBg) {
      state.lastBg = color;
      post({ type: 'background', color });
    }
  }

  // ---------------------------------------------------------------- debug

  const SAFE_ROLES = /^(button|tab|tablist|heading|navigation|region|dialog|menu|menubar|menuitem|menuitemcheckbox|menuitemradio|checkbox|toolbar|banner|main|complementary|search|listbox|combobox|radiogroup|radio|switch|group|list|grid|tree)$/;
  const SAFE_TAGS = /^(button|h1|h2|h3|h4|nav|header|main|aside|dialog|label)$/;

  /** A structural outline of the page for tuning: tags, data-qa, roles, sizes. No message text. */
  function domOutline(maxLines) {
    const limit = maxLines || 6000;
    const out = [];
    const walk = (el, depth, hiddenDepth) => {
      if (out.length >= limit) return;
      const tag = el.tagName.toLowerCase();
      if (SKIP_TAGS.has(el.tagName) || tag === 'svg' || tag === 'path' || tag === 'img') return;
      const r = rect(el);
      const role = el.getAttribute('role') || '';
      const cls = typeof el.className === 'string' ? el.className.trim().split(/\s+/).filter(Boolean).slice(0, 4).join('.') : '';
      const qa = el.getAttribute('data-qa');
      const stc = el.getAttribute('data-stc');
      const safe = SAFE_ROLES.test(role) || SAFE_TAGS.test(tag);
      const label = el.getAttribute('aria-label');
      let ownText = '';
      if (safe || /^(span|div)$/.test(tag) && TODOS_LABEL.test((el.textContent || '').trim()) && el.children.length === 0) {
        const t = Array.from(el.childNodes).filter((n) => n.nodeType === 3).map((n) => n.nodeValue.trim()).join(' ').trim();
        if (t && t.length <= 32) ownText = ` "${t}"`;
      }
      // `display: contents` wrappers have no box of their own but their children do.
      const hidden = r.width === 0 && r.height === 0 && getComputedStyle(el).display !== 'contents';
      out.push(
        `${'  '.repeat(depth)}${tag}${el.id ? '#' + el.id : ''}${cls ? '.' + cls : ''}` +
        `${qa ? ` [qa=${qa}]` : ''}${role ? ` [role=${role}]` : ''}` +
        `${label ? (safe ? ` [label="${label.slice(0, 48)}"]` : ' [label=…]') : ''}${ownText}` +
        `${stc ? ` {stc=${stc}}` : ''} @${Math.round(r.left)},${Math.round(r.top)} ${Math.round(r.width)}x${Math.round(r.height)}` +
        `${hidden ? ' (hidden)' : ''}`);
      let nextHidden = hiddenDepth;
      if (hidden) {
        // Show a few levels inside our own hidden siblings (useful for tuning), skip other hidden trees.
        if (stc !== 'hidden' && hiddenDepth === 0) return;
        nextHidden = hiddenDepth === 0 ? 5 : hiddenDepth - 1;
        if (nextHidden === 0) return;
      }
      for (const c of el.children) walk(c, depth + 1, nextHidden);
    };
    if (document.body) walk(document.body, 0, 0);
    if (out.length >= limit) out.push(`… truncated at ${limit} lines`);
    return out.join('\n');
  }

  function debugState() {
    return {
      href: location.origin + location.pathname,
      status: state.status,
      detail: state.detail,
      trim: state.trim,
      todosPath: state.todosPath,
      railClicks: state.railClicks,
      rail: describe(state.rail),
      container: describe(state.container),
      heading: describe(findHeading()),
      viewport: [window.innerWidth, window.innerHeight, window.devicePixelRatio],
      background: state.lastBg,
      userAgent: navigator.userAgent,
      notificationPermission: window.Notification && window.Notification.permission,
      lastError: state.lastError,
    };
  }

  // ---------------------------------------------------------------- public API (called from Swift)

  window.__companion = {
    setTrim(on) {
      state.trim = !!on;
      state.startedAt = Date.now();
      state.railClicks = 0;
      state.bannerDismissed = false;
      if (!on) clearTrim();
      tick();
      if (on && refreshPending) scheduleRefresh(500);
    },
    /** Typing paused (asked by the app): unless a draft is in progress, let go of the field. */
    releaseIfIdle() {
      if (hasDraft()) return false;
      typing = false;   // before blur, so focusout doesn't report "done" again
      const el = document.activeElement;
      if (isTextField(el)) el.blur();
      return true;
    },
    /** The keyboard went elsewhere (another window was clicked, or it was handed back). */
    keyboardReleased() { typing = false; },
    tick,
    debugState,
    domOutline,
    state,
  };

  // ---------------------------------------------------------------- start

  // Nothing to keep in shape while the window is hidden (minimized, covered, asleep): stop
  // watching the page, and catch up when it shows again.
  const observer = new MutationObserver(scheduleTick);
  let observing = false;
  const pageHidden = () => document.visibilityState === 'hidden';
  function watchPage(on) {
    if (on === observing) return;
    observing = on;
    if (on) {
      observer.observe(document.documentElement, { childList: true, subtree: true });
    } else {
      observer.disconnect();
      clearTimeout(tickTimer);
      tickTimer = null;
    }
  }
  const start = () => { watchPage(!pageHidden()); tick(); };
  if (document.body) start(); else document.addEventListener('DOMContentLoaded', start);
  document.addEventListener('visibilitychange', () => {
    watchPage(!pageHidden());
    if (pageHidden()) return;
    // Slack may not have drawn much while hidden: give the search a fresh window.
    if (state.status !== 'isolated') state.startedAt = Date.now();
    onRouteChange();
    tick();
  });
  setInterval(() => { if (!pageHidden()) { onRouteChange(); tick(); } }, 1000);
})();

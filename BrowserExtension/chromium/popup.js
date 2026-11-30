// transcribe-thing: the toolbar button's popup. Record Calls Here adds the site of the tab in front to the sites the
// app records calls on; Stop Recording Here takes it off. The app keeps the list (General → Calls) and says it to
// every profile (background.js); the popup only asks the service worker and shows what it says.
'use strict';

const api = globalThis.chrome || globalThis.browser;
/** How long a click waits for the app's new list before saying it didn't answer. */
const ANSWER_MS = 4000;

const title = document.getElementById('title');
const text = document.getElementById('text');
const action = document.getElementById('action');
const footer = document.getElementById('sites');

/** The tab in front's host, '' when it isn't a web page. */
let host = '';
let connected = false;
/** The sites as the app last said them; null until it has. */
let sites = null;
let waiting = null;

/** A host as the app keeps it (CallSources.site(of:)): lowercased, no "www." or trailing dot; '' if not a web host. */
function siteOf(name) {
  let site = (name || '').trim().toLowerCase().replace(/\.+$/, '');
  if (site.startsWith('www.')) site = site.slice(4);
  return site.includes('.') && !/[\s/]/.test(site) ? site : '';
}

/** The listed sites that cover the host: itself, or a site it's a subdomain of. */
function covering(name) {
  const site = siteOf(name);
  if (!site || !sites) return [];
  return sites.filter((listed) => site === listed || site.endsWith(`.${listed}`));
}

function show(heading, body, button, secondary) {
  title.textContent = heading;
  text.textContent = body;
  action.hidden = !button;
  if (button) {
    action.textContent = button;
    action.className = secondary ? 'secondary' : '';
    action.disabled = !!waiting;
  }
  footer.textContent = sites && sites.length ? `Calls are recorded on: ${sites.join(', ')}` : '';
}

function render() {
  const site = siteOf(host);
  if (!site) {
    return show('Open the site of your call', 'Then click this button there to record calls on that site.');
  }
  if (!connected || sites === null) {
    return show(site, 'Open the transcribe-thing app to record calls on this site. If it’s open, install the '
      + 'extension again from its General → Browser Extension.');
  }
  const covered = covering(host);
  if (covered.length) {
    const by = covered[0] === site ? '' : ` (as part of ${covered[0]})`;
    return show(site, `Calls on this site are recorded${by}.`, 'Stop Recording Here', true);
  }
  show(site, 'Calls on this site aren’t recorded.', 'Record Calls Here');
}

action.addEventListener('click', () => {
  const records = covering(host).length === 0;
  waiting = setTimeout(() => {
    waiting = null;
    show(siteOf(host), 'transcribe-thing didn’t answer. Is it running?', records ? 'Record Calls Here' : 'Stop Recording Here', !records);
  }, ANSWER_MS);
  action.disabled = true;
  api.runtime.sendMessage({ type: 'setSite', host: siteOf(host), records }).then((answer) => {
    if (answer && answer.sent) return;
    clearTimeout(waiting);
    waiting = null;
    connected = false;
    render();
  }, () => {
    clearTimeout(waiting);
    waiting = null;
    render();
  });
});

api.runtime.onMessage.addListener((message) => {
  if (!message || message.type !== 'sites' || !Array.isArray(message.sites)) return;
  sites = message.sites;
  connected = true;
  if (waiting) {
    clearTimeout(waiting);
    waiting = null;
  }
  render();
});

async function start() {
  try {
    const [tab] = await api.tabs.query({ active: true, currentWindow: true });
    const url = new URL((tab && tab.url) || '');
    host = url.protocol === 'http:' || url.protocol === 'https:' ? url.hostname : '';
  } catch (e) {
    host = '';
  }
  try {
    const state = await api.runtime.sendMessage({ type: 'popup' });
    connected = !!(state && state.connected);
    sites = state && Array.isArray(state.sites) ? state.sites : null;
  } catch (e) {
    connected = false;
  }
  render();
}

start();

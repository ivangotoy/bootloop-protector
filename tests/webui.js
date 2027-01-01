// WebUI script of webroot/index.html under node, with a fake page and a fake bp.sh.
//   node tests/webui.js webroot/index.html      (tests/run.sh calls it; prints ok/FAIL lines)
// Covers what the user sees when a bp.sh call fails: the root bridge throws or the
// command does not answer in time (the promise rejects). The root bridge itself (ksu.exec, sh(),
// detectExecMode) runs against a fake ksu.exec that runs each command in a real sh, on a clock the
// test moves (bridgePage).
'use strict';
const fs = require('fs');
const vm = require('vm');
const { execFileSync } = require('child_process');

const html = fs.readFileSync(process.argv[2], 'utf8');
const code = html.slice(html.lastIndexOf('<script>') + 8, html.lastIndexOf('</script>'));

function el(id) {
  const cls = new Set();
  return {
    id, textContent: '', innerHTML: '', className: '', style: {}, dataset: {}, checked: false,
    classList: {
      add: (c) => cls.add(c), remove: (...c) => c.forEach((x) => cls.delete(x)),
      contains: (c) => cls.has(c), toggle: (c, on) => (on ? cls.add(c) : cls.delete(c)),
    },
    querySelector: () => null,
    setAttribute() {}, select() {}, setSelectionRange() {}, appendChild() {}, removeChild() {},
  };
}

// page(ANSWERS): a fresh page; ANSWERS maps a bp.sh command to its answer, or to an
// Error that the call rejects with
function page(answers) {
  const els = {}, toasts = [], intervals = [], unhandled = [];
  const ctx = {
    console, Promise, Date, String, Math, JSON, Error, Uint8Array,
    window: {}, sessionStorage: { getItem: () => null, setItem() {} },
    navigator: {}, history: {}, location: {},
    setTimeout: (f) => { setImmediate(f); return 0; }, clearTimeout() {},
    setInterval: (f, ms) => { intervals.push(ms); return 0; },
    document: {
      hidden: false, body: el('body'),
      getElementById: (id) => (els[id] = els[id] || el(id)),
      querySelectorAll: () => [], addEventListener() {}, createElement: () => el('x'),
    },
  };
  vm.createContext(ctx);
  vm.runInContext(code, ctx);
  ctx.toast = (m, t) => toasts.push([t || '', String(m)]);
  ctx.hasBridge = () => true;
  ctx.detectExecMode = async () => 'callback';
  ctx.bp = (args) => {
    const cmd = String(args).split(' ')[0], a = answers[cmd];
    if (a instanceof Error) return Promise.reject(a);
    return Promise.resolve(a == null ? '' : a);
  };
  const onRej = (e) => unhandled.push(String((e && e.message) || e));
  return { ctx, els, toasts, intervals, unhandled, onRej };
}
// what a browser makes of the HTML: each tag with its attributes, and the text without the tags, entities decoded
function parseHtml(h) {
  const dec = (s) => s.replace(/&(?:(lt|gt|quot|amp|apos)|#(\d+)|#x([0-9a-f]+));/gi, (m, n, d, x) =>
    n ? { lt: '<', gt: '>', quot: '"', amp: '&', apos: "'" }[n.toLowerCase()] : String.fromCodePoint(d ? +d : parseInt(x, 16)));
  const tags = [];
  const text = dec(h.replace(/<(\/?[a-z][^\s\/>]*)((?:"[^"]*"|'[^']*'|[^"'>])*)>/gi, (m, name, rest) => {
    const attrs = {};
    for (const a of rest.matchAll(/([^\s"'=<>\/]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+)))?/g)) attrs[a[1].toLowerCase()] = dec(a[2] || a[3] || a[4] || '');
    tags.push({ name: name.toLowerCase(), attrs });
    return '\n';
  }));
  // shape: the tags and the names of their attributes, which no text of a module may change
  return { tags, text, shape: tags.map((t) => [t.name].concat(Object.keys(t.attrs)).join(' ')).join('\n') };
}
const settle = () => new Promise((r) => setTimeout(r, 50));
const lost = () => new Error('exec timeout');
let failed = 0;
function check(name, ok) { if (ok) console.log('ok   ' + name); else { failed++; console.log('FAIL ' + name); } }
const errToast = (p) => p.toasts.length > 0 && p.toasts.every((t) => t[0] === 'err') && p.toasts.some((t) => /exec timeout/.test(t[1]));

async function run(name, answers, body) {
  const p = page(answers);
  process.on('unhandledRejection', p.onRej);
  try { await body(p); } catch (e) { p.unhandled.push('thrown: ' + e.message); }
  await settle();
  process.removeListener('unhandledRejection', p.onRej);
  return p;
}

(async () => {
  const STATUS = 'now=1700000000\nversion=v1\n';

  let p = await run('act', { status: STATUS, 'disable-all': lost(), modules: lost(), scripts: lost() }, async (p) => {
    p.ctx.act(el('btn'), 'disable-all', 90000);
  });
  check('webui action without an answer: shown as an error', errToast(p));
  check('webui action without an answer: no unhandled rejection', p.unhandled.length === 0);
  check('webui action without an answer: the next action is not blocked', vm.runInContext('BUSY', p.ctx) === false);

  p = await run('toggle', { 'allow-module': lost(), modules: 'example_mod\tExample\tv1\tnew\t0\n', scripts: '' }, async (p) => {
    const c = el('card'), box = el('box');
    box.checked = true; box.dataset = { kind: 'module', key: 'example_mod' }; box.closest = () => c;
    p.box = box; p.card = c;
    await p.ctx.toggleAllow(box);
  });
  check('webui Never disable without an answer: switch back off, error shown', p.box.checked === false && errToast(p));
  check('webui Never disable without an answer: card not left loading', !p.card.classList.contains('loading'));
  check('webui Never disable without an answer: no unhandled rejection', p.unhandled.length === 0);

  p = await run('set-toggle', { 'set-conf': lost(), status: STATUS }, async (p) => {
    const box = el('box'); box.checked = false; p.box = box;
    await p.ctx.setToggle('SYSTEMUI_MONITOR', box);
  });
  check('webui setting switch without an answer: switch back on, error shown', p.box.checked === true && errToast(p));
  check('webui setting switch without an answer: card not left loading', !p.els['set-SYSTEMUI_MONITOR'].classList.contains('loading'));
  check('webui setting switch without an answer: no unhandled rejection', p.unhandled.length === 0);

  // what bp.sh conf answers with the default config
  const CONF_ANSWER = 'MAX_ATTEMPTS=3\nBOOT_TIMEOUT=180\nZYGOTE_MAX_RESTARTS=4\nSYSTEMUI_MONITOR=1\nTRUST_MINUTES=10\nVOLKEY_RESCUE=1\n';
  for (const [what, ans] of [['refused', 'Could not write config'], ['without an answer', lost()]]) {
    p = await run('step', { conf: CONF_ANSWER, 'set-conf': ans, status: STATUS }, async (p) => {
      await p.ctx.loadSettings();
      p.ctx.step('BOOT_TIMEOUT', 1);
      await settle();
    });
    // the settings are drawn again from the config: the stepper holds and shows the saved value
    check('webui stepper, save ' + what + ': shows the saved value again',
      vm.runInContext('CONF.BOOT_TIMEOUT', p.ctx) === '180' && p.els.setDetect.innerHTML.includes('id="val-BOOT_TIMEOUT">180 s<'));
    check('webui stepper, save ' + what + ': no unhandled rejection', p.unhandled.length === 0);
  }

  // a value between two steps (set by hand or bp.sh set-conf, MAX_ATTEMPTS=7 between 6 and 8): + saves the
  // next step above it, - the next step below it
  for (const [dir, want] of [[1, '8'], [-1, '6']]) {
    p = await run('step-between-' + want, { conf: CONF_ANSWER.replace('MAX_ATTEMPTS=3', 'MAX_ATTEMPTS=7'), 'set-conf': 'ok', status: STATUS }, async (p) => {
      const sent = [], orig = p.ctx.bp;
      p.ctx.bp = (a, ms) => { sent.push(String(a)); return orig(a, ms); };
      p.sent = sent;
      await p.ctx.loadSettings();
      p.ctx.step('MAX_ATTEMPTS', dir);
      await settle();
    });
    check('webui stepper, value 7 between the steps 6 and 8: ' + (dir > 0 ? '+' : '-') + ' saves ' + want,
      p.sent.includes('set-conf MAX_ATTEMPTS ' + want) && vm.runInContext('CONF.MAX_ATTEMPTS', p.ctx) === want);
  }

  // a settings answer without the settings (a shell error, no answer): shown as an error, nothing drawn
  // from it, and a step after it starts from the settings read before
  for (const [what, ans] of [['shell error', "sh: can't open '/data/adb/modules/bootloop-protector/bp.sh'"], ['empty answer', '']]) {
    p = await run('settings-' + what, { conf: ans, status: STATUS }, async (p) => { await p.ctx.loadSettings(); });
    check('webui settings, ' + what + ': error toast, no setting drawn', p.toasts.length === 1 && p.toasts[0][0] === 'err' &&
      !/undefined|NaN/.test((p.els.setDetect || {}).innerHTML || ''));
    const conf = { conf: CONF_ANSWER, 'set-conf': 'ok', status: STATUS };
    p = await run('settings-reload-' + what, conf, async (p) => {
      const sent = [], orig = p.ctx.bp;
      p.ctx.bp = (a, ms) => { sent.push(String(a)); return orig(a, ms); };
      p.sent = sent;
      await p.ctx.loadSettings();
      conf.conf = ans;
      await p.ctx.loadSettings();
      p.ctx.step('BOOT_TIMEOUT', 1);
      await settle();
    });
    check('webui settings, reload with ' + what + ': a step starts from the settings read before', p.sent.includes('set-conf BOOT_TIMEOUT 240'));
  }

  p = await run('init', { status: STATUS, conf: lost(), modules: lost(), scripts: lost() }, async (p) => {
    await p.ctx.init();
  });
  check('webui start, settings and module list without an answer: page keeps refreshing', p.intervals.length === 2);
  check('webui start, settings and module list without an answer: no unhandled rejection', p.unhandled.length === 0);

  p = await run('save-log', { 'save-log': lost() }, async (p) => { await p.ctx.saveLog(el('btn')); });
  check('webui save log without an answer: shown as an error', errToast(p));
  check('webui save log without an answer: no unhandled rejection', p.unhandled.length === 0);

  p = await run('clear-log', { 'clear-log': lost(), log: '', status: STATUS }, async (p) => {
    const b = el('btn'); b.classList.add('arm'); b._label = '';
    await p.ctx.clearLog(b);
  });
  check('webui clear log without an answer: shown as an error, not as cleared', errToast(p));
  check('webui clear log without an answer: no unhandled rejection', p.unhandled.length === 0);
  // the answer bp.sh gives when done (bp.sh clear-log) shows as cleared, any other answer as an error
  for (const [what, ans, type, shown] of [['done', 'Log cleared.', 'ok', 'Log cleared'],
    ['shell error', "sh: can't open '/data/adb/modules/bootloop-protector/bp.sh'", 'err', "sh: can't open '/data/adb/modules/bootloop-protector/bp.sh'"],
    ['empty answer', '', 'err', 'No answer']]) {
    p = await run('clear-log-' + what, { 'clear-log': ans, log: '', status: STATUS }, async (p) => {
      const b = el('btn'); b.classList.add('arm'); b._label = '';
      await p.ctx.clearLog(b);
    });
    check('webui clear log, ' + what + ': ' + type + ' toast', p.toasts.length === 1 && p.toasts[0][0] === type && p.toasts[0][1] === shown);
  }

  // an answer of rescue-list that holds no item (a shell error): no item button for it, asked again at
  // the next refresh
  const rescueErr = { 'rescue-list': "cat: /data/adb/bootloop-protector/state/rescue.list: Permission denied\n" };
  p = await run('rescue-error', rescueErr, async (p) => {
    const st = { rescue_items: '1', rescue_time: '1700000000', rescue_level: '1', rescue_reason: 'example' };
    await p.ctx.renderRescue(st);
    p.first = String((p.els.rescueItems || {}).innerHTML || '');
    rescueErr['rescue-list'] = 'module:example_mod\n';
    await p.ctx.renderRescue(st);
  });
  check('webui rescue items, answer without an item: no item button drawn for it', !p.first.includes('Permission denied') && !p.first.includes('ritem'));
  check('webui rescue items, answer without an item: asked again at the next refresh', String((p.els.rescueItems || {}).innerHTML).includes('data-item="module:example_mod"'));

  const rescue = { 'rescue-list': lost() };
  p = await run('rescue', rescue, async (p) => {
    const st = { rescue_items: '1', rescue_time: '1700000000', rescue_level: '1', rescue_reason: 'example' };
    await p.ctx.renderRescue(st);
    rescue['rescue-list'] = 'module:example_mod\n';
    await p.ctx.renderRescue(st);
  });
  check('webui rescue items without an answer: asked again at the next refresh', String((p.els.rescueItems || {}).innerHTML).includes('example_mod'));
  check('webui rescue items without an answer: no unhandled rejection', p.unhandled.length === 0);

  p = await run('log', { log: lost() }, async (p) => { await p.ctx.loadLog(); });
  check('webui log without an answer: shown as an error', errToast(p));
  check('webui log without an answer: no unhandled rejection', p.unhandled.length === 0);

  // the log tab colours each line by what it reports (lineClass): a line that holds "rescue" or
  // "good boot" is not a rescue or a good boot for that alone
  const LINES = [
    ['warn', '[service] Volume Up pressed 3 times - rescue asked by hand'],
    ['warn', '[service] Not trusting this setup - a rescue is waiting for Restore'],
    ['warn', '[service] Not trusting this setup - it ran with a rescue waiting for Restore'],
    ['warn', '[cli] Rescue closed - disabled items stay disabled'],
    ['bad', '[service] No more reboots until a good boot.'],
    ['bad', '[post-fs-data] RESCUE level 1 - reason: example'],
    ['bad', '[service] It is not caused by modules or scripts - no more reboots until a good boot.'],
    ['good', '[service] Good boot'],
    ['warn', '[service] System update detected - boot timeout 900s for this boot'],
    ['warn', '[post-fs-data] Charger mode (phone switched off) - boot not counted'],
    ['warn', '[service] Charger mode (phone switched off) - not watching this boot'],
  ];
  p = await run('log-colours', { log: LINES.map((x) => '2026-01-01 10:00:00 ' + x[1]).join('\n') + '\n' }, async (p) => { await p.ctx.loadLog(); });
  const body = String((p.els.logBody || {}).innerHTML);
  for (const [cls, line] of LINES) {
    const text = line.slice(line.indexOf(']') + 1);
    check('webui log line coloured ' + cls + ':' + text, body.includes('<span class="log-line ' + cls + '"><span class="ts">01-01 10:00:00 ' + line.slice(1, line.indexOf(']')) + '</span>' + text + '</span>'));
  }

  // EVENTS keeps only the bad, warn and good lines: the system update and charger mode lines stay
  const EVENT_LINES = LINES.slice(-3).map((x) => x[1]);
  p = await run('log-events', { log: ['[service] boot started', ...EVENT_LINES].map((l) => '2026-01-01 10:00:00 ' + l).join('\n') + '\n' }, async (p) => { await p.ctx.loadLog(); p.ctx.setFilter('events'); });
  const ev = String((p.els.logBody || {}).innerHTML);
  for (const line of EVENT_LINES) check('webui log EVENTS keeps:' + line.slice(line.indexOf(']') + 1), ev.includes(line.slice(line.indexOf(']') + 1) + '</span>'));
  check('webui log EVENTS drops a boot started line', !ev.includes(' boot started</span>'));

  // one rescued item: drawn as a button that asks for restore-item with the quoted list line; the
  // answer decides the toast colour
  p = await run('rescue-items', { 'rescue-list': "module:example_mod\nscript:/data/adb/service.d/it's.sh\n" }, async (p) => {
    await p.ctx.renderRescue({ rescue_items: '2', rescue_time: '1700000000', rescue_level: '2', rescue_reason: 'example' });
  });
  check('webui rescue items: each item is a button for that list line', String(p.els.rescueItems.innerHTML).includes('data-item="module:example_mod" onclick="restoreItem(this)">example_mod</button>') &&
    String(p.els.rescueItems.innerHTML).includes('data-item="script:/data/adb/service.d/it&#39;s.sh"'));
  for (const [what, ans, type] of [['switched on', 'Re-enabled example_mod. Reboot to apply.', 'ok'], ['on already', 'example_mod is on already; taken off the rescue.', 'ok'], ['refused', 'Not waiting for Restore: example_mod', 'err'], ['failed', 'Could not switch on example_mod', 'err']]) {
    p = await run('restore-item-' + what, { 'restore-item': ans, status: STATUS, modules: '', scripts: '' }, async (p) => {
      const sent = [], orig = p.ctx.bp;
      p.ctx.bp = (a, ms) => { sent.push(String(a)); return orig(a, ms); };
      p.sent = sent;
      const b = el('btn'); b.classList.add('arm'); b._label = ''; b.dataset = { item: "script:/data/adb/service.d/it's.sh" };
      await p.ctx.restoreItem(b);
    });
    check('webui restore one item, ' + what + ': sends restore-item with the quoted line', p.sent[0] === "restore-item 'script:/data/adb/service.d/it'\\''s.sh'");
    check('webui restore one item, ' + what + ': ' + type + ' toast', p.toasts.length > 0 && p.toasts[0][0] === type && p.toasts[0][1] === ans);
  }

  // the other tap-twice actions: the answer bp.sh gives when done shows as done, any other answer
  // (a shell error, no answer) as an error
  const ACTIONS = [
    ['restoreAll', 'restore', 'Re-enabled 2 item(s). Reboot to apply.'],
    ['keepDisabled', 'dismiss', 'Rescue closed. The items stay disabled.'],
    ['restartUi', 'restart-systemui', 'SystemUI restarted.'],
    ['disableAll', 'disable-all', 'Disabled 3 item(s). Reboot to apply.'],
    ['enableAll', 'enable-all', 'Enabled 1 module(s). Reboot to apply.'],
    ['trustNow', 'trust-now', 'Current setup is now trusted.'],
  ];
  for (const [fn, cmd, done] of ACTIONS) {
    for (const [what, ans, type] of [['done', done, 'ok'], ['shell error', "sh: can't open '/data/adb/modules/bootloop-protector/bp.sh'", 'err'], ['empty answer', '', 'err']]) {
      p = await run(fn + '-' + what, { [cmd]: ans, status: STATUS, modules: '', scripts: '' }, async (p) => {
        const b = el('btn'); b.classList.add('arm'); b._label = '';
        await p.ctx[fn](b);
      });
      check('webui ' + cmd + ', ' + what + ': ' + type + ' toast', p.toasts.length > 0 && p.toasts[0][0] === type && p.toasts[0][1] === (ans || 'No answer'));
    }
  }

  // Trust now: trusted with items left out is done too; a refusal or a failed write shows as an error
  for (const [what, ans, type] of [
    ['items left out', 'Current setup is now trusted, except 1 item(s) switched on or changed since the boot: they did not run yet and stay new.', 'ok'],
    ['rescue waiting', 'A rescue is waiting for Restore. Restore first, then trust the setup.', 'err'],
    ['write fails', 'Could not write the trusted setup', 'err']]) {
    p = await run('trustNow-' + what, { 'trust-now': ans, status: STATUS, modules: '', scripts: '' }, async (p) => {
      const b = el('btn'); b.classList.add('arm'); b._label = '';
      await p.ctx.trustNow(b);
    });
    check('webui trust-now, ' + what + ': ' + type + ' toast', p.toasts.length > 0 && p.toasts[0][0] === type && p.toasts[0][1] === ans);
  }

  // Restart SystemUI with the answer of the real bp.sh (on a fake /data whose pidof names PID, or
  // no process): SystemUI stopped (a sleep of this test) shows the done line; no SystemUI shows
  // the failure line as an error
  const path = require('path'), os = require('os'), { spawn } = require('child_process');
  const repo = path.resolve(path.dirname(process.argv[2]), '..');
  // the shell of the module scripts as in tests/run.sh; BP_TEST_SH can be two words ("/path/busybox ash")
  const [shell, ...shellArgs] = (process.env.BP_TEST_SH || 'sh').split(' ').filter(Boolean);
  function realBp(args, pid, prep) {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'bp-webui-'));
    try {
      if (prep) prep(root);
      fs.mkdirSync(path.join(root, 'bin'));
      fs.writeFileSync(path.join(root, 'bin', 'pidof'), '#!/bin/sh\n[ "$1" = com.android.systemui ] || exit 1\n' + (pid ? 'echo ' + pid + '\n' : 'exit 1\n'), { mode: 0o755 });
      const env = Object.assign({}, process.env, { BP_ROOT: root, PATH: path.join(root, 'bin') + ':' + process.env.PATH });
      try { return execFileSync(shell, shellArgs.concat(path.join(repo, 'bp.sh'), args), { env, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }); }
      catch (e) { return String(e.stdout || '') + String(e.stderr || ''); }
    } finally { fs.rmSync(root, { recursive: true, force: true }); }
  }
  const ui = spawn('sleep', ['30'], { stdio: 'ignore' });
  ui.unref();
  const uiEnd = new Promise((r) => ui.on('exit', (code, sig) => r(sig)));
  for (const [what, pid, type, shown] of [['SystemUI running', ui.pid, 'ok', 'SystemUI restarted.'],
    ['no SystemUI', 0, 'err', 'Could not restart SystemUI (not running or kill refused)']]) {
    const ans = realBp(['restart-systemui'], pid);
    p = await run('restart-real-' + what, { 'restart-systemui': ans, status: STATUS, modules: '', scripts: '' }, async (p) => {
      const b = el('btn'); b.classList.add('arm'); b._label = '';
      await p.ctx.restartUi(b);
    });
    check('webui restart SystemUI, real bp.sh, ' + what + ': ' + type + ' toast', p.toasts.length > 0 && p.toasts[0][0] === type && p.toasts[0][1] === shown);
  }
  check('webui restart SystemUI, real bp.sh, SystemUI running: SystemUI stopped',
    (await Promise.race([uiEnd, new Promise((r) => setTimeout(() => r('alive'), 2000))])) === 'SIGTERM');

  // Trust now with the answer of the real bp.sh on a fake /data with no record of this boot: its refusal
  // shows as an error
  const trustAns = realBp(['trust-now'], 0);
  p = await run('trust-real-no-record', { 'trust-now': trustAns, status: STATUS, modules: '', scripts: '' }, async (p) => {
    const b = el('btn'); b.classList.add('arm'); b._label = '';
    await p.ctx.trustNow(b);
  });
  check('webui trust-now, real bp.sh, no record of this boot: err toast with the refusal', p.toasts.length > 0 && p.toasts[0][0] === 'err' &&
    p.toasts[0][1] === 'No record of what runs in this boot. Reboot, then trust the setup.');

  // the status bar for each state bp.sh status reports, and its second line; the time left while
  // learning is an estimate and not checked (null), only the line once that time has passed
  const STATES = [
    ['gave up', 'gaveup=1\nrescue_items=0\nboot_completed=1\ntrusted=1\n', 'Gave up', 'the boot problem is not caused by modules'],
    ['rescue waiting', 'gaveup=0\nrescue_items=2\nrescue_time=1700000000\nrescue_level=1\nboot_completed=1\ntrusted=1\n', 'Rescued - 2 items disabled', 'restore them or keep them disabled below'],
    ['booting', 'gaveup=0\nrescue_items=0\nboot_completed=\nattempts=2\nmax_attempts=3\ntrusted=1\n', 'Booting…', 'attempt 2 of 3'],
    ['trusted', 'gaveup=0\nrescue_items=0\nboot_completed=1\ntrusted=1\ntrusted_time=1699999000\n', 'Protected', 'setup trusted 16m ago'],
    ['learning', 'gaveup=0\nrescue_items=0\nboot_completed=1\ntrusted=0\nuptime=60\ntrust_minutes=10\n', 'Learning your setup', null],
    ['learning, trust time passed', 'gaveup=0\nrescue_items=0\nboot_completed=1\ntrusted=0\nuptime=700\ntrust_minutes=10\n', 'Learning your setup', 'trusting soon'],
  ];
  for (const [what, st, text, meta] of STATES) {
    p = await run('status-' + what, { status: 'now=1700000000\nversion=v1\n' + st, 'rescue-list': 'module:example_mod\n' }, async (p) => { await p.ctx.loadStatus(); });
    check('webui status ' + what + ': shows ' + text, p.els.statusText.textContent === text);
    if (meta !== null) check('webui status ' + what + ': second line ' + meta, p.els.statusMeta.textContent === meta);
  }

  // a line logged before the clock was set shows "early boot" for its time; so does the rescue box for a
  // rescue time from before the clock was set (service.sh replaces it once the boot completed)
  p = await run('log-early', { log: '(clock not set)     [post-fs-data] RESCUE level 2 - reason: example\n' }, async (p) => { await p.ctx.loadLog(); });
  check('webui log line before the clock is set: time shown as early boot', String(p.els.logBody.innerHTML) ===
    '<span class="log-line bad"><span class="ts">early boot post-fs-data</span> RESCUE level 2 - reason: example</span>');
  p = await run('rescue-early', { 'rescue-list': 'module:example_mod\n' }, async (p) => {
    await p.ctx.renderRescue({ rescue_items: '1', rescue_time: '6', rescue_level: '2', rescue_reason: 'example' });
  });
  check('webui rescue before the clock is set: when shows early boot', String(p.els.rescueMeta.innerHTML).startsWith('<b>when</b>early boot<br>'));

  // the Modules tab: the badge for each state bp.sh modules and scripts print (column 4), and the
  // Never disable flag (column 5) as a switched-on toggle with its own badge
  const BADGE = [
    ['self', 'PROTECTOR', 'teal'], ['trusted', 'TRUSTED', 'ok'], ['learning', 'LEARNING', 'dim'], ['new', 'NEW', 'warn'],
    ['changed', 'UPDATED', 'warn'], ['pending', 'REBOOT PENDING', 'purple'], ['disabled', 'DISABLED', 'dim'],
    ['rescued', 'DISABLED BY RESCUE', 'bad'], ['removing', 'REMOVING', 'dim'],
  ];
  const mods = BADGE.map(([st]) => 'example_' + st + '\tExample ' + st + '\tv1\t' + st + '\t' + (st === 'trusted' ? 1 : 0)).join('\n') + '\n';
  const scrs = [['off', 'NOT EXECUTABLE', 'dim'], ['rescued', 'DISABLED BY RESCUE', 'bad'], ['trusted', 'TRUSTED', 'ok']]
    .map(([st]) => 'service.d\texample_' + st + '.sh\t/data/adb/service.d/example_' + st + '.sh\t' + st + '\t0').join('\n') + '\n';
  p = await run('modules-badges', { modules: mods, scripts: scrs }, async (p) => { await p.ctx.loadModules(); });
  const cards = String(p.els.modules.innerHTML).split('<div class="card ').slice(1);
  for (const [st, label, cls] of BADGE) {
    const c = cards.find((x) => x.includes('>Example ' + st + '<')) || '';
    check('webui module ' + st + ': badge ' + label, c.includes('<span class="badge ' + cls + '">' + label + '</span>'));
  }
  const kept = cards.find((x) => x.includes('>Example trusted<')) || '';
  check('webui module with Never disable: switch on, KEPT ON RESCUE badge', kept.includes('checked data-kind="module" data-key="example_trusted"') && kept.includes('KEPT ON RESCUE'));
  check('webui module without Never disable: switch off, no KEPT ON RESCUE badge', cards.filter((x) => x.includes('KEPT ON RESCUE')).length === 1);
  const scards = String(p.els.scripts.innerHTML).split('<div class="card ').slice(1);
  for (const [st, label, cls] of [['off', 'NOT EXECUTABLE', 'dim'], ['rescued', 'DISABLED BY RESCUE', 'bad'], ['trusted', 'TRUSTED', 'ok']]) {
    const c = scards.find((x) => x.includes('>example_' + st + '.sh<')) || '';
    check('webui script ' + st + ': badge ' + label, c.includes('<span class="badge ' + cls + '">' + label + '</span>'));
  }
  check('webui module list: rescued first, then new and updated', cards.length === 9 && /Example rescued/.test(cards[0]) && /Example new/.test(cards[1]) && /Example changed/.test(cards[2]));

  // the card of each state: its class (with st-keep for Never disable, not on what needs a look) and the icon colour
  const COLOUR = { self: 'teal', trusted: 'teal', new: 'amber', changed: 'amber', pending: 'purple', rescued: 'red' };
  const KEEPS = ['trusted', 'learning', 'pending', 'disabled', 'removing', 'self', 'off'];
  for (const st of BADGE.map((x) => x[0]).concat('off')) {
    const seen = [];
    for (const allow of ['0', '1']) {
      const kind = st === 'off' ? 'scripts' : 'modules';
      const row = (st === 'off' ? 'service.d\texample.sh\t/data/adb/service.d/example.sh\t' : 'example_mod\tExample\tv1\t') + st + '\t' + allow + '\n';
      p = await run('card-' + st, { modules: '', scripts: '', [kind]: row }, async (p) => { await p.ctx.loadModules(); });
      const t = parseHtml(String(p.els[kind].innerHTML)).tags;
      seen.push(t[0].attrs.class.trim() + ' / ' + t.find((x) => x.name === 'svg').attrs.stroke);
    }
    const colour = 'var(--' + (COLOUR[st] || 'text-dim') + ')';
    check('webui card ' + st + ': class and icon colour, with and without Never disable',
      seen[0] === 'card st-' + st + ' / ' + colour && seen[1] === 'card st-' + st + (KEEPS.includes(st) ? ' st-keep' : '') + ' / ' + colour);
  }

  // a state the page does not know shows as its own text in a dim badge
  p = await run('state-unknown', { modules: 'example_mod\tExample\tv1\texample state\t0\n', scripts: '' }, async (p) => { await p.ctx.loadModules(); });
  check('webui module with an unknown state: dim badge with its text', String(p.els.modules.innerHTML).includes('<span class="badge dim">EXAMPLE STATE</span>'));

  // markup in any column is text: the card has the same tags and attributes as with plain text there,
  // and shows the column as it stands (an unknown state in capitals)
  const MARKUP = ['"><img src=x onerror=\'ksu.exec("example")\'>', 'x" onclick="ksu.exec(1)" y=\'', '<b>example</b> &lt;i&gt; &amp;'];
  const COLUMNS = [
    ['modules', 'module', ['example_mod', 'Example', 'v1', 'example', '0'], ['id', 'name', 'version', 'state', 'never disable'], [0, 1, 2, 3]],
    ['scripts', 'script', ['service.d', 'example.sh', '/data/adb/service.d/example.sh', 'example', '0'], ['folder', 'name', 'path', 'state', 'never disable'], [0, 1, 3]],
  ];
  for (const [list, kind, plain, names, shown] of COLUMNS) {
    const draw = async (row) => {
      const p = await run('markup', { modules: '', scripts: '', [list]: row.join('\t') + '\n' }, async (p) => { await p.ctx.loadModules(); });
      return parseHtml(String(p.els[list].innerHTML));
    };
    const want = (await draw(plain)).shape;
    for (let i = 0; i < plain.length; i++) {
      let good = want !== '';
      for (const m of MARKUP) {
        const h = await draw(plain.map((v, n) => (n === i ? m : v)));
        good = good && h.shape === want && (!shown.includes(i) || h.text.includes(i === 3 ? m.toUpperCase() : m));
      }
      check('webui ' + kind + ', markup in the ' + names[i] + ' column: shown as text only', good);
    }
  }

  // the lists of the real bp.sh with a script whose file name holds tabs, a state and markup: one card,
  // with the state the script has
  const evil = 'example\tp\ttrusted\t1\t"><img src=x onerror=\'ksu.exec("example")\'>';
  const evilList = realBp(['scripts'], 0, (root) => {
    const adb = path.join(root, 'data/adb');
    fs.mkdirSync(path.join(adb, 'service.d'), { recursive: true });
    fs.mkdirSync(path.join(adb, 'bootloop-protector/state'), { recursive: true });
    fs.writeFileSync(path.join(adb, 'bootloop-protector/state/baseline'), 'module:example_old 1\n');
    fs.writeFileSync(path.join(adb, 'service.d', evil), '#!/system/bin/sh\n', { mode: 0o755 });
  });
  p = await run('script-real-tab', { modules: '', scripts: evilList }, async (p) => { await p.ctx.loadModules(); });
  const evilCard = parseHtml(String(p.els.scripts.innerHTML));
  const badges = String(p.els.scripts.innerHTML).match(/<span class="badge [^<]*<\/span>/g) || [];
  check('webui script, real bp.sh, tabs and markup in the file name: one card with the badge NEW, no tag from the name',
    badges.join() === '<span class="badge warn">NEW</span>' && !evilCard.tags.some((t) => t.name === 'img') && evilCard.text.includes('<img src=x'));

  // the switch of a script sends the name that is on its card, whatever characters it has
  const NAME = 'it\'s "example" & <b> 100% \\ ü.sh';
  p = await run('toggle-script', { 'allow-script': 'ok\n', modules: '', scripts: 'service.d\t' + NAME + '\t/data/adb/service.d/' + NAME + '\tnew\t0\n' }, async (p) => {
    await p.ctx.loadModules();
    const sent = [], orig = p.ctx.bp;
    p.ctx.bp = (a, ms) => { sent.push(String(a)); return orig(a, ms); };
    const input = parseHtml(String(p.els.scripts.innerHTML)).tags.find((t) => t.name === 'input');
    const c = el('card'), box = el('box');
    box.checked = true; box.dataset = { kind: input.attrs['data-kind'], key: input.attrs['data-key'] }; box.closest = () => c;
    p.sent = sent;
    await p.ctx.toggleAllow(box);
  });
  check('webui Never disable of a script: sends allow-script with the name of its card', (p.sent || [])[0] === "allow-script '" + NAME.replace(/'/g, "'\\''") + "' 1" &&
    p.toasts.length === 1 && p.toasts[0][1] === NAME + ' will never be disabled');

  // the success answers of the Never disable switch, save log and copy log
  for (const [on, shown] of [[true, 'example_mod will never be disabled'], [false, 'example_mod can be disabled by a rescue']]) {
    p = await run('toggle-ok', { 'allow-module': 'ok\n', modules: 'example_mod\tExample\tv1\tnew\t0\n', scripts: '' }, async (p) => {
      const sent = [], orig = p.ctx.bp;
      p.ctx.bp = (a, ms) => { sent.push(String(a)); return orig(a, ms); };
      const c = el('card'), box = el('box');
      box.checked = on; box.dataset = { kind: 'module', key: 'example_mod' }; box.closest = () => c;
      p.box = box; p.sent = sent;
      await p.ctx.toggleAllow(box);
    });
    check('webui Never disable ' + (on ? 'on' : 'off') + ', ok: switch kept, ok toast, module list read again',
      p.box.checked === on && p.toasts.length === 1 && p.toasts[0][0] === 'ok' && p.toasts[0][1] === shown &&
      p.sent[0] === "allow-module 'example_mod' " + (on ? 1 : 0) && p.sent.includes('modules'));
  }
  for (const [what, ans, type] of [['saved', 'Saved to Download/bootloop-protector-20260101-100000-0a1b2c3d.log', 'ok'], ['refused', 'Download folder not found', 'err']]) {
    p = await run('save-log-' + what, { 'save-log': ans + '\n' }, async (p) => { await p.ctx.saveLog(el('btn')); });
    check('webui save log, ' + what + ': ' + type + ' toast with the answer', p.toasts.length === 1 && p.toasts[0][0] === type && p.toasts[0][1] === ans);
  }
  for (const [what, log, copied, type, shown] of [['copied', 'a\nb\nc\n', true, 'ok', 'Log copied (3 lines)'],
    ['copy refused', 'a\nb\nc\n', false, 'err', 'Copy failed - use save instead'], ['empty log', '\n', true, 'err', 'The log is empty']]) {
    p = await run('copy-log-' + what, { log }, async (p) => {
      p.ctx.document.execCommand = () => copied;
      await p.ctx.loadLog();
      await p.ctx.copyLog();
    });
    check('webui copy log, ' + what + ': ' + type + ' toast', p.toasts.length === 1 && p.toasts[0][0] === type && p.toasts[0][1] === shown);
  }

  // ── the root bridge: the page's own ksu.exec handling, sh() and detectExecMode, not stubbed ──
  // bridgePage(KSU): a fresh page whose global ksu is KSU, with a clock the test moves (advance)
  function bridgePage(ksu) {
    const q = []; let now = 0, seq = 0;
    const els = {};
    const ctx = {
      console, Promise, Date, String, Math, JSON, Error, Uint8Array, TextDecoder, atob,
      window: {}, sessionStorage: { getItem: () => null, setItem() {} }, navigator: {}, history: {}, location: {},
      setTimeout: (f, ms) => { q.push({ id: ++seq, f, at: now + (ms || 0) }); return seq; },
      clearTimeout: (id) => { const i = q.findIndex((t) => t.id === id); if (i >= 0) q.splice(i, 1); },
      setInterval: () => 0,
      document: {
        hidden: false, body: el('body'),
        getElementById: (id) => (els[id] = els[id] || el(id)),
        querySelectorAll: () => [], addEventListener() {}, createElement: () => el('x'),
      },
    };
    if (ksu) ctx.ksu = ksu;
    vm.createContext(ctx);
    vm.runInContext(code, ctx);
    const flush = async () => { for (let i = 0; i < 10; i++) await new Promise((r) => setImmediate(r)); };
    async function advance(ms) {
      const end = now + ms;
      for (;;) {
        await flush();
        q.sort((a, b) => a.at - b.at || a.id - b.id);
        if (!q.length || q[0].at > end) break;
        const t = q.shift(); now = t.at; t.f();
      }
      now = end; await flush();
    }
    // settle(PROMISE): its outcome once it settles ({ v } or { e }), read after advance
    const settle = (pr) => { const o = {}; pr.then((v) => { o.v = v; o.done = true; }, (e) => { o.e = e; o.done = true; }); return o; };
    const callbacks = () => Object.keys(ctx.window).filter((k) => /^__bp_cb_/.test(k));
    return { ctx, els, advance, settle, callbacks };
  }
  // the root manager runs the command in a shell and calls the named callback a moment later
  const realSh = (cmd) => execFileSync('sh', ['-c', cmd], { encoding: 'utf8' });
  function callbackKsu(opts) {
    const o = opts || {}, calls = [];
    return { calls, exec(cmd, options, cb) {
      calls.push(cmd);
      if (cb === undefined) { if (o.legacy) return realSh(cmd); throw new Error('example: no legacy form'); }
      if (o.noCallback) throw new Error('example: no callback form');
      if (o.lose && o.lose(calls.length, cmd)) return;
      const out = o.answer ? o.answer(cmd) : realSh(cmd);
      setImmediate(() => b.ctx.window[cb](0, out, ''));
    } };
  }
  let b;
  const TEXT = "printf 'Модуль ✓\\nexample line 2\\n'; echo 'example error' >&2";
  b = bridgePage(callbackKsu());
  b.ctx.EXEC_MODE = 'callback';
  let r = b.settle(b.ctx.sh(TEXT, 5000));
  await b.advance(0);
  check('webui bridge: sh() returns a multi-line UTF-8 answer whole, stderr folded in after stdout', r.v === 'Модуль ✓\nexample line 2\nexample error\n');
  check('webui bridge: the answer\'s callback is removed once it answered', b.callbacks().length === 0);
  r = b.settle(b.ctx.sh('true', 5000));
  await b.advance(0);
  check('webui bridge: sh() with an empty answer gives an empty text', r.v === '');
  b = bridgePage(callbackKsu({ answer: () => '%%% not base64 %%%' }));
  b.ctx.EXEC_MODE = 'callback';
  r = b.settle(b.ctx.sh('true', 5000));
  await b.advance(0);
  check('webui bridge: sh() with an answer that is not base64 gives an empty text', r.v === '');

  b = bridgePage(callbackKsu({ lose: () => true }));
  b.ctx.EXEC_MODE = 'callback';
  r = b.settle(b.ctx.sh('true', 5000));
  await b.advance(4999);
  const early = !r.done;
  await b.advance(1);
  check('webui bridge: a lost answer rejects with exec timeout at the given time, callback removed',
    early && r.e && r.e.message === 'exec timeout' && b.callbacks().length === 0);
  b = bridgePage(callbackKsu({ noCallback: true }));
  r = b.settle(b.ctx.callbackExec('true', 5000));
  await b.advance(0);
  check('webui bridge: ksu.exec throwing rejects with its error, callback removed', r.e && /no callback form/.test(r.e.message) && b.callbacks().length === 0);

  b = bridgePage(callbackKsu());
  r = b.settle(b.ctx.detectExecMode());
  await b.advance(0);
  check('webui bridge: the callback form is used when it answers', r.v === 'callback');
  b = bridgePage(callbackKsu({ lose: (n) => n === 1 }));
  r = b.settle(b.ctx.detectExecMode());
  await b.advance(399);
  const waiting = !r.done;
  await b.advance(1);
  check('webui bridge: a first check that is never answered is asked again 400 ms later, and that answer wins', waiting && r.v === 'callback');
  b = bridgePage(callbackKsu({ noCallback: true, legacy: true }));
  r = b.settle(b.ctx.detectExecMode());
  await b.advance(0);
  check('webui bridge: without the callback form the one-argument form is used', r.v === 'legacy');
  b.ctx.EXEC_MODE = 'legacy';
  r = b.settle(b.ctx.sh(TEXT));
  await b.advance(0);
  check('webui bridge: sh() decodes the answer of the one-argument form too', r.v === 'Модуль ✓\nexample line 2\nexample error\n');

  b = bridgePage(callbackKsu({ lose: () => true }));
  r = b.settle(b.ctx.init());
  await b.advance(21999);
  const pending = !r.done;
  await b.advance(1);
  check('webui start, no answer from the root shell at all: after 22 s the page says the root shell is unavailable',
    pending && r.done && /Root shell unavailable: root shell unavailable/.test(b.ctx.document.body.innerHTML));
  b = bridgePage(null);
  r = b.settle(b.ctx.init());
  await b.advance(0);
  check('webui start without a root bridge: the page says so', r.done && /No root bridge found\./.test(b.ctx.document.body.innerHTML));

  process.exit(failed ? 1 : 0);
})();

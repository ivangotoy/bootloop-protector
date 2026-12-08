// WebUI script of webroot/index.html under node, with a fake page and a fake bp.sh.
//   node tests/webui.js webroot/index.html      (tests/run.sh calls it; prints ok/FAIL lines)
// Covers what the user sees when a bp.sh call fails: the root bridge throws or the
// command does not answer in time (the promise rejects).
'use strict';
const fs = require('fs');
const vm = require('vm');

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
  ];
  p = await run('log-colours', { log: LINES.map((x) => '2026-01-01 10:00:00 ' + x[1]).join('\n') + '\n' }, async (p) => { await p.ctx.loadLog(); });
  const body = String((p.els.logBody || {}).innerHTML);
  for (const [cls, line] of LINES) {
    const text = line.slice(line.indexOf(']') + 1);
    check('webui log line coloured ' + cls + ':' + text, body.includes('<span class="log-line ' + cls + '"><span class="ts">01-01 10:00:00 ' + line.slice(1, line.indexOf(']')) + '</span>' + text + '</span>'));
  }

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

  // the status bar for each state bp.sh status reports
  const STATES = [
    ['gave up', 'gaveup=1\nrescue_items=0\nboot_completed=1\ntrusted=1\n', 'Gave up'],
    ['rescue waiting', 'gaveup=0\nrescue_items=2\nrescue_time=1700000000\nrescue_level=1\nboot_completed=1\ntrusted=1\n', 'Rescued - 2 items disabled'],
    ['booting', 'gaveup=0\nrescue_items=0\nboot_completed=\nattempts=2\nmax_attempts=3\ntrusted=1\n', 'Booting…'],
    ['trusted', 'gaveup=0\nrescue_items=0\nboot_completed=1\ntrusted=1\ntrusted_time=1699999000\n', 'Protected'],
    ['learning', 'gaveup=0\nrescue_items=0\nboot_completed=1\ntrusted=0\nuptime=60\ntrust_minutes=10\n', 'Learning your setup'],
  ];
  for (const [what, st, text] of STATES) {
    p = await run('status-' + what, { status: 'now=1700000000\nversion=v1\n' + st, 'rescue-list': 'module:example_mod\n' }, async (p) => { await p.ctx.loadStatus(); });
    check('webui status ' + what + ': shows ' + text, p.els.statusText.textContent === text);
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

  process.exit(failed ? 1 : 0);
})();

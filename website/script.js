// System-first Light/Dark mode toggle with organic Ink-Drop View Transition
const colorMeta = document.querySelector('meta[name="color-scheme"]');
const themeToggle = document.getElementById('theme-toggle');
const systemDarkMQ = window.matchMedia('(prefers-color-scheme: dark)');
const prefersReducedThemeMotion = window.matchMedia('(prefers-reduced-motion: reduce)');
let activeInkTransition = null;

function currentRenderedScheme() {
  const stored = colorMeta?.content;
  if (stored === 'dark' || stored === 'light') return stored;
  return systemDarkMQ.matches ? 'dark' : 'light';
}

function applyScheme(value) {
  if (colorMeta) colorMeta.content = value ?? 'light dark';
}

function persistAndApplyScheme(next) {
  const sys = systemDarkMQ.matches ? 'dark' : 'light';
  try {
    if (next === sys) {
      localStorage.removeItem('color-scheme');
      applyScheme(null);
    } else {
      localStorage.setItem('color-scheme', next);
      applyScheme(next);
    }
  } catch {
    applyScheme(next === sys ? null : next);
  }
}

function spawnInkSplash(inkColor) {
  const layer = document.createElement('div');
  layer.className = 'ink-splash-layer';
  layer.style.setProperty('--ink-drop-color', inkColor);

  const drop = document.createElement('span');
  drop.className = 'ink-droplet';
  layer.appendChild(drop);

  const pool = document.createElement('span');
  pool.className = 'ink-impact-pool';
  layer.appendChild(pool);

  // Dual counter-rotating wet ink-edge rings for dramatic organic spread
  const blotPath =
    'M100 8 C117 4,127 20,143 22 C161 24,182 22,186 40 C190 58,175 73,186 89 C196 105,197 125,183 139 C170 153,168 172,150 179 C133 186,118 176,101 189 C84 199,67 190,54 178 C40 166,22 167,16 149 C9 131,24 115,15 99 C7 83,3 63,16 49 C29 34,39 18,57 13 C73 8,84 12,100 8 Z';

  [
    { cls: 'ink-ring-svg', width: '4.5', stroke: inkColor },
    { cls: 'ink-ring-svg ink-ring-svg-echo', width: '2.4', stroke: '#a855f7' }
  ].forEach(({ cls, width, stroke }) => {
    const ring = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    ring.setAttribute('viewBox', '0 0 200 200');
    ring.setAttribute('class', cls);
    const p = document.createElementNS('http://www.w3.org/2000/svg', 'path');
    p.setAttribute('d', blotPath);
    p.setAttribute('fill', 'none');
    p.setAttribute('stroke', stroke);
    p.setAttribute('stroke-width', width);
    ring.appendChild(p);
    layer.appendChild(ring);
  });

  // 24 varied ink droplets bursting outward on impact
  const speckCount = 24;
  for (let i = 0; i < speckCount; i++) {
    const speck = document.createElement('span');
    speck.className = 'ink-speck';
    const angle = (Math.PI * 2 * i) / speckCount + (Math.random() - 0.5) * 0.45;
    const dist = 110 + Math.random() * 290;
    const size = i % 3 === 0 ? 12 + Math.random() * 14 : 5 + Math.random() * 8;
    speck.style.inlineSize = `${size.toFixed(1)}px`;
    speck.style.blockSize = `${size.toFixed(1)}px`;
    speck.style.setProperty('--dx', `${(Math.cos(angle) * dist).toFixed(1)}px`);
    speck.style.setProperty('--dy', `${(Math.sin(angle) * dist).toFixed(1)}px`);
    speck.style.animationDelay = `${(410 + Math.random() * 140).toFixed(0)}ms`;
    layer.appendChild(speck);
  }

  document.body.appendChild(layer);
  setTimeout(() => layer.remove(), 2700);
}

themeToggle?.addEventListener('click', () => {
  const next = currentRenderedScheme() === 'dark' ? 'light' : 'dark';

  // Fallback or reduced motion: swap instantly without bloom animation
  if (!document.startViewTransition || prefersReducedThemeMotion.matches) {
    persistAndApplyScheme(next);
    return;
  }

  // Avoid overlapping transitions on rapid taps
  if (activeInkTransition) {
    activeInkTransition.skipTransition?.();
  }

  const inkColor = next === 'dark' ? '#0a0c10' : '#f6f6f4';
  const root = document.documentElement;
  root.classList.add('ink-active');

  // Step 1 (0–430ms): Chunky droplet falls from high above and pools on impact
  spawnInkSplash(inkColor);

  // Step 2 (430–2480ms): Organic scalloped ink blot hesitates, pools, then floods across the screen
  setTimeout(() => {
    const transition = document.startViewTransition(() => {
      persistAndApplyScheme(next);
    });
    activeInkTransition = transition;

    transition.finished.finally(() => {
      if (activeInkTransition === transition) activeInkTransition = null;
      root.classList.remove('ink-active');
    });
  }, 430);
});

window.addEventListener('storage', (e) => {
  if (e.key === 'color-scheme') {
    applyScheme(e.newValue === 'light' || e.newValue === 'dark' ? e.newValue : null);
  }
});

// Full-Viewport Seamless Hero Grid (plenty of big borderless tiles, top-to-bottom wipe + pointer trail)
const heroSection = document.getElementById('top');
const heroGrid = document.getElementById('hero-bg-grid');
const prefersReducedMotion = window.matchMedia('(prefers-reduced-motion: reduce)').matches;

if (heroSection && heroGrid) {
  let cells = [];
  const cellTimers = new WeakMap();
  let ambientTimer = null;

  function buildGrid() {
    const isMobile = window.innerWidth <= 860;
    const cols = isMobile ? 6 : 12;
    const rows = isMobile ? 8 : 7;
    heroGrid.style.setProperty('--cols', String(cols));
    heroGrid.style.setProperty('--rows', String(rows));
    heroGrid.textContent = '';
    cells = [];

    for (let r = 0; r < rows; r++) {
      for (let c = 0; c < cols; c++) {
        const cell = document.createElement('div');
        cell.className = 'sg-cell';
        const fill = document.createElement('span');
        fill.className = 'sg-fill';
        cell.appendChild(fill);
        cell.dataset.row = String(r);
        cell.dataset.col = String(c);
        cell.dataset.tone = String((r + c) % 4);
        // Mark whether this tile falls inside the active right-side diagonal stepped field on desktop
        const minCol = isMobile ? 0 : Math.max(0, Math.floor((rows - 1 - r) * 0.65) + 4);
        cell.dataset.active = c >= minCol ? '1' : '0';
        heroGrid.appendChild(cell);
        cells.push(cell);
      }
    }
  }

  function lightCell(cell, holdMs = 2200, tone = null) {
    if (!cell) return;
    if (tone !== null) cell.dataset.tone = String(tone);
    clearTimeout(cellTimers.get(cell));
    cell.classList.remove('is-draining');
    void cell.offsetWidth;
    cell.classList.add('is-lit');

    cellTimers.set(
      cell,
      setTimeout(() => {
        cell.classList.remove('is-lit');
        cell.classList.add('is-draining');
        setTimeout(() => cell.classList.remove('is-draining'), 720);
      }, holdMs)
    );
  }

  function startAmbient() {
    clearInterval(ambientTimer);
    if (prefersReducedMotion) return;

    const pool = () => cells.filter((c) => c.dataset.active === '1' && !c.classList.contains('is-lit'));
    // Immediate welcoming cascade across the stepped right-side field
    const initial = cells.filter((c) => c.dataset.active === '1');
    for (let i = 0; i < Math.min(10, initial.length); i++) {
      const pick = initial[Math.floor(Math.random() * initial.length)];
      setTimeout(() => lightCell(pick, 2400 + Math.random() * 1400, i % 4), 120 + i * 110);
    }

    ambientTimer = setInterval(() => {
      const idle = pool();
      if (!idle.length) return;
      const batch = Math.random() > 0.45 ? 2 : 1;
      for (let i = 0; i < batch && idle.length; i++) {
        const idx = Math.floor(Math.random() * idle.length);
        const [pick] = idle.splice(idx, 1);
        lightCell(pick, 2000 + Math.random() * 1800, Math.floor(Math.random() * 4));
      }
    }, 520);
  }

  buildGrid();
  startAmbient();

  let resizeTimer = null;
  window.addEventListener('resize', () => {
    clearTimeout(resizeTimer);
    resizeTimer = setTimeout(() => {
      buildGrid();
      startAmbient();
    }, 180);
  });

  // Pointer trail listens on the whole hero so hovering anywhere lights the underlying cell
  let lastHovered = null;
  let pointerTone = 0;
  const handleTrail = (clientX, clientY) => {
    const el = document.elementFromPoint(clientX, clientY);
    const cell = el?.closest('.sg-cell');
    if (cell && cell !== lastHovered && heroGrid.contains(cell)) {
      lastHovered = cell;
      pointerTone = (pointerTone + 1) % 4;
      lightCell(cell, 1750, pointerTone);
    } else if (!cell) {
      lastHovered = null;
    }
  };

  heroSection.addEventListener('pointermove', (e) => handleTrail(e.clientX, e.clientY));
  heroSection.addEventListener('pointerdown', (e) => {
    lastHovered = null;
    handleTrail(e.clientX, e.clientY);
  });
  heroSection.addEventListener('pointerleave', () => {
    lastHovered = null;
  });
}

// Header hairline on scroll
const header = document.getElementById('site-header');
if (header) {
  const onScroll = () => header.classList.toggle('is-scrolled', window.scrollY > 6);
  onScroll();
  window.addEventListener('scroll', onScroll, { passive: true });
}

// Unified Copy Buttons (Invoker Commands + progressive fallback + VoiceOver dedupe)
const copyTimers = new WeakMap();
let lastAnnouncement = '';

function legacyCopy(text) {
  const prev = document.activeElement;
  const field = Object.assign(document.createElement('textarea'), { value: text });
  field.setAttribute('readonly', '');
  field.style.cssText = 'position:fixed;inset-block-start:0;opacity:0';
  document.body.append(field);
  field.select();
  try {
    return document.execCommand('copy');
  } finally {
    field.remove();
    prev?.focus({ preventScroll: true });
  }
}

function reportCopy(button, ok) {
  const tip = button.nextElementSibling;
  const label = button.querySelector('.copy-label');
  const original = label ? (label.dataset.original ||= label.textContent) : null;

  clearTimeout(copyTimers.get(button));
  button.removeAttribute('data-copied');
  button.removeAttribute('data-failed');

  let message = ok ? 'Copied' : 'Copy failed';
  if (message === lastAnnouncement) message += '\u00A0';
  lastAnnouncement = message;

  if (tip) tip.textContent = '';
  void button.offsetWidth;
  button.setAttribute(ok ? 'data-copied' : 'data-failed', '');
  if (label) label.textContent = ok ? 'Copied' : 'Copy failed';
  if (tip) requestAnimationFrame(() => (tip.textContent = message));

  copyTimers.set(
    button,
    setTimeout(() => {
      button.removeAttribute('data-copied');
      button.removeAttribute('data-failed');
      if (label && original) label.textContent = original;
      if (tip) tip.textContent = '';
    }, 2000)
  );
}

async function copyFromTarget(button, target) {
  const text = button.dataset.copyText
    ? button.dataset.copyText
    : target.matches('input, textarea')
      ? target.value
      : (target.innerText || target.textContent || '').trim();
  if (!text) return;
  try {
    await navigator.clipboard.writeText(text);
    reportCopy(button, true);
  } catch {
    reportCopy(button, legacyCopy(text));
  }
}

if ('CommandEvent' in window) {
  document.addEventListener(
    'command',
    (e) => {
      if (e.command === '--copy') copyFromTarget(e.source, e.target);
    },
    true
  );
} else {
  document.addEventListener('click', (e) => {
    if (e.defaultPrevented) return;
    const btn = e.target.closest('button[command="--copy"]');
    if (!btn) return;
    const target = document.getElementById(btn.getAttribute('commandfor'));
    if (target) copyFromTarget(btn, target);
  });
}

// Scroll-presented 3D entrance choreography for MacBook Pro & iPhone Pro (pinned runway)
const prefersReduced = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
const stageRunway = document.getElementById('stage-runway');
const stage = document.getElementById('hardware-stage');
const hwLeft = document.getElementById('hw-left');
const hwPhone = document.getElementById('hw-phone');
const linkRibbon = stage?.querySelector('.link-ribbon');

if (stageRunway && stage && hwLeft && hwPhone && !prefersReduced) {
  let targetProgress = 0;
  let currentProgress = 0;
  let rafId = null;

  hwLeft.style.transformOrigin = 'center bottom';
  hwPhone.style.transformOrigin = 'center bottom';

  const computeTarget = () => {
    const r = stageRunway.getBoundingClientRect();
    const vh = window.innerHeight;
    // Scroll range begins once the runway enters the viewport and stays pinned until near its end
    const totalTravel = Math.max(r.height - vh * 0.78, vh * 0.65);
    const traveled = Math.max(0, 58 - r.top);
    // Start animating gently just before pinning so the entrance is alive right out of the Hero
    const leadIn = vh * 0.28;
    const raw = (traveled + Math.min(Math.max(vh * 0.9 - r.top, 0), leadIn)) / (totalTravel + leadIn);
    return Math.min(Math.max(raw, 0), 1);
  };

  const applyTransforms = (progress) => {
    const mobile = window.innerWidth <= 860;
    // Gentle power curve spreads movement evenly across the entire pinned scroll
    const macEase = 1 - Math.pow(1 - progress, 1.35);
    const phRaw = Math.min(Math.max((progress - 0.18) / 0.82, 0), 1);
    const phEase = 1 - Math.pow(1 - phRaw, 1.35);
    const ribRaw = Math.min(Math.max((progress - 0.62) / 0.38, 0), 1);
    const ribEase = 1 - Math.pow(1 - ribRaw, 1.6);

    if (mobile) {
      const macY = (1 - macEase) * 44;
      const macRotX = (1 - macEase) * 22;
      const macScale = 0.86 + macEase * 0.14;

      const phY = (1 - phEase) * 64;
      const phRotX = (1 - phEase) * 18;
      const phScale = 0.84 + phEase * 0.16;

      hwLeft.style.transform = `perspective(850px) translate3d(0, ${macY.toFixed(1)}px, 0) rotateX(${macRotX.toFixed(2)}deg) scale(${macScale.toFixed(3)})`;
      hwPhone.style.transform = `perspective(850px) translate3d(0, ${phY.toFixed(1)}px, 0) rotateX(${phRotX.toFixed(2)}deg) scale(${phScale.toFixed(3)})`;
      hwLeft.style.opacity = (0.18 + macEase * 0.82).toFixed(3);
      hwPhone.style.opacity = (0.14 + phEase * 0.86).toFixed(3);
      if (linkRibbon) linkRibbon.style.opacity = ribEase.toFixed(3);
      return;
    }

    const macX = (1 - macEase) * -150;
    const macY = (1 - macEase) * 140;
    const macZ = (1 - macEase) * -180;
    const macRotX = (1 - macEase) * 46;
    const macRotY = (1 - macEase) * 28;
    const macRotZ = (1 - macEase) * -4;
    const macScale = 0.62 + macEase * 0.38;

    const phX = (1 - phEase) * 170;
    const phY = (1 - phEase) * 210;
    const phZ = (1 - phEase) * -140;
    const phRotX = (1 - phEase) * 34;
    const phRotY = (1 - phEase) * -42;
    const phRotZ = (1 - phEase) * 7;
    const phScale = 0.58 + phEase * 0.42;

    hwLeft.style.transform = `perspective(950px) translate3d(${macX.toFixed(1)}px, ${macY.toFixed(1)}px, ${macZ.toFixed(1)}px) rotateX(${macRotX.toFixed(2)}deg) rotateY(${macRotY.toFixed(2)}deg) rotateZ(${macRotZ.toFixed(2)}deg) scale(${macScale.toFixed(3)})`;
    hwPhone.style.transform = `perspective(950px) translate3d(${phX.toFixed(1)}px, ${phY.toFixed(1)}px, ${phZ.toFixed(1)}px) rotateX(${phRotX.toFixed(2)}deg) rotateY(${phRotY.toFixed(2)}deg) rotateZ(${phRotZ.toFixed(2)}deg) scale(${phScale.toFixed(3)})`;
    hwLeft.style.opacity = (0.12 + macEase * 0.88).toFixed(3);
    hwPhone.style.opacity = (0.08 + phEase * 0.92).toFixed(3);
    if (linkRibbon) {
      linkRibbon.style.opacity = ribEase.toFixed(3);
      linkRibbon.style.transform = `scale(${(0.88 + ribEase * 0.12).toFixed(3)})`;
    }
  };

  const animate = () => {
    const diff = targetProgress - currentProgress;
    if (Math.abs(diff) < 0.0008) {
      currentProgress = targetProgress;
      applyTransforms(currentProgress);
      rafId = null;
      return;
    }
    currentProgress += diff * 0.075;
    applyTransforms(currentProgress);
    rafId = requestAnimationFrame(animate);
  };

  const scheduleUpdate = (snap = false) => {
    targetProgress = computeTarget();
    if (snap) {
      currentProgress = targetProgress;
      applyTransforms(currentProgress);
      return;
    }
    if (rafId === null) {
      rafId = requestAnimationFrame(animate);
    }
  };

  scheduleUpdate(true);
  window.addEventListener('scroll', () => scheduleUpdate(false), { passive: true });
  window.addEventListener('resize', () => scheduleUpdate(true), { passive: true });
}

// Interactive 3-Mode Hardware Stage (Mirror · Sleep → Wake · TV Remote)
const stageModes = Array.from(document.querySelectorAll('.stage-mode-btn'));
const pad = document.getElementById('pg-trackpad');
const coach = document.getElementById('pg-coach');
const coachTitle = document.getElementById('coach-title');
const coachSub = document.getElementById('coach-sub');
const dpadCoach = document.getElementById('dpad-coach');
let coachRestoreTimer = null;
const touch = document.getElementById('pg-touch');
const coords = document.getElementById('pg-coords');
const macCursor = document.getElementById('mac-cursor');
const macRipple = document.getElementById('mac-ripple');
const macWin = document.getElementById('mac-win');
const macFeedback = document.getElementById('mac-click-feedback');
const macDisplay = document.getElementById('mac-display');
const macDisplayState = document.getElementById('mac-display-state');
const pgSub = document.getElementById('pg-sub');
const pgPersistHint = document.getElementById('pg-persist-hint');
const pgMacView = document.getElementById('pg-mac-view');
const pgTVView = document.getElementById('pg-tv-view');
const pgAwakeControls = document.getElementById('pg-awake-controls');
const pgSleepControls = document.getElementById('pg-sleep-controls');
const pgConnectBtn = document.getElementById('pg-connect-btn');
const wakeBolt = document.getElementById('ribbon-wake-bolt');
const lsDate = document.getElementById('ls-date');
const lsTime = document.getElementById('ls-time');
const ipClock = document.getElementById('ip-clock');
const tvTime = document.getElementById('tv-time');
const leftBtn = document.getElementById('pg-left');
const rightBtn = document.getElementById('pg-right');

let isAsleep = false;
let cursorPos = { x: 0.72, y: 0.66 };

function updateClocks() {
  const now = new Date();
  const timeStr = now.toLocaleTimeString(undefined, { hour: '2-digit', minute: '2-digit', hour12: false });
  if (lsDate) lsDate.textContent = now.toLocaleDateString(undefined, { weekday: 'short', day: 'numeric', month: 'short' });
  if (lsTime) lsTime.textContent = timeStr;
  if (ipClock) ipClock.textContent = timeStr;
  if (tvTime) tvTime.textContent = timeStr;
}
updateClocks();

function setStageMode(mode) {
  if (!stage) return;
  stage.dataset.mode = mode;
  stageModes.forEach((b) => {
    const active = b.dataset.stageMode === mode;
    b.classList.toggle('is-active', active);
    b.setAttribute('aria-pressed', String(active));
  });

  if (pgMacView) pgMacView.hidden = mode === 'tv';
  if (pgTVView) pgTVView.hidden = mode !== 'tv';

  if (mode === 'mirror') {
    isAsleep = false;
    stage.classList.remove('is-asleep');
    macDisplay?.classList.remove('is-asleep', 'is-locked');
    if (pgAwakeControls) pgAwakeControls.hidden = false;
    if (pgSleepControls) pgSleepControls.hidden = true;
    if (pgSub) pgSub.textContent = 'Connected · 60 fps';
    if (macDisplayState) macDisplayState.textContent = 'Awake · 1440×900';
    if (coachTitle) coachTitle.textContent = 'Slide here to steer the Mac';
    if (coachSub) coachSub.textContent = 'Tap Left / Right below to click';
    if (pgPersistHint) pgPersistHint.textContent = 'Move to steer · Left / Right to click';
    if (macFeedback) macFeedback.textContent = 'Waiting for trackpad input';
    if (coach) coach.classList.remove('is-dismissed');
  } else if (mode === 'wake') {
    updateClocks();
    isAsleep = true;
    stage.classList.add('is-asleep');
    macDisplay?.classList.remove('is-locked');
    macDisplay?.classList.add('is-asleep');
    if (pgAwakeControls) pgAwakeControls.hidden = true;
    if (pgSleepControls) pgSleepControls.hidden = false;
    if (pgSub) pgSub.textContent = 'Display asleep';
    if (macDisplayState) macDisplayState.textContent = 'Asleep';
  } else if (mode === 'tv') {
    isAsleep = false;
    stage.classList.remove('is-asleep');
    if (dpadCoach) dpadCoach.classList.remove('is-dismissed');
  }
}

stageModes.forEach((btn) => {
  btn.addEventListener('click', () => setStageMode(btn.dataset.stageMode));
});

pgConnectBtn?.addEventListener('click', () => {
  updateClocks();
  if (wakeBolt) {
    wakeBolt.classList.remove('is-firing');
    void wakeBolt.getBoundingClientRect();
    wakeBolt.classList.add('is-firing');
  }
  if (pgSub) pgSub.textContent = 'Waking display…';
  setTimeout(() => {
    isAsleep = false;
    stage?.classList.remove('is-asleep');
    macDisplay?.classList.remove('is-asleep');
    macDisplay?.classList.add('is-locked');
    if (pgAwakeControls) pgAwakeControls.hidden = false;
    if (pgSleepControls) pgSleepControls.hidden = true;
    if (pgSub) pgSub.textContent = 'Lock screen · Live';
    if (macDisplayState) macDisplayState.textContent = 'Woke to lock screen';
    if (macFeedback) macFeedback.textContent = 'Woke display automatically';
    if (coachTitle) coachTitle.textContent = 'Awake at lock screen';
    if (coachSub) coachSub.textContent = 'Click Left or Right below to open';
    if (pgPersistHint) pgPersistHint.textContent = 'Click Left / Right below to unlock';
    if (coach) coach.classList.remove('is-dismissed');
  }, 440);
});

if (pad && macCursor) {
  const hideCoach = () => {
    clearTimeout(coachRestoreTimer);
    if (coach) coach.classList.add('is-dismissed');
  };

  const scheduleCoachRestore = () => {
    clearTimeout(coachRestoreTimer);
    coachRestoreTimer = setTimeout(() => {
      if (coach) coach.classList.remove('is-dismissed');
    }, 900);
  };

  pad.addEventListener('pointermove', (e) => {
    hideCoach();
    const r = pad.getBoundingClientRect();
    const x = Math.min(Math.max((e.clientX - r.left) / r.width, 0.05), 0.94);
    const y = Math.min(Math.max((e.clientY - r.top) / r.height, 0.14), 0.84);
    cursorPos = { x, y };
    if (touch) {
      touch.style.insetInlineStart = `${(x * 100).toFixed(1)}%`;
      touch.style.insetBlockStart = `${(y * 100).toFixed(1)}%`;
    }
    macCursor.style.insetInlineStart = `${(x * 100).toFixed(1)}%`;
    macCursor.style.insetBlockStart = `${(y * 100).toFixed(1)}%`;
    const cx = Math.round(x * 1440);
    const cy = Math.round(y * 900);
    if (coords) coords.textContent = `${cx}, ${cy}`;
    if (macFeedback && !macWin?.classList.contains('is-clicked')) {
      macFeedback.textContent = `Cursor live · ${cx}, ${cy}`;
    }
  });

  pad.addEventListener('pointerdown', hideCoach);
  pad.addEventListener('pointerup', scheduleCoachRestore);
  pad.addEventListener('pointercancel', scheduleCoachRestore);

  pad.addEventListener('pointerleave', () => {
    if (coords) coords.textContent = '';
    if (macFeedback && !macDisplay?.classList.contains('is-locked')) {
      macFeedback.textContent = 'Waiting for trackpad input';
    }
    scheduleCoachRestore();
  });
}

function pulseClick(label) {
  clearTimeout(coachRestoreTimer);
  if (coach) coach.classList.add('is-dismissed');
  if (macDisplay?.classList.contains('is-locked')) {
    macDisplay.classList.remove('is-locked');
    if (pgSub) pgSub.textContent = 'Connected · 60 fps';
    if (coachTitle) coachTitle.textContent = 'Slide here to steer the Mac';
    if (coachSub) coachSub.textContent = 'Tap Left / Right below to click';
    if (pgPersistHint) pgPersistHint.textContent = 'Move to steer · Left / Right to click';
  }
  coachRestoreTimer = setTimeout(() => {
    if (coach) coach.classList.remove('is-dismissed');
  }, 1200);
  if (macRipple) {
    macRipple.style.insetInlineStart = `${(cursorPos.x * 100).toFixed(1)}%`;
    macRipple.style.insetBlockStart = `${(cursorPos.y * 100).toFixed(1)}%`;
    macRipple.classList.remove('is-pulsing');
    void macRipple.offsetWidth;
    macRipple.classList.add('is-pulsing');
  }
  if (!macWin) return;
  macWin.classList.remove('is-clicked');
  void macWin.offsetWidth;
  macWin.classList.add('is-clicked');
  if (macFeedback) macFeedback.textContent = `${label} received`;
  setTimeout(() => macWin.classList.remove('is-clicked'), 180);
}

leftBtn?.addEventListener('click', () => pulseClick('Left click'));
rightBtn?.addEventListener('click', () => pulseClick('Right click'));

// TV Remote D-pad interactive focus & red cursor glide
const tvTiles = Array.from(document.querySelectorAll('.tv-tile'));
const tvArrow = document.getElementById('tv-red-arrow');
const tvStatus = document.getElementById('tv-status-line');
let tvIndex = 1;

function selectTVTile(next) {
  if (!tvTiles.length) return;
  if (dpadCoach) dpadCoach.classList.add('is-dismissed');
  tvIndex = (next + tvTiles.length) % tvTiles.length;
  tvTiles.forEach((tile, i) => tile.classList.toggle('is-selected', i === tvIndex));
  const xPct = 11 + tvIndex * 19.5;
  if (tvArrow) {
    tvArrow.style.insetInlineStart = `${xPct}%`;
    tvArrow.style.insetBlockStart = '38%';
  }
  if (tvStatus) tvStatus.textContent = `Selected: ${tvTiles[tvIndex].dataset.name || tvTiles[tvIndex].textContent.trim()}`;
}

document.querySelectorAll('.dp-btn').forEach((btn) => {
  btn.addEventListener('click', () => {
    const dir = btn.dataset.dir;
    if (dir === 'left' || dir === 'up') selectTVTile(tvIndex - 1);
    else if (dir === 'right' || dir === 'down') selectTVTile(tvIndex + 1);
    else if (dir === 'ok' && tvStatus && tvTiles[tvIndex]) {
      if (dpadCoach) dpadCoach.classList.add('is-dismissed');
      tvStatus.textContent = `Launching ${tvTiles[tvIndex].dataset.name || tvTiles[tvIndex].textContent.trim()}…`;
    }
  });
});

// Accessible Setup Tabs (Modern Web Guidance)
document.querySelectorAll('.tabs').forEach((container) => {
  const tablist = container.querySelector('.tablist');
  const tabs = Array.from(tablist.querySelectorAll('button'));
  const panels = Array.from(container.querySelectorAll('[role="tabpanel"]'));
  const supportsFocusGroup = Object.hasOwn(HTMLElement.prototype, 'focusGroup');

  function selectTab(selected, moveFocus = false) {
    for (const tab of tabs) {
      const active = tab === selected;
      tab.setAttribute('aria-selected', String(active));
      tab.toggleAttribute('focusgroupstart', active);
      if (!supportsFocusGroup) tab.tabIndex = active ? 0 : -1;
      if (active) tab.scrollIntoView({ block: 'nearest', inline: 'nearest' });
    }
    for (const panel of panels) {
      panel.hidden = panel.getAttribute('aria-labelledby') === selected.id ? false : 'until-found';
    }
    if (moveFocus) selected.focus();
  }

  if (!supportsFocusGroup) {
    tablist.setAttribute('role', 'tablist');
    tabs.forEach((tab) => {
      tab.setAttribute('role', 'tab');
      tab.tabIndex = tab.getAttribute('aria-selected') === 'true' ? 0 : -1;
    });
  }

  tablist.addEventListener('click', (e) => {
    const tab = e.target.closest('button');
    if (tab && tabs.includes(tab)) selectTab(tab);
  });

  if (supportsFocusGroup) {
    tablist.addEventListener('focusin', (e) => {
      const tab = e.target.closest('button');
      if (tab && tabs.includes(tab) && tab.getAttribute('aria-selected') !== 'true') selectTab(tab);
    });
  } else {
    tablist.addEventListener('keydown', (e) => {
      const idx = tabs.indexOf(document.activeElement);
      if (idx === -1) return;
      let next = -1;
      if (e.key === 'ArrowRight') next = (idx + 1) % tabs.length;
      else if (e.key === 'ArrowLeft') next = (idx - 1 + tabs.length) % tabs.length;
      else if (e.key === 'Home') next = 0;
      else if (e.key === 'End') next = tabs.length - 1;
      if (next !== -1) {
        e.preventDefault();
        selectTab(tabs[next], true);
      }
    });
  }

  panels.forEach((panel) => {
    panel.addEventListener('beforematch', () => {
      const tab = document.getElementById(panel.getAttribute('aria-labelledby'));
      if (tab) selectTab(tab);
    });
  });
});

// Pinned 4-Beat Capabilities Scroll Story
const storyRunway = document.getElementById('story-runway');
const storySticky = storyRunway?.querySelector('.story-sticky');
const storyBeats = Array.from(document.querySelectorAll('.story-beat'));
const storyDots = Array.from(document.querySelectorAll('.story-dot'));
const storyFill = document.getElementById('story-fill');

if (storyRunway && storySticky && storyBeats.length && !prefersReduced) {
  let activeBeat = -1;
  let rafStory = null;

  const setActiveBeat = (idx) => {
    if (idx === activeBeat) return;
    activeBeat = idx;
    storySticky.dataset.beat = String(idx);
    storyBeats.forEach((beat, i) => {
      beat.classList.toggle('is-active', i === idx);
      beat.classList.toggle('is-past', i < idx);
      beat.classList.toggle('is-upcoming', i > idx);
      beat.setAttribute('aria-hidden', String(i !== idx));
    });
    storyDots.forEach((dot, i) => {
      const current = i === idx;
      dot.classList.toggle('is-active', current);
      dot.classList.toggle('is-visited', i < idx);
      if (current) dot.setAttribute('aria-current', 'step');
      else dot.removeAttribute('aria-current');
    });
  };

  const updateStory = () => {
    rafStory = null;
    if (window.innerHeight < 600) {
      storyBeats.forEach((beat) => beat.removeAttribute('aria-hidden'));
      return;
    }
    const r = storyRunway.getBoundingClientRect();
    const vh = window.innerHeight;
    const maxTravel = Math.max(r.height - vh + 58, 1);
    const progress = Math.min(Math.max((58 - r.top) / maxTravel, 0), 1);

    if (storyFill) {
      const mobile = window.innerWidth <= 860;
      storyFill.style.transform = mobile
        ? `scaleX(${progress.toFixed(4)})`
        : `scaleY(${progress.toFixed(4)})`;
    }

    const idx = Math.min(storyBeats.length - 1, Math.floor(progress * storyBeats.length));
    setActiveBeat(idx);
  };

  const scheduleStory = () => {
    if (rafStory === null) rafStory = requestAnimationFrame(updateStory);
  };

  storyDots.forEach((dot) => {
    dot.addEventListener('click', () => {
      const idx = Number(dot.dataset.storyJump);
      if (!Number.isFinite(idx)) return;
      const r = storyRunway.getBoundingClientRect();
      const runwayTop = window.scrollY + r.top;
      const maxTravel = Math.max(r.height - window.innerHeight + 58, 1);
      const frac = (idx + 0.5) / storyBeats.length;
      window.scrollTo({ top: runwayTop - 58 + frac * maxTravel, behavior: 'smooth' });
    });
  });

  updateStory();
  window.addEventListener('scroll', scheduleStory, { passive: true });
  window.addEventListener('resize', scheduleStory, { passive: true });
}

// Calm Architecture & Security Inspector (#specs)
const bpNodes = Array.from(document.querySelectorAll('.bp-node'));
const bpPanel = document.getElementById('bp-panel');
const bpTitle = document.getElementById('bp-insp-title');
const bpBody = document.getElementById('bp-insp-body');
const bpSpecs = document.getElementById('bp-insp-specs');

const bpData = {
  iphone: {
    title: 'Locked every time you leave.',
    body: 'Face ID or passcode locks the app with zero grace period and an instant privacy shield. Your 256-bit pairing key lives strictly in the Apple Keychain — never in plaintext.',
    specs: [
      ['Lock', 'Face ID / Passcode · 0s grace'],
      ['Keys', '256-bit · Apple Keychain'],
      ['Targets', 'iOS 17+ · Android Go'],
      ['Packages', '0 third-party dependencies']
    ]
  },
  tunnel: {
    title: 'Direct LAN link, zero cloud relay.',
    body: 'Every frame, keystroke, and trackpad move travels directly between your own devices over encrypted TLS 1.2. No external servers ever see your screen.',
    specs: [
      ['Cipher', 'ECDHE-PSK · ChaCha20'],
      ['Port', 'TCP 5910'],
      ['Pairing', 'QR token (128-bit) · 120s TTL · 5 tries'],
      ['Remote', 'Tailscale (100.x.y.z:5910)']
    ]
  },
  host: {
    title: 'Zero-detour 60 fps streaming.',
    body: 'ScreenCaptureKit pipes native NV12 frames straight into VideoToolbox hardware H.264 with no RGB conversion, inside a standalone menu-bar app.',
    specs: [
      ['Capture', 'ScreenCaptureKit (NV12)'],
      ['Encode', 'VideoToolbox H.264 · 60 fps'],
      ['Input', 'CGEvent injection'],
      ['Target', 'macOS 14+ menu-bar app']
    ]
  },
  wake: {
    title: 'Lights right up on Connect.',
    body: 'With the lid open, MacPeekHost declares local user activity right after login to wake straight to the lock screen. UDP Wake-on-LAN stands by for offline Macs.',
    specs: [
      ['Display', 'IOPMAssertion user activity'],
      ['Guard', '10s safe start timeout'],
      ['Backup', 'UDP WoL (ports 9 & 7)'],
      ['License', 'MIT · Zero telemetry']
    ]
  },
  tv: {
    title: 'One tiny helper, zero bloat.',
    body: 'Built specifically for EShare-based Android TVs. An optional pure-Java helper APK adds a smooth 60 fps red cursor, searchable apps (including Prime Video), and direct typing — no Gradle or heavy frameworks.',
    specs: [
      ['Compatibility', 'EShare-based Android TVs'],
      ['Helper APK', '~29 KB pure Java (no Gradle)'],
      ['Controls', 'Red cursor · D-pad · Volume · Apps'],
      ['USB Debugging', 'One-time install (turn OFF after)']
    ]
  }
};

if (bpNodes.length && bpPanel) {
  let swapTimer = null;

  const selectBlueprint = (key, moveFocus = false) => {
    const info = bpData[key];
    if (!info) return;

    bpNodes.forEach((btn) => {
      const active = btn.dataset.bpNode === key;
      btn.classList.toggle('is-active', active);
      btn.setAttribute('aria-selected', String(active));
      btn.tabIndex = active ? 0 : -1;
      if (active && moveFocus) btn.focus();
    });

    clearTimeout(swapTimer);
    bpPanel.classList.add('is-swapping');
    swapTimer = setTimeout(() => {
      if (bpTitle) bpTitle.textContent = info.title;
      if (bpBody) bpBody.textContent = info.body;
      if (bpSpecs) {
        bpSpecs.textContent = '';
        info.specs.forEach(([k, v]) => {
          const row = document.createElement('div');
          const dt = document.createElement('dt');
          dt.textContent = k;
          const dd = document.createElement('dd');
          dd.textContent = v;
          row.append(dt, dd);
          bpSpecs.appendChild(row);
        });
      }
      bpPanel.classList.remove('is-swapping');
    }, 120);
  };

  bpNodes.forEach((btn, idx) => {
    btn.tabIndex = idx === 0 ? 0 : -1;
    btn.addEventListener('click', () => selectBlueprint(btn.dataset.bpNode));
    btn.addEventListener('keydown', (e) => {
      let next = -1;
      if (e.key === 'ArrowRight' || e.key === 'ArrowDown') next = (idx + 1) % bpNodes.length;
      else if (e.key === 'ArrowLeft' || e.key === 'ArrowUp') next = (idx - 1 + bpNodes.length) % bpNodes.length;
      else if (e.key === 'Home') next = 0;
      else if (e.key === 'End') next = bpNodes.length - 1;
      if (next !== -1) {
        e.preventDefault();
        selectBlueprint(bpNodes[next].dataset.bpNode, true);
      }
    });
  });
}

// #specs Photorealistic Hex-Bolt Roll Reveal (0->62% sweep, 62->100% pinned reading hold)
const bpRunway = document.getElementById('bp-runway');
const bpFrame = document.getElementById('bp-reveal-frame');
const bpContent = document.getElementById('bp-reveal-content');
const bpBolt = document.getElementById('bp-bolt-actor');
const bpBoltSpin = document.getElementById('bp-bolt-spin');

if (bpRunway && bpFrame && bpContent && bpBolt && !prefersReduced) {
  let current = 0;
  let target = 0;
  let rafReveal = null;

  const applyReveal = (rawProgress) => {
    if (window.innerHeight < 600) {
      bpContent.style.clipPath = 'none';
      bpBolt.style.opacity = '0';
      return;
    }

    // Complete the roll by 62% of the pinned runway so 62%->100% stays pinned for reading & clicking tabs
    const sweep = Math.min(Math.max(rawProgress / 0.62, 0), 1);
    const frameW = bpFrame.getBoundingClientRect().width || 1;
    const leftPct = (1 - sweep) * 100;
    const xPx = (1 - sweep) * frameW;

    bpContent.style.clipPath = sweep >= 0.998 ? 'none' : `inset(0 0 0 ${leftPct.toFixed(2)}%)`;

    // True physical counter-clockwise roll as the machined steel bolt travels right -> left
    const deg = -sweep * 420;
    const fadeIn = Math.min(sweep / 0.08, 1);
    const fadeOut = Math.min((1 - sweep) / 0.14, 1);
    const edgeFade = fadeIn * fadeOut;
    const scale = 0.92 + Math.sin(sweep * Math.PI) * 0.08;

    bpBolt.style.transform = `translate3d(${xPx.toFixed(1)}px, 0, 0) scale(${scale.toFixed(3)})`;
    if (bpBoltSpin) bpBoltSpin.style.transform = `rotate(${deg.toFixed(1)}deg)`;
    bpBolt.style.opacity = sweep <= 0.002 || sweep >= 0.995 ? '0' : edgeFade.toFixed(3);
  };

  const computeScrollTarget = () => {
    const r = bpRunway.getBoundingClientRect();
    const vh = window.innerHeight;
    const maxTravel = Math.max(r.height - vh + 58, vh * 0.8);
    const leadIn = vh * 0.14;
    const traveled = Math.max(0, 58 - r.top);
    const raw = (traveled + Math.min(Math.max(vh * 0.66 - r.top, 0), leadIn)) / (maxTravel + leadIn);
    return Math.min(Math.max(raw, 0), 1);
  };

  const tickReveal = () => {
    const diff = target - current;
    if (Math.abs(diff) < 0.0008) {
      current = target;
      applyReveal(current);
      rafReveal = null;
      return;
    }
    current += diff * 0.075;
    applyReveal(current);
    rafReveal = requestAnimationFrame(tickReveal);
  };

  const scheduleReveal = (snap = false) => {
    target = computeScrollTarget();
    if (snap) {
      current = target;
      applyReveal(current);
      return;
    }
    if (rafReveal === null) rafReveal = requestAnimationFrame(tickReveal);
  };

  scheduleReveal(true);
  window.addEventListener('scroll', () => scheduleReveal(false), { passive: true });
  window.addEventListener('resize', () => scheduleReveal(true), { passive: true });
}

// 3.5 Animated Highlights: Pause/Play Motion Toggle + IntersectionObserver Reveal Fallback
const hlSection = document.getElementById('highlights');
const hlMotionToggle = document.getElementById('hl-motion-toggle');
const hlMotionLabel = hlMotionToggle?.querySelector('.hl-motion-label');

hlMotionToggle?.addEventListener('click', () => {
  const paused = hlSection?.classList.toggle('is-paused') ?? false;
  hlMotionToggle.setAttribute('aria-pressed', String(paused));
  hlMotionToggle.setAttribute('aria-label', paused ? 'Play feature animations' : 'Pause feature animations');
  if (hlMotionLabel) hlMotionLabel.textContent = paused ? 'Play motion' : 'Pause motion';
});

const hlCards = [...document.querySelectorAll('[data-hl-reveal]')];
const supportsViewTimeline =
  typeof CSS !== 'undefined' &&
  CSS.supports('(animation-timeline: view()) and (animation-range: entry)');

if (hlCards.length && !supportsViewTimeline && !prefersReduced) {
  hlCards.forEach((card) => card.classList.add('hl-pre-reveal'));
  const hlObserver = new IntersectionObserver(
    (entries, observer) => {
      entries.forEach((entry) => {
        if (entry.isIntersecting) {
          entry.target.classList.remove('hl-pre-reveal');
          entry.target.classList.add('hl-revealed');
          observer.unobserve(entry.target);
        }
      });
    },
    { threshold: 0.14 }
  );
  hlCards.forEach((card) => hlObserver.observe(card));
}

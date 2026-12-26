/* SystemEQ — cursor-reactive aurora background (prototype).
   Full-viewport Canvas 2D, no dependencies, no WebGL, no network, no audio.

   Soft aurora blobs in the site palette (blue, violet, warm gold) rest across
   the page, drift and lean toward the pointer with spring inertia while the
   pointer moves, then settle smoothly back to their resting layout. A low
   pointer halo and a lagging warm trail replace the old single cursor glow.

   - Desktop fine pointers only; CSS hides the canvas for touch and reduced
     motion and the script never starts there.
   - The rAF loop runs only while pointer energy is decaying, then stops
     completely (zero rAF / zero draws while idle).
   - document.hidden cancels the loop and resets to the rest frame.
   - Blob sprites are pre-rendered once; the canvas backing store is rendered
     at 0.75x CSS pixels (capped at 1x on Retina) since everything is soft. */
(function () {
  'use strict';

  const canvas = document.getElementById('eqWaves');
  if (!canvas || typeof canvas.getContext !== 'function') return;

  const mqReduce = window.matchMedia('(prefers-reduced-motion: reduce)');
  const mqCoarse = window.matchMedia('(pointer: coarse)');

  const SPRITE = 256;
  const clamp = (v, lo, hi) => (v < lo ? lo : v > hi ? hi : v);

  // Rest layout, palette and motion character of each aurora blob.
  // cx/cy: rest centre as fractions of the viewport.
  // size: diameter as a fraction of the larger viewport side.
  // alpha: peak sprite alpha. depth: pointer parallax strength.
  // flow/fs/ph: drifting-wave amplitude, speed and phase offset.
  const DEFS = [
    { cx: 0.15, cy: 0.20, size: 0.66, aspect: 1.15, rot: -0.35, rgb: '12,58,255', alpha: 0.146, depth: 0.72, flow: 0.060, fs: 1.00, ph: 0.4 },
    { cx: 0.86, cy: 0.17, size: 0.56, aspect: 0.88, rot: 0.55, rgb: '118,36,255', alpha: 0.120, depth: 1.12, flow: 0.070, fs: 1.25, ph: 2.1 },
    { cx: 0.52, cy: 0.52, size: 0.68, aspect: 1.35, rot: 0.18, rgb: '10,48,255', alpha: 0.088, depth: 0.55, flow: 0.078, fs: 0.85, ph: 4.0 },
    { cx: 0.90, cy: 0.91, size: 0.46, aspect: 1.20, rot: -0.45, rgb: '255,172,12', alpha: 0.056, depth: 0.88, flow: 0.052, fs: 1.10, ph: 1.2 },
    { cx: 0.14, cy: 0.84, size: 0.56, aspect: 0.95, rot: 0.35, rgb: '88,28,255', alpha: 0.094, depth: 1.02, flow: 0.062, fs: 0.95, ph: 3.2 },
    // Two wide, soft aurora ribbons that undulate like slow equalizer waves.
    { cx: 0.50, cy: 0.34, size: 1.05, aspect: 0.28, rot: -0.20, rgb: '36,48,255', alpha: 0.055, depth: 0.90, flow: 0.072, fs: 0.80, ph: 1.8 },
    { cx: 0.48, cy: 0.70, size: 0.98, aspect: 0.25, rot: 0.16, rgb: '168,32,255', alpha: 0.062, depth: 1.05, flow: 0.084, fs: 0.95, ph: 5.1 }
  ];
  const HALO_BLUE = { rgb: '32,84,255', alpha: 0.058 };
  const HALO_WARM = { rgb: '255,148,16', alpha: 0.055 };

  let ctx = null;
  let active = false;
  let rafId = 0;
  let running = false;
  let resizeTimer = 0;
  let lastT = 0;

  let cssW = 0;
  let cssH = 0;
  let scale = 1;
  let baseSize = 0;
  let blobs = [];
  const sprites = Object.create(null);

  let energy = 0;
  let phase = 0;
  let hasPointer = false;
  let targetNX = 0;
  let targetNY = 0;
  let spX = 0;
  let spY = 0;
  let velX = 0;
  let velY = 0;
  let trailNX = 0;
  let trailNY = 0;
  let lastPX = 0;
  let lastPY = 0;
  let lastMoveT = 0;

  function makeSprite(rgb) {
    const c = document.createElement('canvas');
    c.width = SPRITE;
    c.height = SPRITE;
    const g = c.getContext('2d');
    const r = SPRITE / 2;
    const grd = g.createRadialGradient(r, r, 0, r, r, r);
    grd.addColorStop(0, 'rgba(' + rgb + ',1)');
    grd.addColorStop(0.34, 'rgba(' + rgb + ',0.62)');
    grd.addColorStop(0.66, 'rgba(' + rgb + ',0.22)');
    grd.addColorStop(0.87, 'rgba(' + rgb + ',0.05)');
    grd.addColorStop(1, 'rgba(' + rgb + ',0)');
    g.fillStyle = grd;
    g.fillRect(0, 0, SPRITE, SPRITE);
    return c;
  }

  function spriteFor(rgb) {
    if (!sprites[rgb]) sprites[rgb] = makeSprite(rgb);
    return sprites[rgb];
  }

  function computeGeometry() {
    cssW = Math.max(1, window.innerWidth);
    cssH = Math.max(1, window.innerHeight);
    // Soft gradients do not need a full-DPR backing store: 0.75x at DPR 1,
    // never above 1x even on 2x/3x screens.
    scale = Math.min(0.75 * (window.devicePixelRatio || 1), 1);
    canvas.width = Math.max(1, Math.round(cssW * scale));
    canvas.height = Math.max(1, Math.round(cssH * scale));
    ctx.setTransform(scale, 0, 0, scale, 0, 0);
    baseSize = Math.max(cssW, cssH);

    blobs = DEFS.map(def => {
      const radius = def.size * baseSize * 0.5;
      return {
        sprite: spriteFor(def.rgb),
        rx: def.cx * cssW,
        ry: def.cy * cssH,
        radius,
        radius2: radius * def.aspect,
        rot: def.rot,
        alpha: def.alpha,
        depth: def.depth,
        flow: def.flow,
        fs: def.fs,
        ph: def.ph
      };
    });
  }

  function paintSprite(img, x, y, rx, ry, rot, alpha) {
    if (alpha <= 0) return;
    ctx.globalAlpha = alpha;
    ctx.save();
    ctx.translate(x, y);
    ctx.rotate(rot);
    ctx.scale(rx, ry);
    ctx.drawImage(img, -1, -1, 2, 2);
    ctx.restore();
  }

  function draw() {
    if (!ctx) return;
    ctx.setTransform(scale, 0, 0, scale, 0, 0);
    ctx.clearRect(0, 0, cssW, cssH);
    // Soft dark veil over the base mesh: it deepens the backdrop and keeps
    // text contrast above 4.5:1 even while the mesh drifts and the aurora is
    // fully energized underneath text.
    ctx.globalCompositeOperation = 'source-over';
    ctx.globalAlpha = 1;
    ctx.fillStyle = 'rgba(0, 0, 0, 0.52)';
    ctx.fillRect(0, 0, cssW, cssH);
    ctx.globalCompositeOperation = 'lighter';
    ctx.imageSmoothingEnabled = true;

    const infl = Math.min(1, energy * 2.4);
    const shift = baseSize * 0.21;

    for (let i = 0; i < blobs.length; i++) {
      const b = blobs[i];
      const flowX = Math.sin(phase * b.fs + b.ph) * b.flow * 1.45 * cssW;
      const flowY = Math.cos(phase * b.fs * 0.8 + b.ph * 1.6) * b.flow * 1.45 * cssH;
      const x = b.rx + infl * (spX * shift * b.depth + flowX);
      const y = b.ry + infl * (spY * shift * b.depth + flowY);
      const breathe = 1 + infl * 0.28 * Math.sin(phase * 0.9 + b.ph * 1.3);
      const rot = b.rot + infl * 0.36 * Math.sin(phase * 0.7 + b.ph);
      const alpha = b.alpha * (1 + infl * 0.30 * Math.sin(phase * 0.8 + b.ph));
      paintSprite(b.sprite, x, y, b.radius * breathe, b.radius2 * breathe, rot, alpha);
    }

    // Pointer halo follows the spring-smoothed pointer; warm trail lags behind.
    if (infl > 0 && hasPointer) {
      const haloR = Math.min(cssW, cssH) * 0.50;
      const hx = (spX * 0.5 + 0.5) * cssW;
      const hy = (spY * 0.5 + 0.5) * cssH;
      paintSprite(spriteFor(HALO_BLUE.rgb), hx, hy, haloR, haloR, 0, HALO_BLUE.alpha * infl);
      const tx = (trailNX * 0.5 + 0.5) * cssW;
      const ty = (trailNY * 0.5 + 0.5) * cssH;
      paintSprite(spriteFor(HALO_WARM.rgb), tx, ty, haloR * 0.72, haloR * 0.72, 0, HALO_WARM.alpha * infl);
    }

    ctx.globalCompositeOperation = 'source-over';
    ctx.globalAlpha = 1;
  }

  function resetToRest() {
    energy = 0;
    phase = 0;
    spX = 0;
    spY = 0;
    velX = 0;
    velY = 0;
    trailNX = 0;
    trailNY = 0;
    targetNX = 0;
    targetNY = 0;
    hasPointer = false;
  }

  function frame(now) {
    rafId = 0;
    if (!active || document.hidden) {
      running = false;
      return;
    }
    const dt = clamp((now - lastT) / 1000, 0.001, 0.05);
    lastT = now;

    energy *= Math.exp(-dt / 0.36);
    if (energy < 0.0035) {
      resetToRest();
      draw();
      running = false;
      return;
    }

    phase += dt * (0.7 + energy * 5.0);

    // Spring-damper follow: gives the aurora a liquid, slightly trailing feel.
    const k = 58;
    const damp = 13.5;
    velX += ((targetNX - spX) * k - velX * damp) * dt;
    velY += ((targetNY - spY) * k - velY * damp) * dt;
    spX += velX * dt;
    spY += velY * dt;

    const follow = Math.min(1, dt * 3.4);
    trailNX += (targetNX - trailNX) * follow;
    trailNY += (targetNY - trailNY) * follow;

    draw();
    rafId = requestAnimationFrame(frame);
  }

  function schedule() {
    if (running || !active || document.hidden) return;
    running = true;
    lastT = performance.now();
    rafId = requestAnimationFrame(frame);
  }

  function onPointerMove(e) {
    if (!active || document.hidden) return;
    if (e.pointerType === 'touch') return;
    const now = performance.now();
    const nx = clamp((e.clientX / cssW) * 2 - 1, -1, 1);
    const ny = clamp((e.clientY / cssH) * 2 - 1, -1, 1);
    if (!hasPointer) {
      hasPointer = true;
      targetNX = nx;
      targetNY = ny;
      spX = nx;
      spY = ny;
      velX = 0;
      velY = 0;
      trailNX = nx;
      trailNY = ny;
      energy = Math.max(energy, 0.42);
      lastPX = e.clientX;
      lastPY = e.clientY;
      lastMoveT = now;
      schedule();
      return;
    }
    const dx = e.clientX - lastPX;
    const dy = e.clientY - lastPY;
    const dt = Math.max(8, now - lastMoveT);
    const kick = clamp(Math.hypot(dx, dy) / dt / 1.6, 0, 1);
    energy = Math.min(1, Math.max(energy * 0.92, 0.22 + kick * 0.78));
    targetNX = nx;
    targetNY = ny;
    lastPX = e.clientX;
    lastPY = e.clientY;
    lastMoveT = now;
    schedule();
  }

  function onResize() {
    clearTimeout(resizeTimer);
    resizeTimer = setTimeout(() => {
      if (!active) return;
      computeGeometry();
      if (!running) draw();
    }, 120);
  }

  function onVisibility() {
    if (!active) return;
    if (document.hidden) {
      if (rafId) cancelAnimationFrame(rafId);
      rafId = 0;
      running = false;
      resetToRest();
    } else {
      draw();
    }
  }

  function start() {
    if (active || mqReduce.matches || mqCoarse.matches) return;
    ctx = canvas.getContext('2d');
    if (!ctx) return;
    active = true;
    computeGeometry();
    draw();
    window.addEventListener('pointermove', onPointerMove, { passive: true });
    window.addEventListener('resize', onResize);
    document.addEventListener('visibilitychange', onVisibility);
  }

  function stop() {
    if (!active) return;
    active = false;
    if (rafId) cancelAnimationFrame(rafId);
    rafId = 0;
    running = false;
    clearTimeout(resizeTimer);
    window.removeEventListener('pointermove', onPointerMove);
    window.removeEventListener('resize', onResize);
    document.removeEventListener('visibilitychange', onVisibility);
    resetToRest();
    canvas.width = 0;
    canvas.height = 0;
    blobs = [];
    ctx = null;
  }

  function onMotionPreferenceChange() {
    if (mqReduce.matches || mqCoarse.matches) stop();
    else start();
  }

  if (typeof mqReduce.addEventListener === 'function') {
    mqReduce.addEventListener('change', onMotionPreferenceChange);
    mqCoarse.addEventListener('change', onMotionPreferenceChange);
  } else if (typeof mqReduce.addListener === 'function') {
    mqReduce.addListener(onMotionPreferenceChange);
    mqCoarse.addListener(onMotionPreferenceChange);
  }

  start();
})();

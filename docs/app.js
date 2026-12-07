/**
 * AeroDrive Flagship Website — Interactive Systems Engine (app.js)
 * Modules:
 *  1. Dual-Theme Synchronizer (Obsidian Titanium ⇄ Soft-Tonic Alabaster)
 *  2. Ambient Architectural Particle Canvas
 *  3. Top Scroll Progress Bar
 *  4. Floating Dock Navigation & Mobile Drawer
 *  5. Live GitHub Repository Star Counter
 *  6. 3D Spatial Stage Tilt & Isometric Exploded Stack Controller
 *  7. 3D Perspective Cryptographic Mesh Canvas (Layer 01)
 *  8. Interactive 3-Pane AeroDrive OS Replica & Live Inspector (Layer 03)
 *  9. Hybrid Encryption & Native WebDAV Workbench Simulator
 * 10. 5-Stage Sticky Scrollytelling Pipeline & Live Telemetry Terminal
 * 11. Native OS Workspace Feature Tabs
 * 12. Bento Grid Micro-UIs (Hybrid Pill Switcher & Self-Typing FTS5 Search)
 * 13. 5-Provider Cloud Economics Rent Calculator
 * 14. Split-Column Engineering FAQ Accordion
 * 15. Interactive Command Palette (Ctrl + K / Cmd + K)
 * 16. Download Modal & Scroll Reveal Observer
 */

'use strict';

/* ============================================================
   UTILITY HELPERS
   ============================================================ */
function clamp(val, min, max) {
  return Math.min(Math.max(val, min), max);
}

/* ============================================================
   1. DUAL-THEME SYNCHRONIZER
   ============================================================ */
(function initThemeSynchronizer() {
  const toggleBtn = document.getElementById('theme-toggle');
  const html = document.documentElement;

  const savedTheme = localStorage.getItem('aerodrive-theme');
  if (savedTheme === 'light' || savedTheme === 'dark') {
    html.setAttribute('data-theme', savedTheme);
  }

  function toggleTheme() {
    const current = html.getAttribute('data-theme') || 'dark';
    const next = current === 'dark' ? 'light' : 'dark';
    html.setAttribute('data-theme', next);
    localStorage.setItem('aerodrive-theme', next);
    window.dispatchEvent(new CustomEvent('themeChanged', { detail: { theme: next } }));
  }

  if (toggleBtn) {
    toggleBtn.addEventListener('click', toggleTheme);
  }

  // Expose globally for Ctrl+K Command Palette
  window.aeroToggleTheme = toggleTheme;
})();

/* ============================================================
   2. AMBIENT ARCHITECTURAL PARTICLE CANVAS
   ============================================================ */
(function initParticles() {
  const canvas = document.getElementById('particle-canvas');
  if (!canvas) return;
  const ctx = canvas.getContext('2d');

  let w = 0;
  let h = 0;
  let particles = [];
  const COUNT = 75;
  const SPEED = 0.14;

  function resize() {
    w = canvas.width = window.innerWidth;
    h = canvas.height = window.innerHeight;
  }

  function createParticles() {
    particles = Array.from({ length: COUNT }, () => ({
      x: Math.random() * w,
      y: Math.random() * h,
      r: Math.random() * 1.4 + 0.4,
      dx: (Math.random() - 0.5) * SPEED,
      dy: (Math.random() - 0.5) * SPEED,
      alpha: Math.random() * 0.4 + 0.12,
      isAccent: Math.random() > 0.68
    }));
  }

  function draw() {
    ctx.clearRect(0, 0, w, h);
    const isLight = document.documentElement.getAttribute('data-theme') === 'light';
    const accentRGB = isLight ? '37, 99, 235' : '56, 189, 248';
    const neutralRGB = isLight ? '71, 85, 105' : '226, 232, 240';

    for (let i = 0; i < particles.length; i++) {
      const p = particles[i];
      ctx.beginPath();
      ctx.arc(p.x, p.y, p.r, 0, Math.PI * 2);
      ctx.fillStyle = `rgba(${p.isAccent ? accentRGB : neutralRGB}, ${p.alpha})`;
      ctx.fill();

      p.x += p.dx;
      p.y += p.dy;

      if (p.x < 0) p.x = w;
      if (p.x > w) p.x = 0;
      if (p.y < 0) p.y = h;
      if (p.y > h) p.y = 0;
    }
    requestAnimationFrame(draw);
  }

  resize();
  createParticles();
  draw();

  window.addEventListener('resize', () => {
    resize();
    createParticles();
  });
})();

/* ============================================================
   3. TOP SCROLL PROGRESS BAR
   ============================================================ */
(function initScrollProgress() {
  const bar = document.getElementById('scroll-progress');
  if (!bar) return;

  function updateProgress() {
    const scrollTop = window.scrollY || document.documentElement.scrollTop;
    const docHeight = document.documentElement.scrollHeight - document.documentElement.clientHeight;
    const pct = docHeight > 0 ? (scrollTop / docHeight) * 100 : 0;
    bar.style.width = `${pct}%`;
  }

  window.addEventListener('scroll', updateProgress, { passive: true });
  updateProgress();
})();

/* ============================================================
   4. FLOATING DOCK NAVIGATION & MOBILE DRAWER
   ============================================================ */
(function initNavigation() {
  const hamburger = document.getElementById('hamburger');
  const mobileNav = document.getElementById('mobile-nav');
  const overlay = document.getElementById('mobile-nav-overlay');
  const navLinks = document.querySelectorAll('.nav-link[data-section]');
  const sections = document.querySelectorAll('section[id]');

  function setMobileMenu(open) {
    if (!hamburger || !mobileNav || !overlay) return;
    hamburger.classList.toggle('open', open);
    mobileNav.classList.toggle('open', open);
    overlay.classList.toggle('open', open);
    document.body.style.overflow = open ? 'hidden' : '';
  }

  if (hamburger) {
    hamburger.addEventListener('click', () => {
      setMobileMenu(!hamburger.classList.contains('open'));
    });
  }

  if (overlay) {
    overlay.addEventListener('click', () => setMobileMenu(false));
  }

  document.querySelectorAll('.mobile-nav-link').forEach((link) => {
    link.addEventListener('click', () => setMobileMenu(false));
  });

  if (navLinks.length && sections.length) {
    const observer = new IntersectionObserver(
      (entries) => {
        entries.forEach((entry) => {
          if (entry.isIntersecting) {
            const id = entry.target.id;
            navLinks.forEach((link) => {
              link.classList.toggle('active', link.getAttribute('data-section') === id);
            });
          }
        });
      },
      { rootMargin: '-25% 0px -65% 0px', threshold: 0 }
    );

    sections.forEach((section) => observer.observe(section));
  }
})();

/* ============================================================
   5. LIVE GITHUB REPOSITORY STAR COUNTER
   ============================================================ */
(function initGitHubStars() {
  const ghStars = document.getElementById('gh-stars');
  if (!ghStars) return;

  fetch('https://api.github.com/repos/SHYMOM/AeroDrive')
    .then((res) => (res.ok ? res.json() : null))
    .then((data) => {
      if (data && typeof data.stargazers_count === 'number') {
        ghStars.textContent = `Star · ${data.stargazers_count.toLocaleString()}`;
      }
    })
    .catch(() => {
      // Keep clean default label on rate-limit or offline
    });
})();

/* ============================================================
   6. 3D SPATIAL STAGE TILT & ISOMETRIC EXPLODED STACK
   ============================================================ */
(function init3DStage() {
  const stageWrap = document.getElementById('stage-3d-wrap');
  const stage = document.getElementById('stage-3d');
  const checkbox = document.getElementById('explode-checkbox');
  const explodeBtn = document.getElementById('explode-toggle-btn');
  if (!stageWrap || !stage) return;

  let isExploded = false;

  function setExploded(state) {
    isExploded = state;
    if (checkbox) checkbox.checked = isExploded;
    stage.classList.toggle('exploded', isExploded);

    if (explodeBtn) {
      const span = explodeBtn.querySelector('span');
      if (span) {
        span.textContent = isExploded ? 'Collapse 3D Stack' : 'Deconstruct 3D Stack';
      }
    }

    if (!isExploded) {
      stage.style.transform = 'rotateX(0deg) rotateY(0deg)';
    }
  }

  if (checkbox) {
    checkbox.addEventListener('change', (e) => setExploded(e.target.checked));
  }

  if (explodeBtn) {
    explodeBtn.addEventListener('click', () => {
      setExploded(!isExploded);
      stageWrap.scrollIntoView({ behavior: 'smooth', block: 'center' });
    });
  }

  // Subtle interactive 3D perspective parallax when un-exploded
  if (!window.matchMedia('(pointer: coarse)').matches) {
    stageWrap.addEventListener('mousemove', (e) => {
      if (isExploded) return;
      const rect = stageWrap.getBoundingClientRect();
      const x = (e.clientX - rect.left) / rect.width - 0.5;
      const y = (e.clientY - rect.top) / rect.height - 0.5;

      const rotX = clamp(-y * 9, -6, 6);
      const rotY = clamp(x * 12, -8, 8);
      stage.style.transform = `rotateX(${rotX}deg) rotateY(${rotY}deg)`;
    });

    stageWrap.addEventListener('mouseleave', () => {
      if (!isExploded) {
        stage.style.transform = 'rotateX(0deg) rotateY(0deg)';
      }
    });
  }

  window.aeroToggleExplode = () => setExploded(!isExploded);
})();

/* ============================================================
   7. 3D PERSPECTIVE CRYPTOGRAPHIC MESH CANVAS (LAYER 01)
   ============================================================ */
(function initWireframeCanvas() {
  const canvas = document.getElementById('wireframe-canvas');
  if (!canvas) return;
  const ctx = canvas.getContext('2d');

  let w = 0;
  let h = 0;
  let angle = 0;

  function resize() {
    const parent = canvas.parentElement;
    w = canvas.width = (parent && parent.offsetWidth) || 800;
    h = canvas.height = (parent && parent.offsetHeight) || 490;
  }

  const hashNodes = [
    { x: -220, y: 35, z: -90, label: 'SHA-256: 0x8f9c...3a' },
    { x: 190, y: -45, z: 40, label: 'Argon2id Salt #01' },
    { x: -75, y: -60, z: 110, label: 'Drift FTS5 Index' },
    { x: 120, y: 65, z: -35, label: 'AES-GCM Tag 16B' },
    { x: 0, y: 15, z: -130, label: 'WebDAV 127.0.0.1:49188' },
    { x: -160, y: -30, z: 30, label: 'MTProto DC4 Chunk' }
  ];

  function project(x, y, z, rot) {
    const cosA = Math.cos(rot);
    const sinA = Math.sin(rot);
    const rx = x * cosA - z * sinA;
    const rz = x * sinA + z * cosA + 340;
    const fov = 380;
    const scale = fov / Math.max(rz, 60);
    return {
      sx: w / 2 + rx * scale,
      sy: h / 2 + y * scale,
      scale
    };
  }

  function render() {
    ctx.clearRect(0, 0, w, h);
    angle += 0.0038;

    const isLight = document.documentElement.getAttribute('data-theme') === 'light';
    const gridStroke = isLight ? 'rgba(37, 99, 235, 0.14)' : 'rgba(56, 189, 248, 0.16)';
    const linkStroke = isLight ? 'rgba(37, 99, 235, 0.18)' : 'rgba(56, 189, 248, 0.22)';
    const dotFill = isLight ? '#2563EB' : '#38BDF8';
    const labelColor = isLight ? 'rgba(15, 23, 42, 0.78)' : 'rgba(248, 250, 252, 0.80)';

    ctx.strokeStyle = gridStroke;
    ctx.lineWidth = 1;

    const step = 46;
    const count = 6;
    for (let i = -count; i <= count; i++) {
      const p1 = project(i * step, 95, -count * step, angle);
      const p2 = project(i * step, 95, count * step, angle);
      ctx.beginPath();
      ctx.moveTo(p1.sx, p1.sy);
      ctx.lineTo(p2.sx, p2.sy);
      ctx.stroke();

      const p3 = project(-count * step, 95, i * step, angle);
      const p4 = project(count * step, 95, i * step, angle);
      ctx.beginPath();
      ctx.moveTo(p3.sx, p3.sy);
      ctx.lineTo(p4.sx, p4.sy);
      ctx.stroke();
    }

    const pts = hashNodes.map((n) => project(n.x, n.y, n.z, angle));

    ctx.strokeStyle = linkStroke;
    ctx.beginPath();
    for (let i = 0; i < pts.length; i++) {
      for (let j = i + 1; j < pts.length; j++) {
        ctx.moveTo(pts[i].sx, pts[i].sy);
        ctx.lineTo(pts[j].sx, pts[j].sy);
      }
    }
    ctx.stroke();

    pts.forEach((pt, idx) => {
      ctx.beginPath();
      ctx.arc(pt.sx, pt.sy, Math.max(2.5, 4 * pt.scale), 0, Math.PI * 2);
      ctx.fillStyle = dotFill;
      ctx.fill();

      if (pt.scale > 0.78) {
        ctx.font = '600 10px "JetBrains Mono", monospace';
        ctx.fillStyle = labelColor;
        ctx.fillText(hashNodes[idx].label, pt.sx + 9, pt.sy + 3);
      }
    });

    requestAnimationFrame(render);
  }

  resize();
  render();
  window.addEventListener('resize', resize);
})();

/* ============================================================
   8. INTERACTIVE 3-PANE AERODRIVE REPLICA & LIVE INSPECTOR
   ============================================================ */
(function initInteractiveOSReplica() {
  const folderRows = document.querySelectorAll('.mini-folder-row');
  const sideItems = document.querySelectorAll('.mini-side-item');
  const omnibar = document.querySelector('.mini-search-omnibar');

  // Right Inspector Elements
  const inspName = document.getElementById('insp-name');
  const inspMeta = document.getElementById('insp-meta');
  const inspPolicy = document.getElementById('insp-policy');
  const inspPath = document.getElementById('insp-path');

  // View Switcher (Interactive 3-Pane OS vs Device Captures)
  const btnHtml = document.getElementById('hero-view-html');
  const btnScreen = document.getElementById('hero-view-screen');
  const viewHtml = document.getElementById('mini-app-interactive');
  const viewScreen = document.getElementById('mini-app-screenshot');

  const LOCK_SVG = `
    <svg width="10" height="10" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5">
      <rect x="3" y="11" width="18" height="11" rx="2" ry="2"></rect>
      <path d="M7 11V7a5 5 0 0 1 10 0v4"></path>
    </svg>
    <span>AES-256-GCM</span>
  `;

  const BOLT_SVG = `
    <svg width="10" height="10" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5">
      <polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2"></polygon>
    </svg>
    <span>Fast Native</span>
  `;

  function syncInspector(row) {
    if (!row) return;
    const title = row.getAttribute('data-folder') || 'Folder';
    const size = row.getAttribute('data-size') || '0 GB';
    const items = row.getAttribute('data-items') || '0 items';
    const isEnc = row.getAttribute('data-encrypted') === 'true';

    if (inspName) inspName.textContent = title;
    if (inspMeta) inspMeta.textContent = `${items} · ${size}`;
    if (inspPolicy) {
      inspPolicy.textContent = isEnc ? 'AES-256-GCM' : 'Fast Native Stream';
      inspPolicy.className = isEnc ? 'text-emerald' : 'text-amber';
    }
    if (inspPath) {
      const cleanSlug = title.split(' ')[0].replace(/[^a-zA-Z0-9]/g, '');
      inspPath.textContent = `Z:\\${cleanSlug}`;
    }
  }

  folderRows.forEach((row) => {
    const badge = row.querySelector('.mode-badge');

    // Clicking the row selects the folder and updates the Right Inspector
    row.addEventListener('click', (e) => {
      folderRows.forEach((r) => r.classList.remove('active-row'));
      row.classList.add('active-row');

      // If user clicked the encryption badge directly (or anywhere on the row), toggle mode
      if (badge && (e.target.closest('.mode-badge') || row.classList.contains('active-row'))) {
        const currentlyEnc = row.getAttribute('data-encrypted') === 'true';
        const nextEnc = !currentlyEnc;
        row.setAttribute('data-encrypted', String(nextEnc));
        badge.className = nextEnc ? 'mode-badge enc' : 'mode-badge fast';
        badge.innerHTML = nextEnc ? LOCK_SVG : BOLT_SVG;
      }

      syncInspector(row);
    });
  });

  sideItems.forEach((item) => {
    item.addEventListener('click', () => {
      sideItems.forEach((s) => s.classList.remove('active'));
      item.classList.add('active');
    });
  });

  if (omnibar) {
    omnibar.style.cursor = 'pointer';
    omnibar.addEventListener('click', () => {
      if (typeof window.aeroOpenCommandPalette === 'function') {
        window.aeroOpenCommandPalette();
      }
    });
  }

  if (btnHtml && btnScreen && viewHtml && viewScreen) {
    btnHtml.addEventListener('click', () => {
      btnHtml.classList.add('active');
      btnHtml.setAttribute('aria-selected', 'true');
      btnScreen.classList.remove('active');
      btnScreen.setAttribute('aria-selected', 'false');
      viewHtml.style.display = 'grid';
      viewScreen.style.display = 'none';
    });

    btnScreen.addEventListener('click', () => {
      btnScreen.classList.add('active');
      btnScreen.setAttribute('aria-selected', 'true');
      btnHtml.classList.remove('active');
      btnHtml.setAttribute('aria-selected', 'false');
      viewHtml.style.display = 'none';
      viewScreen.style.display = 'block';
    });
  }
})();

/* ============================================================
   9. HYBRID ENCRYPTION & NATIVE WEBDAV WORKBENCH SIMULATOR
   ============================================================ */
(function initWorkbenchSimulator() {
  const btnZK = document.getElementById('sim-btn-zk');
  const btnFast = document.getElementById('sim-btn-fast');
  const algoText = document.getElementById('pipe-algo-text');
  const wireText = document.getElementById('pipe-wire-text');
  const explanation = document.getElementById('sim-explanation');

  if (btnZK && btnFast && algoText && wireText && explanation) {
    btnZK.addEventListener('click', () => {
      btnZK.classList.add('active');
      btnFast.classList.remove('active');
      algoText.textContent = 'Argon2id + AES-GCM';
      wireText.textContent = 'Ciphertext (50MB)';
      explanation.innerHTML = `
        <div class="sim-callout enc-callout">
          <div class="sim-callout-svg">
            <svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2">
              <path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"></path>
            </svg>
          </div>
          <div>
            <strong>Zero-Knowledge Mode (Default):</strong> Master keys are derived via memory-hard Argon2id. Every 50MB chunk is sealed with a unique 96-bit IV and AES-256-GCM authentication tag. Telegram's servers see only indistinguishable binary noise.
          </div>
        </div>
      `;
    });

    btnFast.addEventListener('click', () => {
      btnFast.classList.add('active');
      btnZK.classList.remove('active');
      algoText.textContent = 'Zero-Overhead Bypass';
      wireText.textContent = 'Native Media Stream';
      explanation.innerHTML = `
        <div class="sim-callout fast-callout">
          <div class="sim-callout-svg">
            <svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2">
              <polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2"></polygon>
            </svg>
          </div>
          <div>
            <strong>Fast Native Stream Mode:</strong> Bypasses cipher wrapping for user-selected non-sensitive folders. Enables instant zero-CPU-overhead 4K playback in VLC, Windows Explorer (<code>Z:\\</code>), and rapid FreeFileSync mirroring.
          </div>
        </div>
      `;
    });
  }

  // Cross-Platform WebDAV CLI Switcher
  const osTabs = document.querySelectorAll('.os-tab-btn');
  const cmdDisplay = document.getElementById('webdav-cmd');
  const btnCopy = document.getElementById('btn-copy-webdav');

  const osCommands = {
    win: 'net use Z: http://127.0.0.1:49188 /persistent:no',
    linux: 'gio mount dav://127.0.0.1:49188/',
    mac: 'open dav://127.0.0.1:49188/'
  };

  osTabs.forEach((tab) => {
    tab.addEventListener('click', () => {
      osTabs.forEach((t) => t.classList.remove('active'));
      tab.classList.add('active');
      const osKey = tab.getAttribute('data-os');
      if (cmdDisplay && osCommands[osKey]) {
        cmdDisplay.textContent = osCommands[osKey];
      }
    });
  });

  if (btnCopy && cmdDisplay) {
    btnCopy.addEventListener('click', () => {
      navigator.clipboard.writeText(cmdDisplay.textContent).then(() => {
        const span = btnCopy.querySelector('span');
        if (span) {
          const prev = span.textContent;
          span.textContent = 'Copied';
          setTimeout(() => {
            span.textContent = prev;
          }, 1600);
        }
      });
    });
  }
})();

/* ============================================================
   10. 5-STAGE STICKY SCROLLYTELLING PIPELINE & TELEMETRY
   ============================================================ */
(function initScrollytellingPipeline() {
  const steps = document.querySelectorAll('.scrolly-step');
  const stageBadge = document.getElementById('viz-stage-badge');
  const graphicArea = document.getElementById('viz-graphic-area');
  const termTitle = document.getElementById('term-title');
  const termBody = document.getElementById('term-body');
  if (!steps.length || !graphicArea || !termBody) return;

  const pipelineStages = {
    1: {
      badge: 'PIPELINE INSPECTOR // STAGE 01',
      title: 'AERODRIVE_TELEMETRY // STAGE_01 (RAM_CHUNKER)',
      log: `[chunker] Initializing memory-mapped ring buffer...
[chunker] Input: "Titan_4K_Archive.mkv" (21,474,836,480 bytes)
[chunker] Slicing into 410 discrete 50MB segments in RAM
[drift] Content SHA-256 manifest committed to SQLite FTS5 (1.2ms)
>> Ready for Stage 02 key derivation...`,
      svg: `
        <svg width="260" height="135" viewBox="0 0 260 135" fill="none">
          <rect x="14" y="22" width="68" height="90" rx="8" stroke="#3B82F6" stroke-width="2" fill="rgba(59,130,246,0.10)"/>
          <text x="48" y="64" text-anchor="middle" fill="#38BDF8" font-family="JetBrains Mono" font-size="12" font-weight="700">20 GB</text>
          <text x="48" y="80" text-anchor="middle" fill="#94A3B8" font-family="JetBrains Mono" font-size="8">RAW STREAM</text>
          <path d="M94 67h42" stroke="#38BDF8" stroke-width="2" stroke-dasharray="4 4"/>
          <rect x="148" y="16" width="94" height="28" rx="6" stroke="#10B981" stroke-width="1.6" fill="rgba(16,185,129,0.10)"/>
          <text x="195" y="34" text-anchor="middle" fill="#10B981" font-family="JetBrains Mono" font-size="10" font-weight="700">50MB Chunk #01</text>
          <rect x="148" y="53" width="94" height="28" rx="6" stroke="#10B981" stroke-width="1.6" fill="rgba(16,185,129,0.10)"/>
          <text x="195" y="71" text-anchor="middle" fill="#10B981" font-family="JetBrains Mono" font-size="10" font-weight="700">50MB Chunk #02</text>
          <rect x="148" y="90" width="94" height="28" rx="6" stroke="#10B981" stroke-width="1.6" fill="rgba(16,185,129,0.10)"/>
          <text x="195" y="108" text-anchor="middle" fill="#10B981" font-family="JetBrains Mono" font-size="10" font-weight="700">50MB Chunk #03</text>
        </svg>
      `
    },
    2: {
      badge: 'PIPELINE INSPECTOR // STAGE 02',
      title: 'AERODRIVE_TELEMETRY // STAGE_02 (ARGON2ID_KDF)',
      log: `[crypto] Argon2id Memory Matrix initialized (m=64MB, t=3, p=4)
[crypto] Expanding 24-word BIP-39 mnemonic seed via HKDF-SHA256
[crypto] Chunk[01] Key: 0x8f4d92a1... | 96-bit IV: 0x7b1c4e92
[crypto] Chunk[02] Key: 0x12c4a9e3... | 96-bit IV: 0x99fe014b
>> Ephemeral per-chunk key schedule verified.`,
      svg: `
        <svg width="260" height="135" viewBox="0 0 260 135" fill="none">
          <circle cx="130" cy="67" r="52" stroke="#38BDF8" stroke-width="1.8" stroke-dasharray="5 4"/>
          <circle cx="130" cy="67" r="34" fill="rgba(56,189,248,0.12)" stroke="#3B82F6" stroke-width="2"/>
          <text x="130" y="64" text-anchor="middle" fill="#38BDF8" font-family="JetBrains Mono" font-size="10" font-weight="700">Argon2id</text>
          <text x="130" y="78" text-anchor="middle" fill="#10B981" font-family="JetBrains Mono" font-size="8" font-weight="700">64MB + HKDF</text>
          <line x1="130" y1="6" x2="130" y2="15" stroke="#10B981" stroke-width="2"/>
          <line x1="130" y1="119" x2="130" y2="128" stroke="#10B981" stroke-width="2"/>
          <line x1="68" y1="67" x2="78" y2="67" stroke="#10B981" stroke-width="2"/>
          <line x1="182" y1="67" x2="192" y2="67" stroke="#10B981" stroke-width="2"/>
        </svg>
      `
    },
    3: {
      badge: 'PIPELINE INSPECTOR // STAGE 03',
      title: 'AERODRIVE_TELEMETRY // STAGE_03 (HYBRID_CIPHER)',
      log: `[policy] Folder "Documents & Tax" -> isEncrypted: true (AES-256-GCM)
[cipher] Hardware AES-NI instruction pipeline active (3.6 GB/s)
[cipher] Sealed 50MB chunk in 13.8ms + 16-byte GCM Auth Tag
[policy] Folder "4K Movie Library" -> Fast Native Bypass active
>> Authenticated ciphertext envelope ready for dispatch.`,
      svg: `
        <svg width="260" height="135" viewBox="0 0 260 135" fill="none">
          <rect x="20" y="38" width="66" height="58" rx="8" stroke="#64748B" stroke-width="1.6" fill="rgba(100,116,139,0.10)"/>
          <text x="53" y="65" text-anchor="middle" fill="#94A3B8" font-family="JetBrains Mono" font-size="9" font-weight="600">Plaintext</text>
          <text x="53" y="79" text-anchor="middle" fill="#64748B" font-family="JetBrains Mono" font-size="8">50.0 MB</text>
          <path d="M96 67h36" stroke="#38BDF8" stroke-width="2"/>
          <rect x="142" y="28" width="98" height="78" rx="10" stroke="#10B981" stroke-width="2" fill="rgba(16,185,129,0.12)"/>
          <text x="191" y="58" text-anchor="middle" fill="#10B981" font-family="JetBrains Mono" font-size="11" font-weight="700">AES-256-GCM</text>
          <text x="191" y="74" text-anchor="middle" fill="#38BDF8" font-family="JetBrains Mono" font-size="8">+ 16B Auth Tag</text>
          <text x="191" y="90" text-anchor="middle" fill="#94A3B8" font-family="JetBrains Mono" font-size="8">or Fast Bypass</text>
        </svg>
      `
    },
    4: {
      badge: 'PIPELINE INSPECTOR // STAGE 04',
      title: 'AERODRIVE_TELEMETRY // STAGE_04 (MTPROTO_STRIPING)',
      log: `[mtproto] Spawning 3 concurrent C++ TDLib FFI upload workers
[ch-01] Chunk #01 -> Telegram DC2 (34.2 MB/s)
[ch-02] Chunk #02 -> Telegram DC4 (38.6 MB/s)
[ch-03] Chunk #03 -> Telegram DC5 (32.1 MB/s)
>> Aggregate parallel throughput: 104.9 MB/s (3x Striping)`,
      svg: `
        <svg width="260" height="135" viewBox="0 0 260 135" fill="none">
          <circle cx="38" cy="67" r="20" fill="rgba(59,130,246,0.18)" stroke="#3B82F6" stroke-width="2"/>
          <text x="38" y="71" text-anchor="middle" fill="#38BDF8" font-family="JetBrains Mono" font-size="9" font-weight="700">FFI</text>
          <path d="M62 56 L132 28" stroke="#3B82F6" stroke-width="1.8"/>
          <path d="M62 67 L132 67" stroke="#38BDF8" stroke-width="1.8"/>
          <path d="M62 78 L132 106" stroke="#10B981" stroke-width="1.8"/>
          <rect x="138" y="16" width="102" height="24" rx="5" fill="rgba(59,130,246,0.15)" stroke="#3B82F6" stroke-width="1.5"/>
          <text x="189" y="32" text-anchor="middle" fill="#38BDF8" font-family="JetBrains Mono" font-size="9" font-weight="700">Channel 01 · DC2</text>
          <rect x="138" y="55" width="102" height="24" rx="5" fill="rgba(56,189,248,0.15)" stroke="#38BDF8" stroke-width="1.5"/>
          <text x="189" y="71" text-anchor="middle" fill="#38BDF8" font-family="JetBrains Mono" font-size="9" font-weight="700">Channel 02 · DC4</text>
          <rect x="138" y="94" width="102" height="24" rx="5" fill="rgba(16,185,129,0.15)" stroke="#10B981" stroke-width="1.5"/>
          <text x="189" y="110" text-anchor="middle" fill="#10B981" font-family="JetBrains Mono" font-size="9" font-weight="700">Channel 03 · DC5</text>
        </svg>
      `
    },
    5: {
      badge: 'PIPELINE INSPECTOR // STAGE 05',
      title: 'AERODRIVE_TELEMETRY // STAGE_05 (WEBDAV_STREAMER)',
      log: `[webdav] Loopback daemon bound strictly to 127.0.0.1:49188 (Z:\\)
[webdav] HTTP 206 Range: bytes=1488977920-1491075071 (2MB window)
[crypto] AES-CTR block counter offset computed in 0.3ms
[stream] Sub-chunk #30 decrypted in RAM -> VLC / Explorer Z:\\
>> Total 4K seek latency: 38ms (Zero full-file download)`,
      svg: `
        <svg width="260" height="135" viewBox="0 0 260 135" fill="none">
          <rect x="22" y="38" width="76" height="58" rx="8" stroke="#10B981" stroke-width="2" fill="rgba(16,185,129,0.12)"/>
          <text x="60" y="64" text-anchor="middle" fill="#10B981" font-family="JetBrains Mono" font-size="14" font-weight="800">Z:\\</text>
          <text x="60" y="80" text-anchor="middle" fill="#94A3B8" font-family="JetBrains Mono" font-size="8">127.0.0.1</text>
          <path d="M106 67h36" stroke="#38BDF8" stroke-width="2"/>
          <rect x="150" y="32" width="92" height="70" rx="8" stroke="#38BDF8" stroke-width="1.8" fill="rgba(56,189,248,0.12)"/>
          <text x="196" y="58" text-anchor="middle" fill="#38BDF8" font-family="JetBrains Mono" font-size="10" font-weight="700">2MB Window</text>
          <text x="196" y="78" text-anchor="middle" fill="#10B981" font-family="JetBrains Mono" font-size="12" font-weight="800">&lt; 50ms</text>
          <text x="196" y="92" text-anchor="middle" fill="#94A3B8" font-family="JetBrains Mono" font-size="7">4K Range Seek</text>
        </svg>
      `
    }
  };

  function activateStage(stepNum) {
    const data = pipelineStages[stepNum];
    if (!data) return;

    steps.forEach((el) => {
      el.classList.toggle('active', el.getAttribute('data-step') === String(stepNum));
    });

    if (stageBadge) stageBadge.textContent = data.badge;
    if (termTitle) termTitle.textContent = data.title;
    if (termBody) termBody.textContent = data.log;
    if (graphicArea) graphicArea.innerHTML = data.svg;
  }

  steps.forEach((stepEl) => {
    stepEl.addEventListener('click', () => {
      activateStage(Number(stepEl.getAttribute('data-step')));
    });
  });

  const observer = new IntersectionObserver(
    (entries) => {
      entries.forEach((entry) => {
        if (entry.isIntersecting) {
          activateStage(Number(entry.target.getAttribute('data-step')));
        }
      });
    },
    { rootMargin: '-28% 0px -45% 0px', threshold: 0.15 }
  );

  steps.forEach((stepEl) => observer.observe(stepEl));
  activateStage(1);
})();

/* ============================================================
   11. NATIVE OS WORKSPACE FEATURE TABS
   ============================================================ */
(function initFeatureTabs() {
  const tabBtns = document.querySelectorAll('.tab-btn');
  const tabContents = document.querySelectorAll('.tab-content');
  if (!tabBtns.length || !tabContents.length) return;

  tabBtns.forEach((btn) => {
    btn.addEventListener('click', () => {
      const targetId = btn.getAttribute('data-tab');
      tabBtns.forEach((b) => b.classList.remove('active'));
      tabContents.forEach((c) => c.classList.remove('active'));

      btn.classList.add('active');
      const target = document.getElementById(targetId);
      if (target) target.classList.add('active');
    });
  });
})();

/* ============================================================
   12. BENTO GRID MICRO-UIS (HYBRID TOGGLE & FTS5 SELF-TYPING)
   ============================================================ */
(function initBentoMicroUIs() {
  // Interactive Hybrid Pill Toggle inside Bento Card 3
  const hybridToggle = document.getElementById('bento-hybrid-toggle');
  if (hybridToggle) {
    const encPill = hybridToggle.querySelector('.m-pill--enc');
    const fastPill = hybridToggle.querySelector('.m-pill--fast');
    hybridToggle.addEventListener('click', () => {
      if (encPill && fastPill) {
        encPill.classList.toggle('active');
        fastPill.classList.toggle('active');
      }
    });
  }

  // Self-typing SQLite FTS5 Search inside Bento Card 5
  const typingEl = document.getElementById('m-typing-text');
  if (!typingEl) return;

  const queries = [
    'SELECT * FROM files WHERE MATCH("audit");',
    'Z:\\Documents\\Financial_Audit_2026.pdf',
    'tag:portrait AND folder:"Family 4K"',
    'crypto:aes-256-gcm size:>500MB'
  ];

  let qIdx = 0;
  let cIdx = 0;
  let deleting = false;

  function tick() {
    const text = queries[qIdx];
    if (deleting) {
      cIdx--;
      typingEl.textContent = text.substring(0, cIdx);
      if (cIdx <= 0) {
        deleting = false;
        qIdx = (qIdx + 1) % queries.length;
        setTimeout(tick, 380);
        return;
      }
      setTimeout(tick, 28);
    } else {
      cIdx++;
      typingEl.textContent = text.substring(0, cIdx);
      if (cIdx >= text.length) {
        deleting = true;
        setTimeout(tick, 2200);
        return;
      }
      setTimeout(tick, 55);
    }
  }

  setTimeout(tick, 1200);
})();

/* ============================================================
   13. 5-PROVIDER CLOUD ECONOMICS RENT CALCULATOR
   ============================================================ */
(function initRentCalculator() {
  const slider = document.getElementById('storage-slider');
  const display = document.getElementById('storage-display');

  const gdriveCost = document.getElementById('gdrive-cost');
  const dropboxCost = document.getElementById('dropbox-cost');
  const icloudCost = document.getElementById('icloud-cost');
  const megaCost = document.getElementById('mega-cost');

  const gdriveBar = document.getElementById('gdrive-bar');
  const dropboxBar = document.getElementById('dropbox-bar');
  const icloudBar = document.getElementById('icloud-bar');
  const megaBar = document.getElementById('mega-bar');

  const savingsEl = document.getElementById('calc-savings');
  if (!slider) return;

  const MAX_ANNUAL_USD = 600;

  function setBarHeight(bar, cost) {
    if (!bar) return;
    const pct = clamp((cost / MAX_ANNUAL_USD) * 100, 5, 100);
    bar.style.height = `${pct}%`;
  }

  function updateCalculator() {
    const gb = parseInt(slider.value, 10);

    if (display) {
      if (gb >= 1000) {
        const tb = (gb / 1000).toFixed(1);
        display.textContent = `${parseFloat(tb)} TB`;
      } else {
        display.textContent = `${gb} GB`;
      }
    }

    // Annual USD estimates across commercial tiers
    const gCost = gb <= 200 ? 30 : gb <= 2000 ? 100 : Math.round(100 + ((gb - 2000) / 1000) * 50);
    const dCost = gb <= 2000 ? 120 : Math.round(120 + ((gb - 2000) / 1000) * 60);
    const iCost = gb <= 200 ? 36 : gb <= 2000 ? 120 : Math.round(120 + ((gb - 2000) / 1000) * 60);
    const mCost = gb <= 400 ? 60 : gb <= 2000 ? 120 : Math.round(120 + ((gb - 2000) / 1000) * 45);

    if (gdriveCost) gdriveCost.textContent = `$${gCost}`;
    if (dropboxCost) dropboxCost.textContent = `$${dCost}`;
    if (icloudCost) icloudCost.textContent = `$${iCost}`;
    if (megaCost) megaCost.textContent = `$${mCost}`;

    setBarHeight(gdriveBar, gCost);
    setBarHeight(dropboxBar, dCost);
    setBarHeight(icloudBar, iCost);
    setBarHeight(megaBar, mCost);

    const lowestCommercial = Math.min(gCost, dCost, iCost, mCost);
    if (savingsEl) {
      savingsEl.textContent = `$${lowestCommercial}`;
    }

    const min = parseInt(slider.min, 10);
    const max = parseInt(slider.max, 10);
    const pct = ((gb - min) / (max - min)) * 100;
    const isLight = document.documentElement.getAttribute('data-theme') === 'light';
    const trackColor = isLight ? 'rgba(15, 23, 42, 0.10)' : 'rgba(255, 255, 255, 0.08)';
    const fillColor = isLight ? '#2563EB' : '#38BDF8';
    slider.style.background = `linear-gradient(90deg, ${fillColor} ${pct}%, ${trackColor} ${pct}%)`;
  }

  slider.addEventListener('input', updateCalculator);
  window.addEventListener('themeChanged', updateCalculator);
  updateCalculator();
})();

/* ============================================================
   14. SPLIT-COLUMN ENGINEERING FAQ ACCORDION
   ============================================================ */
(function initFAQ() {
  const items = document.querySelectorAll('.faq-item');
  items.forEach((item) => {
    const btn = item.querySelector('.faq-question');
    if (!btn) return;

    btn.addEventListener('click', () => {
      const isOpen = item.classList.contains('open');
      items.forEach((other) => other.classList.remove('open'));
      if (!isOpen) item.classList.add('open');
    });
  });
})();

/* ============================================================
   15. INTERACTIVE COMMAND PALETTE (CTRL + K / CMD + K)
   ============================================================ */
(function initCommandPalette() {
  const modal = document.getElementById('cmd-modal');
  const triggerBtn = document.getElementById('cmd-palette-trigger');
  const closeBtn = document.getElementById('cmd-close-btn');
  const searchInput = document.getElementById('cmd-search-input');
  const resultItems = document.querySelectorAll('.cmd-result-item');
  if (!modal) return;

  function openPalette() {
    modal.classList.add('active');
    modal.setAttribute('aria-hidden', 'false');
    document.body.style.overflow = 'hidden';
    if (searchInput) {
      searchInput.value = '';
      resultItems.forEach((item) => {
        item.style.display = 'flex';
      });
      setTimeout(() => searchInput.focus(), 40);
    }
  }

  function closePalette() {
    modal.classList.remove('active');
    modal.setAttribute('aria-hidden', 'true');
    document.body.style.overflow = '';
  }

  if (triggerBtn) {
    triggerBtn.addEventListener('click', openPalette);
  }

  if (closeBtn) {
    closeBtn.addEventListener('click', closePalette);
  }

  modal.addEventListener('click', (e) => {
    if (e.target === modal) closePalette();
  });

  // Global Keyboard Shortcut: Ctrl + K or Cmd + K
  document.addEventListener('keydown', (e) => {
    if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'k') {
      e.preventDefault();
      if (modal.classList.contains('active')) {
        closePalette();
      } else {
        openPalette();
      }
    } else if (e.key === 'Escape' && modal.classList.contains('active')) {
      closePalette();
    }
  });

  // Live Command Filtering
  if (searchInput) {
    searchInput.addEventListener('input', () => {
      const query = searchInput.value.trim().toLowerCase();
      resultItems.forEach((item) => {
        const text = item.textContent.toLowerCase();
        item.style.display = text.includes(query) ? 'flex' : 'none';
      });
    });
  }

  // Command Execution
  resultItems.forEach((item) => {
    item.addEventListener('click', () => {
      const action = item.getAttribute('data-action');
      const target = item.getAttribute('data-target');
      closePalette();

      if (action === 'download' && typeof window.aeroOpenDownloadModal === 'function') {
        window.aeroOpenDownloadModal();
      } else if (action === 'theme' && typeof window.aeroToggleTheme === 'function') {
        window.aeroToggleTheme();
      } else if (action === 'explode' && typeof window.aeroToggleExplode === 'function') {
        window.aeroToggleExplode();
        const stage = document.getElementById('stage-3d-wrap');
        if (stage) stage.scrollIntoView({ behavior: 'smooth', block: 'center' });
      } else if (action === 'copy-win') {
        navigator.clipboard.writeText('net use Z: http://127.0.0.1:49188 /persistent:no');
      } else if (action === 'jump' && target) {
        const section = document.querySelector(target);
        if (section) section.scrollIntoView({ behavior: 'smooth' });
      }
    });
  });

  window.aeroOpenCommandPalette = openPalette;
})();

/* ============================================================
   16. DOWNLOAD MODAL & SCROLL REVEAL OBSERVER
   ============================================================ */
(function initDownloadModalAndReveals() {
  const downloadModal = document.getElementById('download-modal');
  const openBtns = document.querySelectorAll('.open-download-modal');
  const closeBtn = document.getElementById('modal-close');

  function openDownload() {
    if (!downloadModal) return;
    downloadModal.classList.add('active');
    document.body.style.overflow = 'hidden';
  }

  function closeDownload() {
    if (!downloadModal) return;
    downloadModal.classList.remove('active');
    document.body.style.overflow = '';
  }

  openBtns.forEach((btn) => {
    btn.addEventListener('click', (e) => {
      e.preventDefault();
      openDownload();
    });
  });

  if (closeBtn) {
    closeBtn.addEventListener('click', closeDownload);
  }

  if (downloadModal) {
    downloadModal.addEventListener('click', (e) => {
      if (e.target === downloadModal) closeDownload();
    });
  }

  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && downloadModal && downloadModal.classList.contains('active')) {
      closeDownload();
    }
  });

  window.aeroOpenDownloadModal = openDownload;

  // Scroll Reveal Observer
  const revealEls = document.querySelectorAll('.reveal-section');
  if (revealEls.length) {
    const observer = new IntersectionObserver(
      (entries) => {
        entries.forEach((entry) => {
          if (entry.isIntersecting) {
            entry.target.classList.add('revealed');
            observer.unobserve(entry.target);
          }
        });
      },
      { threshold: 0.08 }
    );

    revealEls.forEach((el) => observer.observe(el));
  }
})();
import { test, expect } from '@playwright/test';
import AxeBuilder from '@axe-core/playwright';

const WCAG_TAGS = ['wcag2a', 'wcag2aa', 'wcag21aa', 'wcag22aa'];
const PAGES = [
  { name: 'index', path: '/' },
  { name: '404', path: '/404.html' },
];

const MODES = [
  {
    name: 'light',
    media: { media: 'screen', colorScheme: 'light', contrast: 'no-preference', forcedColors: 'none' },
  },
  {
    name: 'dark',
    media: { media: 'screen', colorScheme: 'dark', contrast: 'no-preference', forcedColors: 'none' },
  },
  {
    name: 'high-contrast-light',
    media: { media: 'screen', colorScheme: 'light', contrast: 'more', forcedColors: 'none' },
  },
  {
    name: 'high-contrast-dark',
    media: { media: 'screen', colorScheme: 'dark', contrast: 'more', forcedColors: 'none' },
  },
  {
    name: 'forced-colors',
    media: { media: 'screen', colorScheme: 'light', contrast: 'no-preference', forcedColors: 'active' },
  },
  {
    name: 'print-from-dark',
    media: { media: 'print', colorScheme: 'dark', contrast: 'no-preference', forcedColors: 'none' },
  },
];

function formatViolations(violations) {
  return violations
    .map((v) => {
      const nodes = v.nodes.map((n) => `  - ${n.target.join(' ')}: ${n.failureSummary}`).join('\n');
      return `[${v.id}] (${v.impact}) ${v.help}\n${nodes}`;
    })
    .join('\n\n');
}

function parseRgb(color) {
  const match = color.match(/rgba?\(\s*([\d.]+)[,\s]+([\d.]+)[,\s]+([\d.]+)(?:[,\s/]+([\d.]+))?\s*\)/i);
  if (!match) return null;
  return {
    r: Number(match[1]),
    g: Number(match[2]),
    b: Number(match[3]),
    a: match[4] === undefined ? 1 : Number(match[4]),
  };
}

function relativeLuminance({ r, g, b }) {
  const toLinear = (c) => {
    const s = c / 255;
    return s <= 0.03928 ? s / 12.92 : ((s + 0.055) / 1.055) ** 2.4;
  };
  return 0.2126 * toLinear(r) + 0.7152 * toLinear(g) + 0.0722 * toLinear(b);
}

function contrastRatio(fg, bg) {
  const l1 = relativeLuminance(fg);
  const l2 = relativeLuminance(bg);
  const lighter = Math.max(l1, l2);
  const darker = Math.min(l1, l2);
  return (lighter + 0.05) / (darker + 0.05);
}

for (const pageDef of PAGES) {
  for (const mode of MODES) {
    test(`${pageDef.name} passes WCAG 2.2 A/AA axe-core scan in ${mode.name} mode`, async ({ page }) => {
      await page.emulateMedia(mode.media);
      await page.goto(pageDef.path, { waitUntil: 'networkidle' });

      const results = await new AxeBuilder({ page }).withTags(WCAG_TAGS).analyze();
      expect(results.violations, formatViolations(results.violations)).toEqual([]);
    });
  }
}

test('print media in dark color scheme preserves >= 4.5:1 text contrast on #ffffff', async ({ page }) => {
  await page.emulateMedia({ media: 'print', colorScheme: 'dark', forcedColors: 'none' });
  await page.goto('/', { waitUntil: 'networkidle' });

  const samples = await page.evaluate(() => {
    const selectors = [
      { label: 'body', selector: 'body' },
      { label: 'hero-description (muted)', selector: '.hero-description' },
      { label: 'eyebrow (accent)', selector: '.eyebrow' },
      { label: 'wikilink (accent)', selector: '.wikilink' },
      { label: 'release-note link (accent)', selector: '.release-note a' },
    ];
    return selectors.map(({ label, selector }) => {
      const el = document.querySelector(selector);
      const style = el ? getComputedStyle(el) : null;
      return {
        label,
        color: style?.color || null,
        backgroundColor: style?.backgroundColor || null,
      };
    });
  });

  const white = { r: 255, g: 255, b: 255, a: 1 };
  for (const sample of samples) {
    const fg = parseRgb(sample.color || '');
    expect(fg, `Could not parse color for ${sample.label}: ${sample.color}`).not.toBeNull();
    const ratio = contrastRatio(fg, white);
    expect(ratio, `${sample.label} print contrast (${sample.color} on #ffffff) is ${ratio.toFixed(2)}:1`).toBeGreaterThanOrEqual(4.5);
  }
});

test('demo-controls interactive toggle works and active state has 3:1+ visible border', async ({ page }) => {
  for (const colorScheme of ['light', 'dark']) {
    await page.emulateMedia({ media: 'screen', colorScheme, forcedColors: 'none' });
    await page.goto('/', { waitUntil: 'networkidle' });

    const controls = page.locator('.demo-controls');
    const previewBtn = controls.locator('button[data-mode="preview"]');
    const sourceBtn = controls.locator('button[data-mode="source"]');
    const previewPane = page.locator('#preview-example');
    const sourcePane = page.locator('#source-example');
    const modeStatus = page.locator('#mode-status');

    await expect(controls).toBeVisible();
    await expect(previewBtn).toHaveAttribute('aria-pressed', 'true');
    await expect(sourceBtn).toHaveAttribute('aria-pressed', 'false');
    await expect(previewPane).toBeVisible();
    await expect(sourcePane).toBeHidden();
    await expect(modeStatus).toHaveText('Preview example');

    // Check active button visible border contrast (>= 3:1 against adjacent surface)
    const borderCheck = await page.evaluate(() => {
      const btn = document.querySelector('.demo-controls button[aria-pressed="true"]');
      const btnStyle = getComputedStyle(btn);
      const editorStyle = getComputedStyle(document.querySelector('.demo-editor'));
      return {
        borderWidth: parseFloat(btnStyle.borderTopWidth),
        borderStyle: btnStyle.borderTopStyle,
        borderColor: btnStyle.borderTopColor,
        surfaceColor: editorStyle.backgroundColor,
      };
    });
    expect(borderCheck.borderWidth).toBeGreaterThanOrEqual(1);
    expect(borderCheck.borderStyle).not.toBe('none');
    const borderRgb = parseRgb(borderCheck.borderColor);
    const surfaceRgb = parseRgb(borderCheck.surfaceColor);
    expect(borderRgb).not.toBeNull();
    expect(surfaceRgb).not.toBeNull();
    const ratio = contrastRatio(borderRgb, surfaceRgb);
    expect(
      ratio,
      `${colorScheme} active .demo-controls border contrast (${borderCheck.borderColor} on ${borderCheck.surfaceColor}) is ${ratio.toFixed(2)}:1`
    ).toBeGreaterThanOrEqual(3.0);

    // Toggle to Source and back to Preview
    await sourceBtn.click();
    await expect(sourceBtn).toHaveAttribute('aria-pressed', 'true');
    await expect(previewBtn).toHaveAttribute('aria-pressed', 'false');
    await expect(sourcePane).toBeVisible();
    await expect(previewPane).toBeHidden();
    await expect(modeStatus).toHaveText('Source example');

    await previewBtn.click();
    await expect(previewBtn).toHaveAttribute('aria-pressed', 'true');
    await expect(sourceBtn).toHaveAttribute('aria-pressed', 'false');
    await expect(previewPane).toBeVisible();
    await expect(sourcePane).toBeHidden();
    await expect(modeStatus).toHaveText('Preview example');
  }
});

const VIEWPORTS = [
  { name: 'desktop', width: 1280, height: 800 },
  { name: 'mobile', width: 390, height: 844 },
];

for (const pageDef of PAGES) {
  for (const vp of VIEWPORTS) {
    test(`${pageDef.name} at 200% root font-size on ${vp.name} (${vp.width}px) has zero horizontal overflow and no clipped interactive controls`, async ({ page }) => {
      await page.setViewportSize({ width: vp.width, height: vp.height });
      await page.goto(pageDef.path, { waitUntil: 'networkidle' });

      await page.evaluate(() => {
        document.documentElement.style.fontSize = '200%';
      });

      const layoutReport = await page.evaluate(() => {
        const doc = document.documentElement;
        const overflowX = doc.scrollWidth - doc.clientWidth;

        const clippedControls = [];
        const interactive = document.querySelectorAll('a, button, summary');
        for (const el of interactive) {
          const style = getComputedStyle(el);
          if (style.display === 'none' || style.visibility === 'hidden') continue;
          if (el.classList.contains('skip-link')) continue;
          const rect = el.getBoundingClientRect();
          if (rect.width === 0 || rect.height === 0) continue;

          if (rect.right > doc.clientWidth + 1 || rect.left < -1) {
            clippedControls.push({
              text: el.textContent?.trim().slice(0, 40),
              reason: `outside viewport (left=${rect.left.toFixed(1)}, right=${rect.right.toFixed(1)}, viewport=${doc.clientWidth})`,
            });
          }
          if (
            (style.overflowX === 'hidden' || style.overflowX === 'clip') &&
            el.scrollWidth > el.clientWidth + 2
          ) {
            clippedControls.push({
              text: el.textContent?.trim().slice(0, 40),
              reason: `horizontal clip (scrollWidth=${el.scrollWidth}, clientWidth=${el.clientWidth})`,
            });
          }
          if (
            (style.overflowY === 'hidden' || style.overflowY === 'clip') &&
            el.scrollHeight > el.clientHeight + 2
          ) {
            clippedControls.push({
              text: el.textContent?.trim().slice(0, 40),
              reason: `vertical clip (scrollHeight=${el.scrollHeight}, clientHeight=${el.clientHeight})`,
            });
          }
        }

        return {
          scrollWidth: doc.scrollWidth,
          clientWidth: doc.clientWidth,
          overflowX,
          clippedControls,
        };
      });

      expect(
        layoutReport.overflowX,
        `Horizontal overflow detected: scrollWidth=${layoutReport.scrollWidth} > clientWidth=${layoutReport.clientWidth}`
      ).toBeLessThanOrEqual(0);
      expect(layoutReport.clippedControls, JSON.stringify(layoutReport.clippedControls, null, 2)).toEqual([]);

      if (pageDef.name === 'index') {
        const sourceBtn = page.locator('.demo-controls button[data-mode="source"]');
        const previewBtn = page.locator('.demo-controls button[data-mode="preview"]');
        await sourceBtn.click();
        await expect(sourceBtn).toHaveAttribute('aria-pressed', 'true');
        await expect(page.locator('#source-example')).toBeVisible();
        await previewBtn.click();
        await expect(previewBtn).toHaveAttribute('aria-pressed', 'true');
        await expect(page.locator('#preview-example')).toBeVisible();
      }
    });
  }
}

test('progressive enhancement works when JavaScript is disabled', async ({ browser }) => {
  const context = await browser.newContext({ javaScriptEnabled: false });
  const page = await context.newPage();
  await page.goto('/', { waitUntil: 'networkidle' });

  await expect(page.locator('#preview-example')).toBeVisible();
  await expect(page.locator('#source-example')).toBeHidden();
  await expect(page.locator('.demo-controls')).toBeHidden();
  await context.close();
});

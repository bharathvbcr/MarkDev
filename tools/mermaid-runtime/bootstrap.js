// Offline hydration bootstrap for MarkDev HTML exports and vault sites.
// Expects `mermaid` and `DOMPurify` to be in scope (bundled before this script).
(function () {
  "use strict";

  var mermaidApi =
    (typeof mermaid !== "undefined" && mermaid) ||
    (typeof globalThis !== "undefined" && globalThis.mermaid);
  var purifyApi =
    (typeof DOMPurify !== "undefined" && DOMPurify) ||
    (typeof globalThis !== "undefined" && globalThis.DOMPurify);

  if (!mermaidApi || !purifyApi) {
    return;
  }

  var FORBID_TAGS = ["script", "foreignObject", "iframe", "object", "embed"];
  var FORBID_ATTR = [
    "onload",
    "onerror",
    "onclick",
    "onmouseover",
    "onmouseout",
    "onfocus",
    "onblur",
    "onanimationstart",
    "ontransitionend",
  ];

  // Strip external <use> links and any active URL schemes inside SVG attributes.
  purifyApi.addHook("uponSanitizeAttribute", function (node, data) {
    var attrName = (data.attrName || "").toLowerCase();
    var value = (data.attrValue || "").trim();
    if (attrName.startsWith("on")) {
      data.keepAttr = false;
      return;
    }
    if (attrName === "href" || attrName === "xlink:href") {
      if (node.tagName && node.tagName.toLowerCase() === "use") {
        if (!value.startsWith("#")) {
          data.keepAttr = false;
          return;
        }
      } else if (/^(?:javascript|vbscript|data):/i.test(value.replace(/[\u0000-\u0020]+/g, ""))) {
        data.keepAttr = false;
        return;
      }
    }
  });

  function sanitizeSvg(svg) {
    return purifyApi.sanitize(svg, {
      USE_PROFILES: { svg: true, svgFilters: true },
      FORBID_TAGS: FORBID_TAGS,
      FORBID_ATTR: FORBID_ATTR,
      ALLOW_UNKNOWN_PROTOCOLS: false,
    });
  }

  function detectDiagramType(source) {
    var lines = String(source || "").split(/\r?\n/);
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i].trim();
      if (!line || line.startsWith("%%")) continue;
      var token = line.split(/[\s({[]/)[0];
      if (token) return token;
    }
    return "diagram";
  }

  function cleanupMermaidErrorNodes(renderId) {
    var stray = document.getElementById("d" + renderId) || document.getElementById(renderId);
    if (stray && stray.parentNode === document.body) {
      stray.parentNode.removeChild(stray);
    }
    var errorNodes = document.querySelectorAll('body > svg[aria-roledescription="error"]');
    for (var i = 0; i < errorNodes.length; i++) {
      errorNodes[i].remove();
    }
  }

  function createEl(tag, className, text) {
    var el = document.createElement(tag);
    if (className) el.className = className;
    if (typeof text === "string") el.textContent = text;
    return el;
  }

  function formatErrorMessage(err) {
    var raw =
      (err && typeof err.message === "string" && err.message) ||
      (err && typeof err.str === "string" && err.str) ||
      String(err || "Invalid Mermaid syntax");
    var firstLine = raw.split(/\r?\n/)[0].trim();
    return firstLine || "Invalid Mermaid syntax";
  }

  function buildToolbar(figure, diagramType, sourceText, previewEl, preEl, hasDiagram) {
    var bar = createEl("div", "mermaid-toolbar");

    var left = createEl("div", "mermaid-toolbar-meta");
    var dot = createEl("span", "mermaid-dot");
    dot.setAttribute("aria-hidden", "true");
    var label = createEl("span", "mermaid-label", "Mermaid");
    var typeBadge = createEl("span", "mermaid-type", diagramType);
    left.appendChild(dot);
    left.appendChild(label);
    left.appendChild(typeBadge);

    var right = createEl("div", "mermaid-toolbar-actions");

    if (hasDiagram && previewEl) {
      var zoom = 1;
      var zoomGroup = createEl("div", "mermaid-zoom");
      var zoomOut = createEl("button", "mermaid-btn", "−");
      zoomOut.type = "button";
      zoomOut.setAttribute("aria-label", "Zoom out");
      var zoomLabel = createEl("span", "mermaid-zoom-label", "100%");
      var zoomIn = createEl("button", "mermaid-btn", "+");
      zoomIn.type = "button";
      zoomIn.setAttribute("aria-label", "Zoom in");

      function applyZoom(next) {
        zoom = Math.max(0.5, Math.min(2.0, Math.round(next * 10) / 10));
        zoomLabel.textContent = Math.round(zoom * 100) + "%";
        var inner = previewEl.querySelector(".mermaid-canvas");
        if (inner) {
          inner.style.transform = zoom === 1 ? "" : "scale(" + zoom + ")";
        }
      }

      zoomOut.addEventListener("click", function () {
        applyZoom(zoom - 0.1);
      });
      zoomIn.addEventListener("click", function () {
        applyZoom(zoom + 0.1);
      });
      zoomGroup.appendChild(zoomOut);
      zoomGroup.appendChild(zoomLabel);
      zoomGroup.appendChild(zoomIn);
      right.appendChild(zoomGroup);

      var seg = createEl("div", "mermaid-toggle");
      seg.setAttribute("role", "group");
      seg.setAttribute("aria-label", "Diagram view");
      var btnDiagram = createEl("button", "mermaid-btn is-active", "Diagram");
      btnDiagram.type = "button";
      btnDiagram.setAttribute("aria-pressed", "true");
      var btnSource = createEl("button", "mermaid-btn", "Source");
      btnSource.type = "button";
      btnSource.setAttribute("aria-pressed", "false");

      function setMode(mode) {
        var showSource = mode === "source";
        previewEl.hidden = showSource;
        preEl.hidden = !showSource;
        btnDiagram.classList.toggle("is-active", !showSource);
        btnSource.classList.toggle("is-active", showSource);
        btnDiagram.setAttribute("aria-pressed", String(!showSource));
        btnSource.setAttribute("aria-pressed", String(showSource));
        figure.setAttribute("data-mermaid-view", mode);
      }

      btnDiagram.addEventListener("click", function () {
        setMode("diagram");
      });
      btnSource.addEventListener("click", function () {
        setMode("source");
      });
      seg.appendChild(btnDiagram);
      seg.appendChild(btnSource);
      right.appendChild(seg);
    }

    var copyBtn = createEl("button", "mermaid-copy-btn", "Copy");
    copyBtn.type = "button";
    copyBtn.setAttribute("aria-label", "Copy Mermaid source");
    copyBtn.addEventListener("click", function () {
      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(sourceText).then(function () {
          copyBtn.textContent = "Copied";
          setTimeout(function () {
            copyBtn.textContent = "Copy";
          }, 1800);
        });
      }
    });
    right.appendChild(copyBtn);

    bar.appendChild(left);
    bar.appendChild(right);
    return bar;
  }

  async function hydrateAll() {
    var dark =
      typeof window !== "undefined" &&
      window.matchMedia &&
      window.matchMedia("(prefers-color-scheme: dark)").matches;

    mermaidApi.initialize({
      startOnLoad: false,
      securityLevel: "strict",
      theme: dark ? "dark" : "default",
      htmlLabels: false,
      flowchart: { htmlLabels: false },
      class: { htmlLabels: false },
      state: { htmlLabels: false },
      suppressErrorRendering: true,
    });

    var figures = document.querySelectorAll("figure.mermaid-block");
    for (var i = 0; i < figures.length; i++) {
      var figure = figures[i];
      if (figure.getAttribute("data-mermaid-hydrated") === "true") continue;
      var preEl = figure.querySelector("pre");
      var codeEl = preEl && preEl.querySelector("code.language-mermaid");
      if (!preEl || !codeEl) continue;

      var sourceText = codeEl.textContent || "";
      var diagramType = detectDiagramType(sourceText);
      var renderId = "markdev-mermaid-" + i + "-" + Math.random().toString(36).slice(2, 8);
      figure.setAttribute("data-mermaid-hydrated", "true");

      try {
        var result = await mermaidApi.render(renderId, sourceText);
        cleanupMermaidErrorNodes(renderId);
        var cleanSvg = sanitizeSvg(result && result.svg ? result.svg : "");
        if (!cleanSvg || cleanSvg.indexOf("<svg") === -1) {
          throw new Error("Mermaid produced empty SVG output");
        }

        var previewEl = createEl("div", "mermaid-preview");
        var canvasEl = createEl("div", "mermaid-canvas");
        canvasEl.innerHTML = cleanSvg;
        previewEl.appendChild(canvasEl);

        var toolbar = buildToolbar(figure, diagramType, sourceText, previewEl, preEl, true);
        figure.insertBefore(toolbar, preEl);
        figure.insertBefore(previewEl, preEl);
        preEl.hidden = true;
        figure.setAttribute("data-mermaid-state", "rendered");
        figure.setAttribute("data-mermaid-view", "diagram");
      } catch (err) {
        cleanupMermaidErrorNodes(renderId);
        var errorToolbar = buildToolbar(figure, diagramType, sourceText, null, preEl, false);
        var banner = createEl("div", "mermaid-error");
        banner.setAttribute("role", "alert");
        var title = createEl("strong", "mermaid-error-title", "Mermaid syntax error: ");
        var detail = createEl("span", "mermaid-error-detail", formatErrorMessage(err));
        banner.appendChild(title);
        banner.appendChild(detail);
        figure.insertBefore(errorToolbar, preEl);
        figure.insertBefore(banner, preEl);
        preEl.hidden = false;
        figure.setAttribute("data-mermaid-state", "error");
        figure.setAttribute("data-mermaid-view", "source");
      }
    }
  }

  function start() {
    window.__markdevMermaidReady = hydrateAll();
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", start, { once: true });
  } else {
    start();
  }
})();

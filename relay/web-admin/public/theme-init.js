// Paints the saved theme before first paint, so the page never flashes the
// wrong palette while the app loads. A separate file because the relay's
// Content-Security-Policy allows no inline script. Only the fixed theme
// variables are written, and only #RRGGBB values. Keys and defaults match
// src/components/theme-provider.tsx.
(function () {
  var ALLOWED = ["--background", "--foreground", "--card", "--card-foreground", "--popover", "--popover-foreground", "--primary", "--primary-foreground", "--secondary", "--secondary-foreground", "--muted", "--muted-foreground", "--accent", "--accent-foreground", "--destructive", "--border", "--input", "--ring", "--surface", "--raised", "--text-2", "--brand", "--brand-foreground", "--positive", "--negative", "--warning", "--chart-1", "--chart-2", "--chart-3", "--chart-4", "--chart-5", "--sidebar", "--sidebar-foreground", "--sidebar-primary", "--sidebar-primary-foreground", "--sidebar-accent", "--sidebar-accent-foreground", "--sidebar-border", "--sidebar-ring"]
  var root = document.documentElement
  try {
    var mode = localStorage.getItem("rctl.theme")
    // A fresh browser opens light; the console before this one stored
    // "dark" or "warm" under its own key.
    if (mode !== "light" && mode !== "dark" && mode !== "system")
      mode = localStorage.getItem("rctl-theme") === "dark" ? "dark" : "light"
    var dark = mode === "dark" || (mode === "system" && matchMedia("(prefers-color-scheme: dark)").matches)
    root.classList.add(dark ? "dark" : "light")
    var cache = JSON.parse(localStorage.getItem("rctl.theme.cache") || "null")
    // Caches written before the current built-in palettes are ignored.
    var entry = cache && cache.v === 3 && cache[dark ? "dark" : "light"]
    // The browser's bar: the page's tone (surface) on a phone, the
    // background around the inset page from the desktop layout up.
    var DEFAULT_BAR = {
      dark: { page: "#17171A", chrome: "#0F0F11" },
      light: { page: "#FFFFFF", chrome: "#F3F3F5" },
    }
    var bar = DEFAULT_BAR[dark ? "dark" : "light"]
    var hex = /^#[0-9A-Fa-f]{6}$/
    if (entry && entry.vars && typeof entry.vars === "object") {
      var page = entry.vars["--card"]
      var chrome = entry.vars["--background"]
      bar = {
        page: typeof page === "string" && hex.test(page) ? page : bar.page,
        chrome: typeof chrome === "string" && hex.test(chrome) ? chrome : bar.chrome,
      }
      for (var i = 0; i < ALLOWED.length; i++) {
        var v = entry.vars[ALLOWED[i]]
        if (typeof v !== "string" || !hex.test(v)) continue
        var n = parseInt(v.slice(1), 16)
        root.style.setProperty(ALLOWED[i], v)
        root.style.setProperty(ALLOWED[i] + "-rgb", (n >> 16 & 255) + " " + (n >> 8 & 255) + " " + (n & 255))
      }
    }
    var metas = document.querySelectorAll('meta[name="theme-color"]')
    for (var m = 0; m < metas.length; m++)
      metas[m].setAttribute("content", metas[m].getAttribute("data-tone") === "chrome" ? bar.chrome : bar.page)
  } catch {
    root.classList.add("light")
  }
})()

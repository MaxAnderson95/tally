try {
  document.documentElement.dataset.theme = localStorage.getItem("tally.theme") || "system";
} catch {}
function updateChrome() {
  const theme = document.documentElement.dataset.theme;
  for (const tag of document.querySelectorAll("meta[name=theme-color]")) {
    const scheme =
      theme === "dark" || theme === "light" ? theme : tag.media.includes("dark") ? "dark" : "light";
    tag.content = scheme === "dark" ? "#131c2c" : "#ffffff";
  }
}
updateChrome();
new MutationObserver(updateChrome).observe(document.documentElement, {
  attributeFilter: ["data-theme"],
});

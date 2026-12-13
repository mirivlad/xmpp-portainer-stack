// Only the display preference is stored; never credentials or connection data.
(() => {
  const key = "xmpp-stack-theme";
  let theme = "dark";
  try {
    if (localStorage.getItem(key) === "light") theme = "light";
  } catch {}
  const apply = () => {
    document.documentElement.dataset.theme = theme;
    document.querySelectorAll("[data-theme-toggle]").forEach((button) => {
      button.textContent = theme === "dark" ? "Светлая тема" : "Тёмная тема";
      button.setAttribute(
        "aria-label",
        theme === "dark" ? "Включить светлую тему" : "Включить тёмную тему",
      );
    });
  };
  apply();
  document.addEventListener("DOMContentLoaded", () => {
    apply();
    document.querySelectorAll("[data-theme-toggle]").forEach((button) => {
      button.addEventListener("click", () => {
        theme = theme === "dark" ? "light" : "dark";
        try {
          localStorage.setItem(key, theme);
        } catch {}
        apply();
      });
    });
  });
})();

// Runs in <head>, before the page is drawn, so neither the language nor the button flickers.
(() => {
  const DMG = "https://github.com/JeEonPark/Yuri/releases/latest/download/Yuri.dmg";
  const root = document.documentElement;
  const text = {
    ko: {
      title: "Yuri 유리 — 속이 비치는 작은 맥 브라우저",
      description: "세로 탭과 유리 질감을 갖춘 macOS용 WebKit 브라우저. 계정도, 분석 도구도 없는 오픈 소스입니다.",
    },
    en: {
      title: "Yuri — a see-through little browser for the Mac",
      description: "A native macOS browser built on WebKit, with vertical tabs and a lot of glass. Open source, with no account and no analytics.",
    },
  };
  const known = (code) => (Object.hasOwn(text, code ?? "") ? code : null);

  // The link (?lang=ko), then an earlier choice, then the browser's first language we have.
  function startLanguage() {
    let saved = null;
    try { saved = localStorage.getItem("lang"); } catch {}
    const preferred = (navigator.languages ?? [navigator.language]).map((l) => l.slice(0, 2).toLowerCase());
    return known(new URLSearchParams(location.search).get("lang")) ?? known(saved) ?? preferred.find(known) ?? "en";
  }

  function show(lang) {
    root.lang = lang;
    root.dataset.lang = lang;
    document.title = text[lang].title;
    document.querySelector('meta[name="description"]').content = text[lang].description;
    for (const button of document.querySelectorAll("[data-set-lang]")) {
      button.setAttribute("aria-pressed", String(button.dataset.setLang === lang));
    }
  }

  root.classList.add("js");
  root.dataset.release = DOWNLOAD_READY ? "ready" : "soon";
  show(startLanguage());

  document.addEventListener("DOMContentLoaded", () => {
    show(root.dataset.lang);
    for (const button of document.querySelectorAll("[data-set-lang]")) {
      button.addEventListener("click", () => {
        show(button.dataset.setLang);
        try { localStorage.setItem("lang", button.dataset.setLang); } catch {}
        // A ?lang= left in the address would undo the choice on reload.
        const url = new URL(location.href);
        if (url.searchParams.has("lang")) {
          url.searchParams.delete("lang");
          history.replaceState(null, "", url);
        }
      });
    }
    if (DOWNLOAD_READY) {
      const download = document.getElementById("download");
      download.href = DMG;
      download.removeAttribute("role");
      download.removeAttribute("aria-disabled");
    }
  });
})();

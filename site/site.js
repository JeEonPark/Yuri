if (DOWNLOAD_READY) {
  const link = document.getElementById("download");
  link.href = "https://github.com/JeEonPark/Yuri/releases/latest/download/Yuri.dmg";
  link.textContent = "Download";
  link.removeAttribute("role");
  link.removeAttribute("aria-disabled");
  document.getElementById("soon").remove();
}

// Try a color: the light behind the window and the window itself change together. A color's
// pictures load when it's pointed at, focused or picked, not before.
{
  const root = document.documentElement;
  const colors = document.querySelector(".colors");
  const stage = document.querySelector(".stage");
  const pictures = { blue: stage.firstElementChild };
  let picked = "blue";

  const picture = (color) => {
    if (!pictures[color]) {
      const copy = pictures.blue.cloneNode(true);
      for (const source of copy.querySelectorAll("source")) source.srcset = source.srcset.replace("blue", color);
      const image = copy.querySelector("img");
      image.src = image.getAttribute("src").replace("blue", color);
      pictures[color] = copy;
    }
    return pictures[color];
  };

  const pick = async (color) => {
    picked = color;
    const next = picture(color);
    try { await next.querySelector("img").decode(); } catch { /* the light still changes */ }
    if (picked !== color) return;
    root.dataset.color = color;
    if (stage.lastElementChild === next) return;
    // The new window fades in over the old one, which then leaves. (A timer, not the fade's own
    // end: a page nobody sees doesn't play it.)
    const time = matchMedia("(prefers-reduced-motion: reduce)").matches ? 0 : 450;
    stage.append(next);
    next.animate({ opacity: [0, 1] }, { duration: time, easing: "ease" });
    setTimeout(() => {
      if (picked === color) stage.replaceChildren(next);
    }, time);
  };

  for (const input of colors.querySelectorAll("input")) {
    input.checked = input.value === "blue";
    input.addEventListener("pointerenter", () => picture(input.value));
    input.addEventListener("focus", () => picture(input.value));
    input.addEventListener("change", () => pick(input.value));
  }
  colors.hidden = false;
}

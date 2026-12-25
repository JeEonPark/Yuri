if (DOWNLOAD_READY) {
  const link = document.getElementById("download");
  link.href = "https://github.com/JeEonPark/Yuri/releases/latest/download/Yuri.dmg";
  link.textContent = "Download";
  link.removeAttribute("role");
  link.removeAttribute("aria-disabled");
  document.getElementById("soon").remove();
}

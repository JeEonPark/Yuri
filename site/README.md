# Yuri's web page

One static page for <https://yuri.devjonny.me>. No build step, nothing loaded from other sites.

## Preview

```sh
python3 -m http.server 8000 --bind 127.0.0.1 --directory site
```

Open <http://127.0.0.1:8000>.

## Turn on the download button

After a GitHub release with `Yuri.dmg` is public, set this in `config.js`:

```js
const DOWNLOAD_READY = true;
```

The button then links to <https://github.com/JeEonPark/Yuri/releases/latest/download/Yuri.dmg>, and the note about there being no download goes away.

## Screenshots

`img/yuri-light.webp` and `img/yuri-dark.webp` are the real app, taken on a plain background. That background is `--page` in `style.css`; keep them the same so the picture's edges don't show.

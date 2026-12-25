# Yuri's web page

One static page for <https://yuri.devjonny.me>, in Korean and English. No build step, nothing loaded from other sites.

## Preview

```sh
python3 -m http.server 8000 --bind 127.0.0.1 --directory site
```

Open <http://127.0.0.1:8000>. `?lang=ko` or `?lang=en` picks a language.

## Turn on the download button

After a GitHub release with `Yuri.dmg` is public, set this in `config.js`:

```js
const DOWNLOAD_READY = true;
```

The button then links to <https://github.com/JeEonPark/Yuri/releases/latest/download/Yuri.dmg>, and the "coming soon" text goes away.

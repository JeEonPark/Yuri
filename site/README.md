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

## Pictures

They show the real app with example pages, in light and dark. The windows are cut out with their shadows, and `style.css` draws the color behind them. `*-m-*` are closer crops for phones. New photos need their credit in the footer.

The first picture comes in five colors (`hero-<color>-*`), each taken with that profile color set in Yuri. To add one: the pictures, a radio button in `index.html` and its colors in `style.css` (from `ProfileTint` in the app). `grain.png` keeps the background from showing bands.

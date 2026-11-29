# recent.mpv

Recently played menu backed by mpv's native watch history. The script itself is
still `recent.lua`, so mpv script messages keep using the `recent` name.

Requires mpv 0.40 or newer with `--save-watch-history`. The script does not keep
its own log: entries come from `watch-history-path` (`~~state/watch_history.jsonl`
by default) and are formatted exactly like the built-in `select-watch-history`
binding. No key bindings are added by this script; the native `g-h` and `g-w`
bindings are left untouched.

## uosc integration

With [uosc](https://github.com/tomasklaen/uosc) loaded, a control can open the
menu in uosc style:

```ini
command:history:script-message-to recent display-recent?Recently played
```

To add a keyless item to the uosc menu, put this in `input.conf`:

```ini
# script-message-to recent display-recent          #! Recently played
```

Without uosc, `display-recent` falls back to `script-binding
select/select-watch-history`.

## Menu actions

- Activate an entry: save the current position (optional) and load the file.
- `Delete` action or `del` key: remove that single entry from the history file
  after confirmation.

## Settings

`script-opts/recent.conf`:

- `write_watch_later=yes` — save the current file's position before switching.
- `prewarm_uosc=yes` — measure menu item widths once at startup so the first
  visible opening of the menu is fast.

Formatting and deduplication come from `script-opts/select.conf`
(`history_date_format`, `hide_history_duplicates`), the options used by the
native `select.lua`.

## License

GPL-3.0. See [LICENSE](LICENSE).

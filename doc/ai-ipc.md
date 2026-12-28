# scrcpy `--ai-ipc`

Native single-process AI control and inspection bus built directly into `scrcpy`.

## Launch

```bash
# Unix domain socket (recommended on macOS/Linux)
./run build --ai-ipc=/tmp/scrcpy-ai.sock

# Or localhost TCP
./run build --ai-ipc=127.0.0.1:27185

# Headless (no desktop window, video decoded only on-demand for screenshot)
./run build --no-window --ai-ipc=/tmp/scrcpy-ai.sock

# Zero-video ultra-lightweight (UI tree + control only)
./run build --no-video --ai-ipc=/tmp/scrcpy-ai.sock
```

## Protocol (NDJSON)

Each line sent over the socket is a JSON object with `id`, `cmd`, and command arguments. Each response is a single JSON line:

```json
{"id":1,"ok":true,"result":{...}}
```

### Supported Commands

- `ping`: health check
- `info`: device name, serial, active video size, video/control state
- `ui_tree` (`all_windows`, `include_not_important`): structured Android `UiAutomation` tree with indexed nodes `[id]`, text, resource IDs, flags, bounds, and center coordinates
- `node_action` (`action`, `node_id`, `text`): `click`, `long_click`, `focus`, `set_text`, `scroll_forward`, `scroll_backward`, `clear_focus`, `collapse`, `expand`, `back`, `home`, `recents`, `notifications`, `quick_settings`, `collapse_panels`
- `tap` / `long_press` (`x`, `y`, `space`: `"display"` | `"video"`, `duration_ms`)
- `swipe` (`x1`, `y1`, `x2`, `y2`, `space`: `"display"` | `"video"`, `duration_ms`)
- `scroll` (`x`, `y`, `hscroll`, `vscroll`)
- `input_text` (`text`, `mode`: `"auto"` | `"paste"` | `"key"`)
- `key` (`keycode`: name like `"back"`, `"home"`, `"enter"`, `"wakeup"`, or integer, `metastate`)
- `start_app` (`name`: package or `"?AppName"`, `force_stop`)
- `list_apps` (`include_system`)
- `screenshot` (`format`: `"jpeg"` | `"png"`, `max_dim`, `quality`, `out_path`)
- `display_power` (`on`)
- `rotate`
- `clipboard_set` (`text`, `paste`)

## MCP Server

A zero-dependency stdio MCP server is included in `mcp/scrcpy_ai_mcp.py`:

```bash
python3 mcp/scrcpy_ai_mcp.py /tmp/scrcpy-ai.sock
```

And a quick CLI helper in `mcp/scrcpy_ai_cli.py`:

```bash
python3 mcp/scrcpy_ai_cli.py ui_tree
python3 mcp/scrcpy_ai_cli.py start_app -p '{"name":"com.android.settings"}'
python3 mcp/scrcpy_ai_cli.py node_action -p '{"node_id":3,"action":"click"}'
```

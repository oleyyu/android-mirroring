#!/usr/bin/env python3
"""
Zero-dependency stdio MCP Server for scrcpy --ai-ipc.

Connects to a running scrcpy instance launched with --ai-ipc=<endpoint>
(e.g. /tmp/scrcpy-ai.sock or 127.0.0.1:27185) and exposes fast, Computer-Use-free
Android UI tree inspection, node actions, gestures, text input, app launch, and
on-demand frame capture tools.
"""

import json
import os
import socket
import sys
from typing import Any, Dict, List, Optional, Tuple


DEFAULT_ENDPOINT = os.environ.get("SCRCPY_AI_IPC", "/tmp/scrcpy-ai.sock")


class ScrcpyAiClient:
    def __init__(self, endpoint: str = DEFAULT_ENDPOINT) -> None:
        self.endpoint = endpoint
        self._sock: Optional[socket.socket] = None
        self._buf = b""
        self._req_id = 0

    def _connect(self) -> socket.socket:
        if self._sock is not None:
            return self._sock

        ep = self.endpoint
        if ep.startswith("unix:") or ep.startswith("/") or ep.startswith("./"):
            path = ep[5:] if ep.startswith("unix:") else ep
            sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            sock.connect(path)
        else:
            if ":" in ep:
                host, port_s = ep.rsplit(":", 1)
                host = host or "127.0.0.1"
            else:
                host, port_s = "127.0.0.1", ep
            sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            sock.connect((host, int(port_s)))

        sock.settimeout(30.0)
        self._sock = sock
        self._buf = b""
        return sock

    def close(self) -> None:
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
            self._sock = None
            self._buf = b""

    def call(self, cmd: str, **params: Any) -> Dict[str, Any]:
        self._req_id += 1
        payload: Dict[str, Any] = {"id": self._req_id, "cmd": cmd}
        for k, v in params.items():
            if v is not None:
                payload[k] = v

        line = (json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8")

        for attempt in range(2):
            try:
                sock = self._connect()
                sock.sendall(line)
                while b"\n" not in self._buf:
                    chunk = sock.recv(65536)
                    if not chunk:
                        raise ConnectionResetError("scrcpy AI IPC closed")
                    self._buf += chunk
                raw_line, self._buf = self._buf.split(b"\n", 1)
                resp = json.loads(raw_line.decode("utf-8"))
                return resp
            except (OSError, ConnectionResetError, BrokenPipeError):
                self.close()
                if attempt == 1:
                    raise

        raise RuntimeError("Unreachable")


def format_ui_tree(res: Dict[str, Any]) -> str:
    header = (
        f"display={res.get('display_id', 0)} "
        f"size={res.get('width', 0)}x{res.get('height', 0)} "
        f"rot={res.get('rotation', 0)} "
        f"pkg={res.get('package', '')} "
        f"nodes={res.get('node_count', 0)}"
    )
    if res.get("truncated"):
        header += " [truncated]"

    lines: List[str] = [header]
    for n in res.get("nodes", []):
        parts: List[str] = [f"[{n['id']}]", n.get("cls", "View")]
        if "txt" in n:
            parts.append(json.dumps(n["txt"], ensure_ascii=False))
        if "desc" in n:
            parts.append(f"desc={json.dumps(n['desc'], ensure_ascii=False)}")
        if "hint" in n:
            parts.append(f"hint={json.dumps(n['hint'], ensure_ascii=False)}")
        if "rid" in n:
            parts.append(f"rid={n['rid']}")
        if "pkg" in n:
            parts.append(f"pkg={n['pkg']}")
        c = n.get("c")
        if c:
            parts.append(f"c=({c[0]},{c[1]})")
        b = n.get("b")
        if b:
            parts.append(f"b=[{b[0]},{b[1]},{b[2]},{b[3]}]")

        flags = []
        for k, label in (
            ("click", "click"),
            ("lclick", "long_click"),
            ("edit", "edit"),
            ("scroll", "scroll"),
            ("check", "check"),
            ("checked", "checked"),
            ("focus", "focused"),
            ("sel", "selected"),
            ("pwd", "password"),
        ):
            if n.get(k):
                flags.append(label)
        if n.get("en") is False:
            flags.append("disabled")
        if flags:
            parts.append("[" + ",".join(flags) + "]")

        lines.append(" ".join(parts))

    return "\n".join(lines)


TOOLS: List[Dict[str, Any]] = [
    {
        "name": "android_info",
        "description": "Get connected Android device info, serial, video dimensions, and control availability.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "android_ui_tree",
        "description": (
            "Capture the current Android structured UI tree (fast, text-only, no screenshot needed). "
            "Returns indexed nodes [id] with text, resource-id, flags, and screen coordinates."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "all_windows": {"type": "boolean", "description": "Include system bars and non-focused windows."},
                "include_not_important": {"type": "boolean", "description": "Include layout wrapper nodes without text or actions."},
                "raw_json": {"type": "boolean", "description": "Return raw JSON instead of compact text summary."},
            },
        },
    },
    {
        "name": "android_node_action",
        "description": (
            "Execute a direct accessibility action on a node from the latest android_ui_tree, "
            "or a global navigation action (back, home, recents, notifications, quick_settings, collapse_panels)."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {
                    "type": "string",
                    "enum": [
                        "click", "long_click", "focus", "set_text",
                        "scroll_forward", "scroll_backward", "clear_focus",
                        "collapse", "expand", "back", "home", "recents",
                        "notifications", "quick_settings", "collapse_panels",
                    ],
                },
                "node_id": {"type": "integer", "description": "Node [id] from android_ui_tree (not needed for global actions)."},
                "text": {"type": "string", "description": "Text payload when action='set_text'."},
            },
            "required": ["action"],
        },
    },
    {
        "name": "android_tap",
        "description": "Tap at coordinates (default space='display' matches android_ui_tree; space='video' matches android_screenshot).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "x": {"type": "integer"},
                "y": {"type": "integer"},
                "space": {"type": "string", "enum": ["display", "video"], "default": "display"},
                "duration_ms": {"type": "integer", "default": 35},
            },
            "required": ["x", "y"],
        },
    },
    {
        "name": "android_long_press",
        "description": "Long-press at coordinates.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "x": {"type": "integer"},
                "y": {"type": "integer"},
                "space": {"type": "string", "enum": ["display", "video"], "default": "display"},
                "duration_ms": {"type": "integer", "default": 600},
            },
            "required": ["x", "y"],
        },
    },
    {
        "name": "android_swipe",
        "description": "Smoothly swipe/drag from (x1,y1) to (x2,y2). Waits until gesture completes on device.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "x1": {"type": "integer"},
                "y1": {"type": "integer"},
                "x2": {"type": "integer"},
                "y2": {"type": "integer"},
                "space": {"type": "string", "enum": ["display", "video"], "default": "display"},
                "duration_ms": {"type": "integer", "default": 300},
            },
            "required": ["x1", "y1", "x2", "y2"],
        },
    },
    {
        "name": "android_input_text",
        "description": "Input Unicode/Chinese/English text into the currently focused field (uses clipboard+paste by default).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "text": {"type": "string"},
                "mode": {"type": "string", "enum": ["auto", "paste", "key"], "default": "auto"},
            },
            "required": ["text"],
        },
    },
    {
        "name": "android_key",
        "description": "Press and release an Android key (e.g. 'back', 'home', 'enter', 'del', 'recents', 'wakeup', 'power', or numeric keycode).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "keycode": {"type": ["string", "integer"]},
                "metastate": {"type": "integer", "default": 0},
            },
            "required": ["keycode"],
        },
    },
    {
        "name": "android_start_app",
        "description": "Launch an app by package name (e.g. 'com.android.settings') or '?AppName' search.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "name": {"type": "string"},
                "force_stop": {"type": "boolean", "default": False},
            },
            "required": ["name"],
        },
    },
    {
        "name": "android_list_apps",
        "description": "List installed launchable apps on the Android device.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "include_system": {"type": "boolean", "default": False},
            },
        },
    },
    {
        "name": "android_screenshot",
        "description": (
            "Grab the latest decoded video frame directly from scrcpy (fast visual fallback when UI tree is empty/canvas). "
            "Returns an image content block unless out_path is provided."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "format": {"type": "string", "enum": ["jpeg", "png"], "default": "jpeg"},
                "max_dim": {"type": "integer", "default": 1024},
                "quality": {"type": "integer", "default": 80},
                "out_path": {"type": "string"},
            },
        },
    },
    {
        "name": "android_display_power",
        "description": "Turn the physical Android display off (false) or on (true) while mirroring continues.",
        "inputSchema": {
            "type": "object",
            "properties": {"on": {"type": "boolean"}},
            "required": ["on"],
        },
    },
    {
        "name": "android_rotate",
        "description": "Toggle device screen rotation between portrait and landscape.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
]


def handle_tool_call(client: ScrcpyAiClient, name: str, args: Dict[str, Any]) -> Tuple[List[Dict[str, Any]], bool]:
    cmd_map = {
        "android_info": "info",
        "android_ui_tree": "ui_tree",
        "android_node_action": "node_action",
        "android_tap": "tap",
        "android_long_press": "long_press",
        "android_swipe": "swipe",
        "android_input_text": "input_text",
        "android_key": "key",
        "android_start_app": "start_app",
        "android_list_apps": "list_apps",
        "android_screenshot": "screenshot",
        "android_display_power": "display_power",
        "android_rotate": "rotate",
    }
    cmd = cmd_map.get(name)
    if not cmd:
        return [{"type": "text", "text": f"Unknown tool: {name}"}], True

    raw_json = bool(args.get("raw_json", False))
    params = {k: v for k, v in args.items() if k != "raw_json"}
    resp = client.call(cmd, **params)

    if not resp.get("ok"):
        err = resp.get("error") or json.dumps(resp.get("result", {}), ensure_ascii=False)
        return [{"type": "text", "text": f"Error: {err}"}], True

    res = resp.get("result", {})
    if name == "android_ui_tree" and not raw_json:
        return [{"type": "text", "text": format_ui_tree(res)}], False

    if name == "android_screenshot" and "base64" in res:
        fmt = res.get("format", "jpeg")
        mime = "image/png" if fmt == "png" else "image/jpeg"
        b64 = res["base64"]
        meta = f"screenshot {res.get('width')}x{res.get('height')} ({fmt}, {res.get('bytes')} bytes)"
        return [
            {"type": "text", "text": meta},
            {"type": "image", "data": b64, "mimeType": mime},
        ], False

    return [{"type": "text", "text": json.dumps(res, ensure_ascii=False, indent=2)}], False


def main() -> None:
    endpoint = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_ENDPOINT
    client = ScrcpyAiClient(endpoint)

    for raw in sys.stdin:
        line = raw.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError as e:
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": str(e)}}) + "\n")
            sys.stdout.flush()
            continue

        req_id = req.get("id")
        method = req.get("method", "")
        params = req.get("params") or {}

        if req_id is None:
            # Notification (e.g. notifications/initialized)
            continue

        try:
            if method == "initialize":
                result: Any = {
                    "protocolVersion": "2024-11-05",
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "scrcpy-ai", "version": "1.0.0"},
                }
            elif method == "ping":
                result = {}
            elif method == "tools/list":
                result = {"tools": TOOLS}
            elif method == "tools/call":
                tool_name = params.get("name", "")
                tool_args = params.get("arguments") or {}
                content, is_error = handle_tool_call(client, tool_name, tool_args)
                result = {"content": content, "isError": is_error}
            else:
                sys.stdout.write(
                    json.dumps(
                        {
                            "jsonrpc": "2.0",
                            "id": req_id,
                            "error": {"code": -32601, "message": f"Method not found: {method}"},
                        }
                    )
                    + "\n"
                )
                sys.stdout.flush()
                continue

            sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": req_id, "result": result}, ensure_ascii=False) + "\n")
        except Exception as e:
            sys.stdout.write(
                json.dumps(
                    {
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {"content": [{"type": "text", "text": f"Error: {e}"}], "isError": True},
                    },
                    ensure_ascii=False,
                )
                + "\n"
            )
        sys.stdout.flush()


if __name__ == "__main__":
    main()

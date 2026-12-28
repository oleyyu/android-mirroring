#!/usr/bin/env python3
"""Quick CLI client for scrcpy --ai-ipc."""

import argparse
import json
import sys

from scrcpy_ai_mcp import DEFAULT_ENDPOINT, ScrcpyAiClient, format_ui_tree


def main() -> None:
    parser = argparse.ArgumentParser(description="Control Android via scrcpy --ai-ipc")
    parser.add_argument("--endpoint", "-e", default=DEFAULT_ENDPOINT, help="Unix socket path or host:port")
    parser.add_argument("cmd", help="Command name (ping, info, ui_tree, node_action, tap, swipe, input_text, key, start_app, list_apps, screenshot, ...)")
    parser.add_argument("--params", "-p", default="{}", help="JSON object of command parameters")
    parser.add_argument("--raw", action="store_true", help="Print raw JSON response")
    args = parser.parse_args()

    params = json.loads(args.params)
    client = ScrcpyAiClient(args.endpoint)
    resp = client.call(args.cmd, **params)

    if args.raw or args.cmd != "ui_tree" or not resp.get("ok"):
        print(json.dumps(resp, ensure_ascii=False, indent=2))
    else:
        print(format_ui_tree(resp.get("result", {})))

    if not resp.get("ok"):
        sys.exit(1)


if __name__ == "__main__":
    main()

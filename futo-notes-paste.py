#!/usr/bin/env python3
"""Read a bounded amount of text from the Wayland clipboard for the editor."""

import json
import os
import selectors
import subprocess
import sys
import time


MAX_CLIPBOARD_BYTES = 64 * 1024
CLIPBOARD_TIMEOUT_SECONDS = 2


def emit(ok, **values):
    print(json.dumps({"ok": ok, **values}, ensure_ascii=False))


def main():
    try:
        proc = subprocess.Popen(
            ["wl-paste", "--no-newline", "--type", "text"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            bufsize=0,
        )
    except Exception:
        emit(False, error="Could not read clipboard text.")
        return

    data = bytearray()
    too_large = False
    timed_out = False
    reached_eof = False
    selector = selectors.DefaultSelector()
    try:
        selector.register(proc.stdout, selectors.EVENT_READ)
        deadline = time.monotonic() + CLIPBOARD_TIMEOUT_SECONDS
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                timed_out = True
                break
            if not selector.select(remaining):
                timed_out = True
                break

            chunk = os.read(
                proc.stdout.fileno(),
                min(8192, MAX_CLIPBOARD_BYTES + 1 - len(data)),
            )
            if not chunk:
                reached_eof = True
                break
            data.extend(chunk)
            if len(data) > MAX_CLIPBOARD_BYTES:
                too_large = True
                break
    except Exception:
        emit(False, error="Could not read clipboard text.")
        return
    finally:
        selector.close()
        if proc.poll() is None:
            if reached_eof:
                try:
                    proc.wait(timeout=0.25)
                except subprocess.TimeoutExpired:
                    proc.kill()
            else:
                proc.kill()
        try:
            proc.wait(timeout=1)
        except subprocess.TimeoutExpired:
            pass
        if proc.stdout:
            proc.stdout.close()

    if too_large:
        emit(False, error="Clipboard text exceeds the 64 KiB paste limit.")
    elif timed_out:
        emit(False, error="Clipboard did not respond within 2 seconds.")
    elif proc.returncode != 0:
        emit(False, error="Could not read clipboard text.")
    else:
        emit(True, text=data.decode("utf-8", "replace"))


if __name__ == "__main__":
    main()

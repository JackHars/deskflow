#!/usr/bin/env python3
# SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
# SPDX-License-Identifier: MIT

"""Check the production Viewer's provisional-to-committed native window.

Run only in the disposable GNOME 50 container described by
gnome-provider-container.sh. This creates private buses, settings and a headless
compositor; fixture input never reaches the user's desktop. A native placement
must survive commit without replacing the exact owned Wayland window/surface.
"""

from __future__ import annotations

import argparse
import contextlib
import importlib.util
import json
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import traceback

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("qt_fixture", HERE / "gnome-qt-viewer-tests.py")
qt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(qt)
common = qt.common
require = common.require


def exercise_return_grab(processes, provider, ei, session, generation, token, association, native):
    """Prove Mutter receives a real title-bar drag on the promoted surface."""
    owner, = provider.bus("GetNameOwner", "(s)", (common.SERVICE,))
    events = []
    subscription = provider.connection.signal_subscribe(
        owner, common.SERVICE, "WindowDragChanged", common.OBJECT, None, provider.Gio.DBusSignalFlags.NONE,
        lambda _bus, _sender, _path, _interface, _signal, values: events.append(values.unpack()))

    def phase(name):
        context = provider.GLib.MainContext.default()
        for _ in range(32):
            if not context.pending():
                break
            context.iteration(False)
        return next((event[3] for event in events if event[:3] == (session, generation, association)
                     and event[3].get("phase") == name), None)

    left, top, width, _ = native["frameRect"]
    x, y = int(left + width / 2), int(top + 11)
    try:
        ei.sync(f"M {{request}} {x} {y}")
        ei.sync("D {request}")
        try:
            ei.sync(f"M {{request}} {x} {y + 24}")
            began = common.wait_for(processes, lambda: phase("begin"), "committed Mac title bar grab", timeout=3)
            ei.sync(f"M {{request}} {x} {y + 48}")
            moved = common.wait_for(processes, lambda: phase("motion"), "native downward drag", timeout=3)
        finally:
            ei.sync("U {request}")
        ended = common.wait_for(processes, lambda: phase("end"), "native drag release", timeout=3)
        after, = provider.call("GetViewer", "(sus)", (session, generation, token))
        require(all(after.get(key) == native[key] for key in ("surface", "window")) and
                began["grab"] == moved["grab"] == ended["grab"] and
                began["sequence"] < moved["sequence"] < ended["sequence"] and ended["buttonReleased"] is True
                and after["frameRect"][1] > top, f"The original committed window did not move: {events}, {after}")
        return {"begin": began, "motion": moved, "end": ended, "after": after}
    finally:
        provider.connection.signal_unsubscribe(subscription)


def run(binary, output, *, retina=False, scale=1.0, ultrawide=False, split=False):
    output.mkdir(parents=True, exist_ok=False)
    retina = retina or ultrawide or split
    screen_width, screen_height = (3440, 1440) if ultrawide else (1280, 720)
    logical = [2517, 1048] if ultrawide else [560, 334]
    pixels = [3840, 1598] if ultrawide else [1120, 668]
    report = {"status": "failed", "scope": "owned production Qt Viewer in private headless GNOME50",
              "physicalInput": False, "productionInputAuthority": False, "retina": retina, "qtScale": scale,
              "ultrawide": ultrawide, "split": split}
    try:
        with tempfile.TemporaryDirectory(prefix="deskflow-native-drag-") as directory, contextlib.ExitStack() as cleanup:
            root = Path(directory)
            environment = common.private_environment(root)
            environment["QT_SCALE_FACTOR"] = str(scale)
            processes = common.Processes(output, environment)
            cleanup.callback(processes.close)
            shell = qt.start_shell(processes, root, report, monitor=f"{screen_width}x{screen_height}")
            provider = common.Provider(processes.env["DBUS_SESSION_BUS_ADDRESS"])
            cleanup.callback(provider.close)
            session, generation, fd = provider.create()
            flags = shlex.split(processes.run("ei-cflags", ["pkg-config", "--cflags", "--libs", "libei-1.0"]))
            helper = output / "gnome-ei-fixture"
            processes.run("ei-build", ["cc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
                                      str(HERE / "gnome-ei-fixture.c"), "-o", str(helper), *flags], timeout=20)
            try:
                ei = common.EiFixture(processes, helper, fd)
            finally:
                os.close(fd)
            report["eiDevice"] = ei.event("ready")
            ei.sync("M {request} 0 360")
            # Leave the real test seat inside the future bottom-edge preview.
            # An empty input region that lasts until commit can leave Mutter
            # targeting the background until the cursor exits the window.
            ei.sync("M {request} 640 530" if split else "M {request} 640 360")
            ei.sync("E {request}")
            size = f"{pixels[0]}x{pixels[1]}" if retina else "640x480"
            frame = subprocess.run(
                ["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i",
                 f"testsrc2=size={size}:rate=1", "-frames:v", "1", "-c:v", "libx264", "-preset", "ultrafast",
                 "-tune", "zerolatency", "-pix_fmt", "yuv420p", "-f", "h264", "pipe:1"],
                env=processes.env, capture_output=True, timeout=20, check=True)
            frame_path, commands, events = root / "frame.h264", root / "commands", output / "viewer.jsonl"
            frame_path.write_bytes(frame.stdout)
            arguments = [str(frame_path), str(commands), str(events)]
            if retina:
                arguments.append("--split" if split else "--ultrawide" if ultrawide else "--retina")
            token, = provider.call("LaunchViewer", "(susas)", (session, generation, str(binary), arguments))

            def stage(name):
                require(shell.poll() is None, "Owned compositor exited")
                if not events.exists():
                    return None
                require(events.stat().st_size < 8192, "Oversized fixture events")
                records = [json.loads(line) for line in events.read_text().splitlines()]
                require(not any("error" in record for record in records), f"Viewer fixture failed: {records}")
                result = next((record for record in records if record.get("stage") == name), None)
                if result and name == "maximized":
                    return result
                if result:
                    require((result["screenWidth"], result["screenBottom"]) == (screen_width, screen_height - 1),
                            f"Window and GNOME work area use different units: {result}")
                if result and retina:
                    client = [min(points, size * 0.85 / scale)
                              for points, size in zip(logical, (screen_width, screen_height))]
                    require(result.get("frameless") and result.get("topMargin") == 0 and
                            result.get("pixels") == pixels and result.get("logical") == logical and
                            all(abs(result["qtClient"][i] - client[i]) <= 1 for i in (0, 1)) and
                            abs(result.get("scale", 0) - scale) < 0.0001,
                            f"Retina window decorations or sizing changed at {name}: {result}")
                return result

            prepared = common.wait_for(processes, lambda: stage("prepared"), "painted drag preview", retry_errors=False)
            association = prepared["association"]
            interior = (160, 90)
            placed, = provider.call("WindowDragPreview", "(sussttsii)",
                                    (session, generation, token, association, 1, 1, "place", *interior))
            require(placed.get("available") and (placed["x"], placed["y"]) == interior,
                    f"Native preview placement failed: {placed}")
            # Enter from the bottom, as a Mac title bar dragged up into Ubuntu
            # does. Use the production Qt margins and screen geometry. Mutter
            # must accept the exact request and retain it across a fresh paint.
            x, y = prepared["bottomX"], prepared["bottomY"]
            bottom, = provider.call("WindowDragPreview", "(sussttsii)",
                                    (session, generation, token, association, 1, 2, "place", x, y))
            require(bottom.get("available") and (bottom["x"], bottom["y"]) == (x, y)
                    and y + bottom["height"] - 1 <= prepared["screenBottom"],
                    f"Native bottom-edge placement failed: {bottom}")
            if retina:
                require(prepared["client"] == [bottom["width"], bottom["height"]]
                        and abs(bottom["width"] - prepared["qtClient"][0] * scale) <= 1
                        and abs(bottom["height"] - prepared["qtClient"][1] * scale) <= 1
                        and abs(x + bottom["width"] / 2 - (screen_width // 2 - 1)) <= 0.5
                        and y + bottom["height"] == screen_height,
                        f"Mac window missed its bottom edge or its title-bar anchor: {bottom}")
            commands.write_text("bottom")
            repainted = common.wait_for(processes, lambda: stage("bottom"), "bottom-edge paint", retry_errors=False)
            require(int(repainted["paint"]) > int(prepared["paint"])
                    and all(repainted[key] == prepared[key] for key in ("association", "surface", "resource")),
                    "Bottom-edge placement lost the original painted surface")
            verified, = provider.call("WindowDragPreview", "(sussttsii)",
                                      (session, generation, token, association, 1, 2, "verify", 0, 0))
            require(all(bottom[key] == verified[key] for key in ("x", "y", "width", "height", "revision")),
                    "The native preview moved during repaint")
            report["bottomEdge"] = {"viewer": repainted, "placement": bottom, "verified": verified}
            provider.call("WindowDragPreview", "(sussttsii)",
                          (session, generation, token, association, 1, 2, "finish", 0, 0))
            before, = provider.call("GetViewer", "(sus)", (session, generation, token))
            report["before"] = {"viewer": prepared, "native": before, "placement": placed}
            if split:
                left, top, width, height = before["frameRect"]
                require(left < before["pointerX"] < left + width and top < before["pointerY"] < top + height,
                        "Return-grab regression must start with the pointer already over the preview")
            commands.write_text("commit")
            committed = common.wait_for(processes, lambda: stage("committed"), "painted committed viewer",
                                        retry_errors=False)
            after, = provider.call("GetViewer", "(sus)", (session, generation, token))
            report["after"] = {"viewer": committed, "native": after}
            require(all(prepared[key] == committed[key] for key in ("association", "surface", "resource")),
                    "Commit replaced the painted Wayland surface or association")
            require(all(before.get(key) and before[key] == after.get(key) for key in ("window", "surface", "frameRect")),
                    "Commit replaced or moved the native preview window")
            provider.call("WatchWindowDrag", "(sussb)", (session, generation, token, association, True))
            if split:
                report["returnGrab"] = exercise_return_grab(
                    processes, provider, ei, session, generation, token, association, after)
            provider.call("WatchWindowDrag", "(sussb)", (session, generation, token, association, False))
            report["committedWindowCanBeWatched"] = True
            if ultrawide:
                commands.write_text("maximize")
                request = common.wait_for(processes, lambda: stage("maximized"), "maximized resize request",
                                          retry_errors=False)
                full, = provider.call("GetViewer", "(sus)", (session, generation, token))
                report["maximized"] = {"request": request, "native": full}
                left, top, width, height = full["frameRect"]
                require(full.get("available") and all(full[key] == after[key] for key in ("window", "surface"))
                        and left == 0 and width == screen_width and height + top == screen_height
                        and request["frameless"] and request["topMargin"] == 0
                        and int(request["paint"]) > int(committed["paint"])
                        and abs(request["width"] * scale - width) <= 1
                        and abs(request["height"] * scale - height) <= 1,
                        f"Maximize lost the native window or sent a pixel-sized resize: {request}, {full}")
            commands.write_text("stop")
        report["status"] = "passed"
    except Exception as error:
        report["failure"] = str(error)
        (output / "failure.log").write_text(traceback.format_exc())
    finally:
        (output / "result.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2))
    return 0 if report["status"] == "passed" else 1


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fixture", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--retina", action="store_true", help="Use a 2x video frame with synthetic Mac controls")
    parser.add_argument("--split", action="store_true", help="Promote a blank split surface and grab its Mac title bar")
    parser.add_argument("--ultrawide", action="store_true", help="Use a capped Retina window on a 3440x1440 monitor")
    parser.add_argument("--scale", type=float, choices=(1, 1.25, 4 / 3), default=1.0)
    args = parser.parse_args()
    if args.split and args.ultrawide:
        parser.error("--split and --ultrawide use different source sizes")
    raise SystemExit(run(args.fixture.resolve(), args.output.resolve(), retina=args.retina,
                         scale=args.scale, ultrawide=args.ultrawide, split=args.split))

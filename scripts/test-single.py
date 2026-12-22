#!/usr/bin/env python3
"""Run via zig build test-single, with its private display and session bus."""
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import time


def wait(check):
    until = time.monotonic() + 8
    while not check():
        assert time.monotonic() < until, f"Timed out waiting for {check.__name__}"
        time.sleep(0.03)


renux = str(Path(sys.argv[1]).absolute())
with tempfile.TemporaryDirectory() as root:
    os.chdir(root)
    env = {k: os.environ[k] for k in ("PATH", "DISPLAY", "XAUTHORITY")}
    bus = "unix:path=" + root + "/bus"
    env.update(HOME=root, TMPDIR=root, XDG_RUNTIME_DIR=root, REX_RUNTIME_DIR=root,
               GDK_BACKEND="x11", GSK_RENDERER="cairo", GTK_A11Y="none", GSETTINGS_BACKEND="memory",
               DBUS_SESSION_BUS_ADDRESS=bus, DBUS_SYSTEM_BUS_ADDRESS="unix:path=" + root + "/unused")
    url = "unix://" + root + "/server.sock"
    Path("init.lua").touch()

    def rex(*args):
        return json.loads(sp.check_output(["rex", "--autostart=false", "-S", url, *args, "--json"], env=env, timeout=5))

    def sessions():
        return [s["session_id"] for s in rex("ls").get("sessions") or []]

    def prepared():
        return b"dev.renux.Standby." in sp.check_output([
            "gdbus", "call", "--session", "--dest", "org.freedesktop.DBus",
            "--object-path", "/org/freedesktop/DBus", "--method", "org.freedesktop.DBus.ListNames",
        ], env=env, timeout=3)

    daemon = None
    server = sp.Popen(["rex", "server", "run", "--listen", url, "--config", root + "/init.lua",
                       "--restore=false", "--state-dir", root + "/state"], env=env, stderr=sp.DEVNULL)
    try:
        wait(Path("server.sock").exists)
        # The private bus must not start services from the user's desktop.
        Path("bus.conf").write_text('''<busconfig><type>session</type><listen>unix:tmpdir=.</listen>
            <policy context="default"><allow own="*"/><allow send_destination="*"/>
            <allow receive_sender="*"/></policy></busconfig>''')
        daemon = sp.Popen(["dbus-daemon", "--config-file=bus.conf", "--nofork", "--address=" + bus], env=env)
        wait(Path("bus").exists)
        standby = sp.Popen([renux, "--prepare-single"], env=env)
        wait(prepared)
        assert not sessions(), "preparing the window started a shell"
        sp.run([renux + "-single"], env=env, check=True, timeout=5)
        wait(sessions)
        sid, = sessions()
        window, = rex("window", "ls", "-s", sid)["windows"]
        wait(prepared)

        # Non-shell panes support resize via block.method, not terminal.resize.
        # A successful request records the client's desired size even before ownership.
        flavors = {f["flavor"] for c in rex("block", "types")["creators"] for f in c["flavors"]}
        def check_size(block):
            def fitted():
                size = json.loads(sp.check_output([
                    "rex", "--autostart=false", "-S", url, "block", "call", "-s", sid, "-b", block, "size",
                ], env=env, timeout=5))
                return any(d["client_id"] == size["owner"] and d["columns"] == size["columns"]
                           and d["rows"] == size["rows"] for d in size.get("desired") or [])

            wait(fitted)

        check_size(rex("block", "ls", "-s", sid)["blocks"][0]["block_id"])
        for flavor in ("com.superlogical.viewer.file", "com.superlogical.fs.browser"):
            if flavor in flavors:
                block, = rex("block", "new", "-s", sid, flavor)["block_ids"]
                check_size(block)
        sp.run([renux, "--single", window["window_id"]], env=env, check=True, timeout=5)
        wait(prepared)
        assert sessions() == [sid], "opening an existing window created another session"
        assert standby.poll() is None, "the prepared process didn't become the first window"
        sp.run(["rex", "--autostart=false", "-S", url, "kill", sid], env=env, check=True, timeout=5)
        assert standby.wait(timeout=5) == 0
        print("Single window: preparation, new session, existing window and refill passed")
    finally:
        if daemon:
            daemon.terminate()
            daemon.wait(timeout=5)
        server.terminate()
        server.wait(timeout=5)

#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Linux peer for the real NativeScript RPC test; TCP is fixture-only."""

import asyncio
import importlib.util
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
# Stage the production component into a disposable producer root, then run
# its installed agent and SDKs. The system interpreter remains the test host's.
temporary = tempfile.TemporaryDirectory()
guest_root = Path(temporary.name)
(guest_root / "usr/bin").mkdir(parents=True)
(guest_root / "usr/bin/python3.13").symlink_to("/usr/bin/python3.13")
subprocess.run(["python3", str(ROOT / "tools/ios-bridge/install-guest.py"),
                "--root", str(guest_root), "--calendar"], stdin=subprocess.DEVNULL, check=True, timeout=150)
prefix = guest_root / "usr/local/share/kernarium/ios-bridge"
sys.path.insert(0, str(guest_root / "usr/local/lib/python3.13/dist-packages"))
import capnp
from dbus_fast.aio import MessageBus

spec = importlib.util.spec_from_file_location("bridge_agent", prefix / "guest/agent.py")
agent_module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(agent_module)

os.environ["KERNARIUM_BRIDGE_TEST_PREFIX"] = str(prefix)
os.environ["KERNARIUM_CALENDAR_FIXTURE"] = str(Path(__file__).with_name("calendar-fixture.json"))


async def main():
    wire = capnp.load(str(agent_module.SCHEMA), imports=[str(Path(capnp.__file__).resolve().parent.parent)])
    bus = await MessageBus().connect()
    agent = agent_module.Agent(bus, wire)
    await agent.start()
    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.setblocking(False)
    listener.bind(("0.0.0.0", agent_module.PORT))
    listener.listen(1)
    print("IOS_BRIDGE_PEER_READY", flush=True)
    connection, _ = await asyncio.wait_for(asyncio.get_running_loop().sock_accept(listener), 330)
    listener.close()
    host = asyncio.create_task(agent_module.host_connection(agent, connection))
    children = []
    try:
        await asyncio.wait_for(agent.ready.wait(), 30)
        for runner, marker in ((["node", "guest_node.cjs"], "IOS_BRIDGE_NODE_OK"),
                               (["gjs", "-m", "guest_gjs.js"], "IOS_BRIDGE_GJS_OK")):
            process = await asyncio.create_subprocess_exec(
                *runner, str(Path(__file__).with_name("fixture.ios.js")),
                cwd=Path(__file__).parent, stdin=asyncio.subprocess.DEVNULL,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
            try:
                output, _ = await asyncio.wait_for(process.communicate(), 90)
            except BaseException:
                process.kill()
                await process.wait()
                raise
            print(output.decode(), flush=True)
            if process.returncode or marker.encode() not in output:
                raise RuntimeError(f"Guest SDK {runner[0]} failed")
            deadline = asyncio.get_running_loop().time() + 10
            while agent.sessions:
                if asyncio.get_running_loop().time() >= deadline:
                    raise RuntimeError("Guest contexts survived application exit")
                await asyncio.sleep(0.02)
        # Both idle proxy caches and an unanswered host call must notice a
        # transport loss without help from the application's explicit close.
        for runner in (["node", "guest_node.cjs"], ["gjs", "-m", "guest_gjs.js"]):
            process = await asyncio.create_subprocess_exec(
                *runner, str(Path(__file__).with_name("fixture.ios.js")), "--disconnect",
                cwd=Path(__file__).parent, stdin=asyncio.subprocess.DEVNULL,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
            children.append(process)
            async def ready():
                while True:
                    line = await process.stdout.readline()
                    print(line.decode(), end="", flush=True)
                    if b"IOS_BRIDGE_DISCONNECT_READY" in line:
                        return
                    if not line:
                        raise RuntimeError("The disconnect probe exited before its pending call")
            await asyncio.wait_for(ready(), 30)
        host.cancel()
        await asyncio.gather(host, return_exceptions=True)
        for process in children:
            output, _ = await asyncio.wait_for(process.communicate(), 20)
            print(output.decode(), flush=True)
            if process.returncode or b"_OK" not in output:
                raise RuntimeError("The guest SDK did not reject its disconnected call")
    finally:
        for process in children:
            if process.returncode is None:
                process.kill()
                await process.wait()
        host.cancel()
        await asyncio.gather(host, return_exceptions=True)
        await asyncio.gather(*tuple(agent.tasks), return_exceptions=True)
        bus.disconnect()


asyncio.run(capnp.run(main()))

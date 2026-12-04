#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Own guest bridge contexts on the session bus and the host's vsock link."""

import asyncio
import json
from pathlib import Path
import socket
import traceback
import uuid

import capnp
from dbus_fast import Message, MessageType
from dbus_fast.aio import MessageBus

NAME = "org.kernarium.IOSBridge"
ROOT = "/org/kernarium/IOSBridge"
PORT = 31338
MAX_MESSAGE = 16 * 1024 * 1024
SCHEMA = Path(__file__).resolve().parent.parent / "schema/bridge.capnp"
XML = """<node>
<interface name="org.kernarium.IOSBridge">
  <method name="Open"><arg type="o" direction="in"/><arg type="o" direction="out"/></method>
</interface>
<interface name="org.kernarium.IOSBridge.Context">
  <method name="Exchange"><arg type="s" direction="in"/><arg type="s" direction="out"/></method>
  <method name="Close"/>
  <signal name="Closed"><arg type="s"/></signal>
</interface>
</node>"""


def failure(error):
    return json.dumps({"error": {"name": type(error).__name__, "message": str(error) or type(error).__name__,
                                 "stack": "".join(traceback.format_exception(error))}})


class Session:
    def __init__(self, agent, owner, callback_path):
        self.agent, self.owner, self.callback_path = agent, owner, callback_path
        self.path = ROOT + "/contexts/" + uuid.uuid4().hex
        self.context = None
        self.closed = False
        self.pending = set()

    async def close(self, reason):
        if self.closed:
            return
        self.closed = True
        self.agent.sessions.pop(self.path, None)
        for task in tuple(self.pending):
            if task is not asyncio.current_task():
                task.cancel()
        # Notify the unique owner even when it has no call in flight, so its
        # cached remote references are invalidated immediately.
        await self.agent.bus.send(Message(
            destination=self.owner, path=self.path, interface=NAME + ".Context",
            member="Closed", message_type=MessageType.SIGNAL, signature="s", body=[reason]))
        context, self.context = self.context, None
        if context is not None:
            try:
                await asyncio.wait_for(context.close(), 5)
            except Exception:
                pass  # The host may already have disconnected.


class Agent:
    def __init__(self, bus, wire):
        self.bus, self.wire = bus, wire
        self.host = None
        self.ready = asyncio.Event()
        self.sessions = {}
        self.tasks = set()
        bus.add_message_handler(self.message)

    async def start(self):
        reply = await self.bus.call(Message(
            destination="org.freedesktop.DBus", path="/org/freedesktop/DBus",
            interface="org.freedesktop.DBus", member="AddMatch", signature="s",
            body=["type='signal',sender='org.freedesktop.DBus',"
                  "interface='org.freedesktop.DBus',member='NameOwnerChanged'"]))
        if reply.message_type == MessageType.ERROR:
            raise RuntimeError(reply.body)
        await self.bus.request_name(NAME)

    def schedule(self, coroutine):
        task = asyncio.create_task(coroutine)
        self.tasks.add(task)
        task.add_done_callback(self.tasks.discard)
        return task

    def message(self, message):
        if (message.message_type == MessageType.SIGNAL and
                message.sender == "org.freedesktop.DBus" and
                message.interface == "org.freedesktop.DBus" and
                message.member == "NameOwnerChanged"):
            name, old, new = message.body
            if old and not new and name.startswith(":"):
                for session in tuple(self.sessions.values()):
                    if session.owner == name:
                        self.schedule(session.close("The guest application disconnected"))
            return False
        if message.message_type != MessageType.METHOD_CALL or not message.path.startswith(ROOT):
            return False
        # D-Bus authenticates the unique sender. A context cannot be borrowed
        # by a second application that discovers its object path.
        session = self.sessions.get(message.path)
        if session and message.sender != session.owner:
            self.bus.send(Message.new_error(message, NAME + ".AccessDenied", "Context belongs to another application"))
            return True
        if message.interface == "org.freedesktop.DBus.Introspectable" and message.member == "Introspect":
            self.bus.send(Message.new_method_return(message, "s", [XML]))
        elif message.path == ROOT and message.interface == NAME and message.member == "Open" and message.signature == "o":
            self.schedule(self.open(message))
        elif session and message.interface == NAME + ".Context":
            if message.member == "Exchange" and message.signature == "s":
                task = self.schedule(self.exchange(session, message))
                session.pending.add(task)
                task.add_done_callback(session.pending.discard)
            elif message.member == "Close" and message.signature == "":
                self.schedule(self.close(session, message))
            else:
                self.bus.send(Message.new_error(message, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown context method"))
        else:
            self.bus.send(Message.new_error(message, "org.freedesktop.DBus.Error.UnknownObject", "Unknown bridge context"))
        return True

    async def open(self, message):
        session = Session(self, message.sender, message.body[0])
        self.sessions[session.path] = session
        session.pending.add(asyncio.current_task())
        agent = self

        class Callback(self.wire.Callback.Server):
            async def invoke(self, callback, arguments, **_):
                try:
                    if session.closed:
                        raise RuntimeError("The callback context is closed")
                    reply = await asyncio.wait_for(agent.bus.call(Message(
                        destination=session.owner, path=session.callback_path,
                        interface=NAME + ".Callback", member="Invoke", signature="ts",
                        body=[callback, arguments])), 120)
                    if reply.message_type == MessageType.ERROR:
                        raise RuntimeError(str(reply.body))
                    return reply.body[0]
                except Exception as error:
                    return failure(error)

        try:
            await asyncio.wait_for(self.ready.wait(), 30)
            host = self.host
            result = await asyncio.wait_for(host.open(callbacks=Callback()), 10)
            session.context = result.context
            if session.closed or self.host is not host:
                # Close a capability that arrived after its local owner left.
                await asyncio.wait_for(result.context.close(), 5)
                session.context = None
                raise RuntimeError("The bridge disconnected while opening a context")
            await self.bus.send(Message.new_method_return(message, "o", [session.path]))
        except asyncio.CancelledError:
            await session.close("The guest application disconnected")
        except Exception as error:
            reason = str(error) or "The iOS host did not open a bridge context in time"
            await session.close(reason)
            await self.bus.send(Message.new_error(message, NAME + ".Unavailable", reason))
        finally:
            session.pending.discard(asyncio.current_task())

    async def exchange(self, session, message):
        try:
            if session.closed or session.context is None:
                raise RuntimeError("The bridge context is closed")
            request = message.body[0]
            if len(request.encode("utf-8")) > MAX_MESSAGE:
                raise ValueError("Bridge request exceeds its size limit")
            result = await asyncio.wait_for(session.context.exchange(request=request), 120)
            reply = result.reply
        except asyncio.CancelledError:
            reply = failure(RuntimeError("The bridge context was closed"))
        except Exception as error:
            reply = failure(error)
            await session.close(str(error))
        await self.bus.send(Message.new_method_return(message, "s", [reply]))

    async def close(self, session, message):
        await session.close("The bridge context was closed")
        await self.bus.send(Message.new_method_return(message))

    async def detached(self, host):
        if self.host is not host:
            return
        self.host = None
        self.ready.clear()
        await asyncio.gather(*(session.close("The iOS host disconnected")
                               for session in tuple(self.sessions.values())))


async def host_connection(agent, connection):
    class Guest(agent.wire.Guest.Server):
        async def attach(self, host, version, **_):
            if version != 1 or agent.host is not None:
                raise RuntimeError("Incompatible or duplicate iOS bridge host")
            self.host = host
            agent.host = host
            agent.ready.set()

    guest = Guest()
    guest.host = None
    stream = await capnp.AsyncIoStream.create_connection(sock=connection)
    server = capnp.TwoPartyServer(stream, bootstrap=guest)
    try:
        await server.on_disconnect()
    finally:
        stream.close()
        server.close()
        await agent.detached(guest.host)


async def serve():
    wire = capnp.load(str(SCHEMA), imports=[str(Path(capnp.__file__).resolve().parent.parent)])
    bus = await MessageBus().connect()
    agent = Agent(bus, wire)
    await agent.start()
    listener = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    listener.setblocking(False)
    listener.bind((socket.VMADDR_CID_ANY, PORT))
    listener.listen(1)
    async def accept_hosts():
        while True:
            connection, address = await asyncio.get_running_loop().sock_accept(listener)
            if address[0] != socket.VMADDR_CID_HOST or agent.host is not None:
                connection.close()
                continue
            # One iOS host owns the bridge; its disconnect closes all contexts.
            await host_connection(agent, connection)
    accepting = asyncio.create_task(accept_hosts())
    disconnected = asyncio.create_task(bus.wait_for_disconnect())
    try:
        done, _ = await asyncio.wait((accepting, disconnected), return_when=asyncio.FIRST_COMPLETED)
        for task in done:
            task.result()
    finally:
        accepting.cancel()
        disconnected.cancel()
        await asyncio.gather(accepting, disconnected, return_exceptions=True)
        listener.close()
        bus.disconnect()


if __name__ == "__main__":
    asyncio.run(capnp.run(serve()))

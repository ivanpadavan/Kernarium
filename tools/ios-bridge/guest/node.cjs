// SPDX-License-Identifier: GPL-2.0-or-later
"use strict";

const dbus = require("dbus-next");
const { createHash, randomUUID } = require("node:crypto");
const { readFile } = require("node:fs/promises");
const { createClient } = require("../runtime/client.js");
const { failure } = require("../runtime/objects.js");
const NAME = "org.kernarium.IOSBridge";
const ROOT = "/org/kernarium/IOSBridge";

async function connect() {
  const bus = dbus.sessionBus();
  const callbackPath = ROOT + "/callbacks/" + randomUUID().replaceAll("-", "");
  let client;
  let context;
  let finished = false;
  let owner;
  let daemon;
  let ownerChanged;
  const waiting = new Set();
  const finish = (error) => {
    if (finished) return;
    finished = true;
    client?.close(error);
    for (const cancel of waiting) cancel(error || new Error("The bridge client is closed"));
    waiting.clear();
    if (daemon && ownerChanged) daemon.off("NameOwnerChanged", ownerChanged);
    bus.unexport(callbackPath);
    bus.disconnect();
  };
  bus.on("error", finish);
  const timed = (promise, milliseconds = 125000) => new Promise((resolve, reject) => {
    const done = (action, value) => {
      clearTimeout(timer);
      waiting.delete(cancel);
      action(value);
    };
    const cancel = error => done(reject, error);
    const timer = setTimeout(() => {
      const error = new Error("The iOS bridge request timed out");
      finish(error);
    }, milliseconds);
    waiting.add(cancel);
    promise.then(value => done(resolve, value), error => done(reject, error));
  });
  class Callback extends dbus.interface.Interface {
    constructor() { super(NAME + ".Callback"); }
    async Invoke(id, argumentsJSON) {
      try {
        return JSON.stringify({ result: await client.callback(Number(id), JSON.parse(argumentsJSON)) });
      } catch (error) { return JSON.stringify({ error: failure(error) }); }
    }
  }
  Callback.configureMembers({ methods: { Invoke: { inSignature: "ts", outSignature: "s" } } });
  try {
    daemon = (await timed(bus.getProxyObject("org.freedesktop.DBus", "/org/freedesktop/DBus"), 10000))
      .getInterface("org.freedesktop.DBus");
    owner = await timed(daemon.GetNameOwner(NAME), 10000);
    // Exported callback paths are private to the agent's authenticated sender.
    bus.addMethodHandler(message => {
      if (message.path === callbackPath && message.sender !== owner) {
        bus.send(dbus.Message.newError(message, NAME + ".AccessDenied", "Callback belongs to the bridge agent"));
        return true;
      }
      return false;
    });
    bus.export(callbackPath, new Callback());
    const root = (await timed(bus.getProxyObject(owner, ROOT), 10000)).getInterface(NAME);
    const path = await timed(root.Open(callbackPath), 45000);
    context = (await timed(bus.getProxyObject(owner, path), 10000)).getInterface(NAME + ".Context");
    const transport = {
      async request(message) {
        return JSON.parse(await timed(context.Exchange(JSON.stringify(message))));
      },
      close() {
        // Closing the dedicated bus connection also releases a context if its
        // Close reply is lost. No unrelated application's connection is used.
        if (finished) return;
        context.Close().catch(() => {});
        finish();
      },
    };
    client = createClient(transport);
    context.on("Closed", reason => finish(new Error(reason)));
    ownerChanged = (name, oldOwner, newOwner) => {
      if (name === owner && oldOwner && !newOwner) finish(new Error("The iOS bridge agent disconnected"));
    };
    daemon.on("NameOwnerChanged", ownerChanged);
    return Object.assign(client, {
      async createFile(path, args = [], exportName = "") {
        const source = await readFile(path, "utf8");
        return client.create(createHash("sha256").update(source).digest("hex"), source, args, exportName);
      },
    });
  } catch (error) {
    finish(error);
    throw error;
  }
}

module.exports = { connect };

// SPDX-License-Identifier: GPL-2.0-or-later
(function (root) {
  "use strict";

  const remoteReferences = new WeakSet();

  class RemoteError extends Error {
    constructor(detail, localStack) {
      super(detail.message);
      this.name = detail.name;
      this.remoteStack = detail.stack;
      this.localStack = localStack;
      this.domain = detail.domain;
      this.code = detail.code;
      if (detail.cause) this.cause = new RemoteError(detail.cause, localStack);
      this.stack = `${this.name}: ${this.message}\nRemote:\n${detail.stack}\nCalled from:\n${localStack}`;
    }
  }

  function createClient(transport) {
    const references = new Map();
    const handles = new WeakMap();
    const callbacks = new Map();
    const pending = new Set();
    let callbackId = 1;
    let closed = false;

    function encode(value, seen = new Set()) {
      if (value === null) return { kind: "null" };
      const handle = (typeof value === "object" || typeof value === "function") && handles.get(value);
      if (handle) {
        if (handle.released) throw new Error("The remote object was released");
        return { kind: "reference", id: handle.id };
      }
      if ((typeof value === "object" || typeof value === "function") && remoteReferences.has(value)) {
        throw new TypeError("The remote object belongs to another bridge client");
      }
      switch (typeof value) {
        case "undefined": return { kind: "undefined" };
        case "string": return { kind: "string", value };
        case "boolean": return { kind: "boolean", value };
        case "number": return { kind: "number", value: Object.is(value, -0) ? "-0" : String(value) };
        case "bigint": return { kind: "bigint", value: String(value) };
        case "function": {
          const id = callbackId++;
          callbacks.set(id, value);
          return { kind: "callback", id };
        }
        case "object": {
          if (seen.has(value)) throw new TypeError("Cannot send cyclic argument data");
          const prototype = Object.getPrototypeOf(value);
          if (!Array.isArray(value) && prototype !== Object.prototype && prototype !== null) {
            throw new TypeError("Arguments must be primitives, plain data, callbacks or remote references");
          }
          seen.add(value);
          let result;
          if (Array.isArray(value)) {
            result = { kind: "array", values: Array.from(value, item => encode(item, seen)) };
          } else {
            result = { kind: "record", entries: Object.keys(value).map(key => [key, encode(value[key], seen)]) };
          }
          seen.delete(value);
          return result;
        }
        default: throw new TypeError("Symbols cannot cross the bridge");
      }
    }

    async function request(message) {
      if (closed) throw new Error("The bridge client is closed");
      const localStack = new Error().stack;
      let cancel;
      const disconnected = new Promise((_, reject) => { cancel = reject; });
      pending.add(cancel);
      try {
        const reply = await Promise.race([
          Promise.resolve().then(() => {
            if (closed) throw new Error("The bridge client is closed");
            return transport.request(message);
          }),
          disconnected,
        ]);
        if (closed) throw new Error("The bridge client is closed");
        if (reply.error) throw new RemoteError(reply.error, localStack);
        return decode(reply.result);
      } finally {
        pending.delete(cancel);
      }
    }

    function remote(info) {
      if (references.has(info.id)) return references.get(info.id);
      const state = { id: info.id, released: false };
      const active = () => {
        if (state.released) throw new Error("The remote object was released");
      };
      const target = info.callable ? function () {} : {};
      const proxy = new Proxy(target, {
        get(_, member) {
          // Promise resolution must never mistake a remote object for a thenable.
          if (member === "then") return undefined;
          if (member === Symbol.toStringTag) return "RemoteObject";
          if (typeof member === "symbol") return undefined;
          if (member === "$get") return async key => {
            active();
            return request({ op: "get", target: info.id, member: String(key) });
          };
          if (member === "$set") return async (key, value) => {
            active();
            return request({ op: "set", target: info.id, member: String(key), value: encode(value) });
          };
          return async (...args) => {
            active();
            return request({ op: "call", target: info.id, member, args: args.map(arg => encode(arg)) });
          };
        },
        set() { throw new TypeError("Use await object.$set(name, value)"); },
        async apply(_, __, args) {
          active();
          return request({ op: "invoke", target: info.id, args: args.map(arg => encode(arg)) });
        },
      });
      handles.set(proxy, state);
      remoteReferences.add(proxy);
      references.set(info.id, proxy);
      return proxy;
    }

    function decode(value) {
      switch (value.kind) {
        case "null": return null;
        case "undefined": return undefined;
        case "string":
        case "boolean": return value.value;
        case "number": return Number(value.value);
        case "bigint": return BigInt(value.value);
        case "reference": return remote(value);
        case "array": return value.values.map(decode);
        case "record": return Object.fromEntries(value.entries.map(([key, item]) => [key, decode(item)]));
        default: throw new TypeError(`Unknown bridge value ${value.kind}`);
      }
    }

    function handle(value) {
      const state = handles.get(value);
      if (!state || state.released) throw new TypeError("Expected a live remote reference");
      return state;
    }

    return {
      async create(key, source, args = [], exportName = "") {
        const module = await request({ op: "load", key, source });
        return request({
          op: "construct", target: handle(module).id, member: exportName,
          args: args.map(arg => encode(arg)),
        });
      },
      async copy(value) { return request({ op: "copy", target: handle(value).id }); },
      async release(value) {
        const state = handle(value);
        await request({ op: "release", target: state.id });
        state.released = true;
        references.delete(state.id);
      },
      async callback(id, args) {
        if (closed || !callbacks.has(id)) throw new Error("Unknown callback or closed context");
        return encode(await callbacks.get(id)(...args.map(decode)));
      },
      close(reason = new Error("The bridge client is closed")) {
        if (closed) return;
        closed = true;
        for (const cancel of pending) cancel(reason);
        pending.clear();
        for (const proxy of references.values()) handles.get(proxy).released = true;
        references.clear();
        callbacks.clear();
        transport.close?.();
      },
    };
  }

  const api = { createClient, RemoteError };
  if (typeof module !== "undefined" && module.exports) module.exports = api;
  else root.KernariumBridgeClient = api;
})(globalThis);

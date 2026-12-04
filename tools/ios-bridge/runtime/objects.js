// SPDX-License-Identifier: GPL-2.0-or-later
// Loaded unchanged by NativeScript and the host-only protocol tests.
(function (root) {
  "use strict";

  class BridgeError extends Error {
    constructor(name, message) {
      super(message);
      this.name = name;
    }
  }

  function failure(error, seen = new Set()) {
    if (error === null || typeof error !== "object") {
      return { name: "ThrownValue", message: String(error), stack: "" };
    }
    if (seen.has(error)) return { name: "Error", message: "Cyclic error cause", stack: "" };
    seen.add(error);
    const result = {
      name: String(error.name || "Error"),
      message: String(error.message || error.localizedDescription || error),
      stack: String(error.stack || ""),
    };
    if (error.domain !== undefined) result.domain = String(error.domain);
    if (error.code !== undefined) result.code = String(error.code);
    if (error.cause !== undefined) result.cause = failure(error.cause, seen);
    return result;
  }

  function createRuntime(options = {}) {
    const objects = new Map();
    const identities = new WeakMap();
    const modules = new Map();
    let nextId = 1;
    let closed = false;

    function live() {
      if (closed) throw new BridgeError("ContextClosedError", "The bridge context is closed");
    }

    function object(id) {
      live();
      if (!objects.has(id)) {
        throw new BridgeError("ObjectDisposedError", `Unknown or released object ${id}`);
      }
      return objects.get(id);
    }

    function encode(value) {
      if (value === null) return { kind: "null" };
      switch (typeof value) {
        case "undefined": return { kind: "undefined" };
        case "string": return { kind: "string", value };
        case "boolean": return { kind: "boolean", value };
        case "number":
          return {
            kind: "number",
            value: Object.is(value, -0) ? "-0" : String(value),
          };
        case "bigint": return { kind: "bigint", value: String(value) };
        case "object":
        case "function": {
          let id = identities.get(value);
          if (id === undefined) {
            id = nextId++;
            identities.set(value, id);
            objects.set(id, value);
          }
          return { kind: "reference", id, callable: typeof value === "function" };
        }
        default: throw new BridgeError("UnsupportedValueError", "Symbols cannot cross the bridge");
      }
    }

    function decode(value) {
      if (!value || typeof value !== "object") {
        throw new BridgeError("ProtocolError", "Expected a tagged bridge value");
      }
      switch (value.kind) {
        case "null": return null;
        case "undefined": return undefined;
        case "string":
        case "boolean": return value.value;
        case "number": return Number(value.value);
        case "bigint": return BigInt(value.value);
        case "reference": return object(value.id);
        case "array": return value.values.map(decode);
        case "record": {
          const result = {};
          for (const [key, item] of value.entries) {
            Object.defineProperty(result, key, {
              value: decode(item), enumerable: true, writable: true, configurable: true,
            });
          }
          return result;
        }
        case "callback": {
          if (typeof options.callback !== "function") {
            throw new BridgeError("ProtocolError", "This context has no callback channel");
          }
          return (...args) => options.callback(value.id, args.map(encode)).then(decode);
        }
        default: throw new BridgeError("ProtocolError", `Unknown value kind ${value.kind}`);
      }
    }

    // Copy only data containers. Native objects remain references; inspecting
    // arbitrary native getters is neither a snapshot nor a side-effect-free read.
    function snapshot(value, seen = new Set(), depth = 0) {
      if (depth > 64) throw new BridgeError("CopyError", "Snapshot nesting exceeds 64 levels");
      if (value === null || (typeof value !== "object" && typeof value !== "function")) {
        return encode(value);
      }
      if (seen.has(value)) throw new BridgeError("CopyError", "Cannot copy cyclic data");
      const prototype = Object.getPrototypeOf(value);
      if (!Array.isArray(value) && prototype !== Object.prototype && prototype !== null) {
        throw new BridgeError("CopyError", "Only plain records and arrays can be copied");
      }
      seen.add(value);
      let result;
      if (Array.isArray(value)) {
        const values = [];
        for (let index = 0; index < value.length; index++) {
          const descriptor = Object.getOwnPropertyDescriptor(value, String(index));
          if (descriptor && !Object.hasOwn(descriptor, "value")) {
            throw new BridgeError("CopyError", "Cannot copy an accessor property");
          }
          values.push(snapshot(descriptor ? descriptor.value : undefined, seen, depth + 1));
        }
        result = { kind: "array", values };
      } else {
        const entries = [];
        for (const key of Object.keys(value)) {
          const descriptor = Object.getOwnPropertyDescriptor(value, key);
          if (!Object.hasOwn(descriptor, "value")) {
            throw new BridgeError("CopyError", "Cannot copy an accessor property");
          }
          entries.push([key, snapshot(descriptor.value, seen, depth + 1)]);
        }
        result = { kind: "record", entries };
      }
      seen.delete(value);
      return result;
    }

    function release(id) {
      const value = object(id);
      objects.delete(id);
      identities.delete(value);
    }

    async function perform(request) {
      live();
      const args = () => (request.args || []).map(decode);
      switch (request.op) {
        case "load": {
          if (typeof request.key !== "string" || typeof request.source !== "string") {
            throw new BridgeError("ProtocolError", "A module needs a key and source");
          }
          const existing = modules.get(request.key);
          if (existing) {
            if (existing.source !== request.source) {
              throw new BridgeError("ModuleVersionError", "A module key cannot change its source");
            }
            return existing.ready;
          }
          const module = { exports: {} };
          const requireBundled = () => {
            throw new BridgeError("ModuleLoadError", "Bundle JavaScript dependencies before loading");
          };
          const evaluate = options.evaluate || ((source, target) => {
            const body = `${source}\n//# sourceURL=bridge-module.js`;
            new Function("module", "exports", "require", body)(target, target.exports, requireBundled);
          });
          const entry = { source: request.source, ready: null };
          modules.set(request.key, entry);
          entry.ready = Promise.resolve().then(() => evaluate(request.source, module)).then(() => {
            live();
            return module.exports;
          }).catch(error => {
            if (modules.get(request.key) === entry) modules.delete(request.key);
            throw error;
          });
          return entry.ready;
        }
        case "construct": {
          const target = object(request.target);
          const constructor = request.member ? Reflect.get(target, request.member) : target;
          return Reflect.construct(constructor, args());
        }
        case "call": {
          const target = object(request.target);
          return Reflect.apply(Reflect.get(target, request.member), target, args());
        }
        case "invoke": return Reflect.apply(object(request.target), undefined, args());
        case "get": return Reflect.get(object(request.target), request.member);
        case "set": {
          if (!Reflect.set(object(request.target), request.member, decode(request.value))) {
            throw new BridgeError("PropertyError", `Cannot set ${request.member}`);
          }
          return undefined;
        }
        case "release": release(request.target); return undefined;
        default: throw new BridgeError("ProtocolError", `Unknown operation ${request.op}`);
      }
    }

    return {
      async receive(request) {
        try {
          if (request.op === "copy") {
            return { result: snapshot(object(request.target)) };
          }
          const result = await perform(request);
          // A pending operation may have completed after its owner disconnected.
          live();
          return { result: encode(result) };
        } catch (error) {
          return { error: failure(error) };
        }
      },
      close() {
        closed = true;
        for (const value of objects.values()) identities.delete(value);
        objects.clear();
        modules.clear();
      },
    };
  }

  const api = { createRuntime, failure };
  if (typeof module !== "undefined" && module.exports) module.exports = api;
  else root.KernariumBridgeObjects = api;
})(globalThis);

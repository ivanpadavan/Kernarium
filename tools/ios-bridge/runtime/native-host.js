// SPDX-License-Identifier: GPL-2.0-or-later
// The Foundation notification is a local handoff on the main thread. The
// native adapter owns transport, session lifetime and outstanding requests.
(function (root) {
  "use strict";
  const contexts = new Map();
  const callbacks = new Map();
  let nextCallback = 1;

  function publish(message) {
    NSNotificationCenter.defaultCenter.postNotificationNameObjectUserInfo(
      "Kernarium.NativeBridge.Message", JSON.stringify(message), null
    );
  }

  function close(context) {
    const runtime = contexts.get(context);
    if (!runtime) return;
    runtime.close();
    contexts.delete(context);
    for (const [id, entry] of callbacks) {
      if (entry.context !== context) continue;
      callbacks.delete(id);
      entry.reject({ name: "ContextClosedError", message: "The bridge context is closed", stack: "" });
    }
  }

  root.KernariumNativeHost = {
    dispatch(message) {
      const { op, context, id, payload } = message;
      switch (op) {
        case "open":
          if (contexts.has(context)) throw new Error("Duplicate bridge context");
          contexts.set(context, KernariumBridgeObjects.createRuntime({
            callback: (callback, args) => new Promise((resolve, reject) => {
              const ticket = nextCallback++;
              callbacks.set(ticket, { context, resolve, reject });
              publish({ type: "callback", context, id: ticket, callback, args });
            }),
          }));
          return;
        case "close": close(context); return;
        case "callbackReply": {
          const entry = callbacks.get(id);
          if (!entry || entry.context !== context) return;
          callbacks.delete(id);
          if (payload.error) entry.reject(payload.error);
          else entry.resolve(payload.result);
          return;
        }
        case "request": {
          const runtime = contexts.get(context);
          if (!runtime) {
            publish({ type: "reply", context, id, payload: { error: {
              name: "ContextClosedError", message: "The bridge context is closed", stack: "",
            } } });
            return;
          }
          runtime.receive(payload).then(reply => publish({ type: "reply", context, id, payload: reply }));
          return;
        }
        default: throw new Error("Unknown native bridge operation");
      }
    },
  };
})(globalThis);

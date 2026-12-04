<!-- SPDX-License-Identifier: GPL-2.0-or-later -->

# iOS bridge

The bridge's JavaScript object layer runs on the host. A client creates
CommonJS module instances, calls their methods, reads and writes properties,
and receives asynchronous results. Module dependencies must be bundled before
loading; a module key identifies immutable source within one context.

Results use primitives by value and objects by reference. `copy` snapshots
plain records and arrays without invoking accessors. Arguments accept plain
data, existing remote references and callbacks. Errors retain their remote
stack, cause and native error fields. Closing a client rejects its pending
calls and invalidates its references. References cannot cross client contexts;
application objects own any explicit native resource cleanup.

`runtime/objects.js` and `runtime/client.js` have no Node-specific dependencies.
They expose globals when loaded as scripts and CommonJS exports when required.
The host-only protocol checks cross a serialization boundary and exercise
identity, asynchronous results, callbacks, snapshots and failure delivery.
They are registered as `ios-bridge-objects` when Node.js is available in
the [tooling workflow](../../docs/testing.md).

The [native adapter](../../GuestHost/NativeBridge/README.md) embeds the pinned
NativeScript runtime and SDK metadata. Its Simulator probe exercises real
Foundation objects, callbacks, native errors and context closure. The
[framework plan](../../research/native-ios-bridge.md) describes the guest
transport and application examples.

<!-- SPDX-License-Identifier: GPL-2.0-or-later -->

# NativeScript host

This app-layer adapter owns one NativeScript runtime per process and multiple
logical bridge contexts. All JavaScript and native calls run on the main
thread. Contexts own object references, callbacks and outstanding calls;
closing one rejects its outstanding calls and invalidates its references.
Modules own their explicit native-resource cleanup.

The host loads the shared [object runtime](../../tools/ios-bridge/README.md)
and the application's generated SDK metadata from resources. Foundation notifications
deliver local JavaScript replies to the adapter; native completions run after
the originating JavaScript invocation returns. Transport belongs to the
framework and does not expose Objective-C objects across threads.

`BridgeConnection` consumes the runtime's connected vsock stream and owns a
Cap'n Proto RPC loop on its I/O thread. Capability leases close native contexts
when a peer releases them or disconnects. Reverse calls marshal through that
loop; native execution and disconnection completion stay on the main thread.
The guest's [session agent and SDKs](../../tools/ios-bridge/README.md) own the
other endpoint.

`dependencies/build-ios-bridge.py` builds and verifies the private static
runtime prefix; `dependencies/build-ios-bridge-metadata.py` owns the host
metadata generator. CMake generates bindings from the selected iOS SDK and
the frameworks imported by `metadata.h`: Foundation, UIKit and EventKit.
An application adds a native framework to those imports and its link closure;
application modules add no class-specific bridge wrappers.
CMake's `ios-bridge-simulator` preset owns the native adapter probe.
The `ios-bridge-framework` target assembles the static framework and its SDK
resource bundle. `Kernarium/scripts/package-ios-bridge.py` packages the selected
device and Simulator slices for the application; CMake owns their complete
source and static-library closure.

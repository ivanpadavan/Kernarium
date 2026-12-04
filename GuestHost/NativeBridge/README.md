<!-- SPDX-License-Identifier: GPL-2.0-or-later -->

# NativeScript host

This app-layer adapter owns one NativeScript runtime per process and multiple
logical bridge contexts. All JavaScript and native calls run on the main
thread. Contexts own object references, callbacks and outstanding calls;
closing one rejects its outstanding calls and invalidates its references.
Modules own their explicit native-resource cleanup.

The host loads the shared [object runtime](../../tools/ios-bridge/README.md)
and the pinned runtime's SDK metadata from resources. Foundation notifications
deliver local JavaScript replies to the adapter; native completions run after
the originating JavaScript invocation returns. Transport belongs to the
framework and does not expose Objective-C objects across threads.

`dependencies/build-ios-bridge.py` builds and verifies the private static
prefix. CMake's `ios-bridge-simulator` preset owns the native adapter probe.

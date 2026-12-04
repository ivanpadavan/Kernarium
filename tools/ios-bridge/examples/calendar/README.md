<!-- SPDX-License-Identifier: GPL-2.0-or-later -->

# iOS calendar

This GTK application reads a selected day's EventKit events through the
[guest SDK](../../README.md). Its CommonJS class is loaded from the guest at
runtime; the iOS host needs no calendar-specific wrapper. The application
requests full calendar access, reads events and refreshes on selection or the
refresh button. It writes no calendar data and installs no event subscription.
Day boundaries and displayed times use the iPhone's time zone, including
calendar-day arithmetic across daylight-saving changes.

The host application must carry EventKit metadata and a calendar usage
description. The guest needs the running session agent, GJS and GTK 4.
The desktop entry assumes the framework is installed under
`/usr/local/share/kernarium/ios-bridge`.

```sh
gjs -m calendar.js
```

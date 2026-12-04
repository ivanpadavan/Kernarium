#!/usr/bin/gjs -m
// SPDX-License-Identifier: GPL-2.0-or-later
import Gio from 'gi://Gio';
import Gtk from 'gi://Gtk?version=4.0';
import { connect } from '../../guest/gjs.js';

const app = new Gtk.Application({ application_id: 'org.linux-um-darwin.Calendar' });
let ios;
let calendar;
let window;
let closed = false;
let generation = 0;
let selection;
let list;
let status;
let opening;

function service() {
  if (!opening) opening = (async () => {
    const client = await connect();
    if (closed) { client.close(); throw new Error('Calendar closed'); }
    ios = client;
    const source = Gio.File.new_for_uri(import.meta.url).get_parent().get_child('calendar.ios.js');
    calendar = await client.createFile(source.get_path());
    if (closed) { client.close(); throw new Error('Calendar closed'); }
    return { client, object: calendar, timeZone: await calendar.timeZone() };
  })();
  return opening;
}

async function refresh() {
  const current = ++generation;
  const day = selection.get_date();
  status.label = 'Loading events…';
  while (list.get_first_child()) list.remove(list.get_first_child());
  try {
    const { client, object, timeZone } = await service();
    const remote = await object.day(day.get_year(), day.get_month(), day.get_day_of_month());
    let events;
    try { events = await client.copy(remote); } finally { await client.release(remote); }
    if (closed || current !== generation) return;
    for (const event of events) {
      const row = new Gtk.Box({ orientation: Gtk.Orientation.VERTICAL, spacing: 4,
        margin_top: 12, margin_bottom: 12, margin_start: 16, margin_end: 16 });
      const time = event.allDay ? 'All day' : new Date(event.start).toLocaleTimeString([], {
        hour: '2-digit', minute: '2-digit', timeZone });
      row.append(new Gtk.Label({ label: `${time}  ${event.title}`, xalign: 0, wrap: true }));
      const detail = new Gtk.Label({ label: [event.calendar, event.location].filter(Boolean).join(' · '),
        xalign: 0, wrap: true });
      detail.add_css_class('dim-label');
      row.append(detail);
      list.append(row);
    }
    status.label = events.length ? `${events.length} event${events.length === 1 ? '' : 's'}` : 'No events for this day';
  } catch (error) {
    if (closed || current !== generation) return;
    status.label = error.message;
    ios?.close();
    ios = null;
    calendar = null;
    opening = null;
  }
}

app.connect('activate', () => {
  if (window) { window.present(); return; }
  window = new Gtk.ApplicationWindow({ application: app, title: 'iOS Calendar',
    default_width: 360, default_height: 640 });
  const header = new Gtk.HeaderBar();
  const reload = new Gtk.Button({ icon_name: 'view-refresh-symbolic', tooltip_text: 'Refresh' });
  reload.connect('clicked', () => void refresh());
  header.pack_end(reload);
  window.set_titlebar(header);
  const box = new Gtk.Box({ orientation: Gtk.Orientation.VERTICAL, spacing: 12,
    margin_top: 12, margin_bottom: 12, margin_start: 12, margin_end: 12 });
  selection = new Gtk.Calendar({ hexpand: true });
  selection.connect('day-selected', () => void refresh());
  box.append(selection);
  status = new Gtk.Label({ wrap: true, xalign: 0 });
  box.append(status);
  list = new Gtk.ListBox({ selection_mode: Gtk.SelectionMode.NONE });
  list.add_css_class('boxed-list');
  const scroll = new Gtk.ScrolledWindow({ vexpand: true, child: list });
  box.append(scroll);
  window.set_child(box);
  window.connect('close-request', () => { closed = true; ios?.close(); return false; });
  window.present();
  void refresh();
});

await app.runAsync(ARGV);

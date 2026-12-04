// SPDX-License-Identifier: GPL-2.0-or-later
module.exports = class CalendarIOS {
  constructor() {
    this.store = EKEventStore.new();
  }

  timeZone() { return NSTimeZone.defaultTimeZone.name; }

  async day(year, month, day) {
    if (![year, month, day].every(Number.isInteger)) throw new RangeError('Choose a valid calendar day.');
    const calendar = NSCalendar.calendarWithIdentifier(NSCalendarIdentifierGregorian);
    calendar.timeZone = NSTimeZone.defaultTimeZone;
    const components = NSDateComponents.new();
    components.year = year;
    components.month = month;
    components.day = day;
    if (!components.isValidDateInCalendar(calendar)) throw new RangeError('Choose a valid calendar day.');
    const start = calendar.dateFromComponents(components);
    const increment = NSDateComponents.new();
    increment.day = 1;
    const end = calendar.dateByAddingComponentsToDateOptions(increment, start, 0);
    if (!start || !end) throw new RangeError('Choose a valid calendar day.');
    return this.events(start.getTime(), end.getTime());
  }

  async requestAccess() {
    const granted = await new Promise((resolve, reject) => {
      this.store.requestFullAccessToEventsWithCompletion((allowed, error) => {
        if (error) reject(error);
        else resolve(allowed);
      });
    });
    if (!granted) {
      const error = new Error('Allow calendar access for Kernarium in iOS Settings.');
      error.name = 'CalendarAccessError';
      throw error;
    }
  }

  async events(start, end) {
    if (!Number.isFinite(start) || !Number.isFinite(end) || end <= start) {
      throw new RangeError('Choose a valid calendar date range.');
    }
    await this.requestAccess();
    const predicate = this.store.predicateForEventsWithStartDateEndDateCalendars(
      NSDate.dateWithTimeIntervalSince1970(start / 1000),
      NSDate.dateWithTimeIntervalSince1970(end / 1000), null);
    const events = this.store.eventsMatchingPredicate(predicate);
    const result = [];
    for (let index = 0; index < events.count; index++) {
      const event = events.objectAtIndex(index);
      result.push({
        id: event.eventIdentifier,
        title: event.title || '(Untitled)',
        start: event.startDate.getTime(),
        end: event.endDate.getTime(),
        allDay: event.allDay,
        calendar: event.calendar.title,
        location: event.location || '',
      });
    }
    return result.sort((left, right) => left.start - right.start || left.title.localeCompare(right.title));
  }
};

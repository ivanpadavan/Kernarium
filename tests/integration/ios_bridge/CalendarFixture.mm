// SPDX-License-Identifier: GPL-2.0-or-later
#import "CalendarFixture.h"
#import <EventKit/EventKit.h>

@implementation KernariumCalendarFixture {
    EKEventStore *_store;
    EKCalendar *_calendar;
}
- (BOOL)prepare:(NSURL *)specification error:(NSError **)error {
    [NSTimeZone setDefaultTimeZone:[NSTimeZone timeZoneForSecondsFromGMT:0]];
    _store = [EKEventStore new];
    NSData *data = [NSData dataWithContentsOfURL:specification options:0 error:error];
    if (!data) return NO;
    NSDictionary *fixture = [NSJSONSerialization JSONObjectWithData:data options:0 error:error];
    if (!fixture) return NO;
    EKSource *local = nil;
    for (EKSource *source in _store.sources) {
        if (source.sourceType == EKSourceTypeLocal) { local = source; break; }
    }
    if (!local) {
        *error = [NSError errorWithDomain:@"CalendarFixture" code:1
            userInfo:@{NSLocalizedDescriptionKey: @"The isolated Simulator needs a local calendar source"}];
        return NO;
    }
    _calendar = [EKCalendar calendarForEntityType:EKEntityTypeEvent eventStore:_store];
    _calendar.source = local;
    _calendar.title = @"Kernarium Fixture";
    if (![_store saveCalendar:_calendar commit:YES error:error]) return NO;
    for (NSDictionary *row in fixture[@"events"]) {
        EKEvent *event = [EKEvent eventWithEventStore:_store];
        event.calendar = _calendar;
        event.title = row[@"title"];
        event.location = row[@"location"];
        event.startDate = [NSDate dateWithTimeIntervalSince1970:[row[@"start"] doubleValue] / 1000];
        event.endDate = [NSDate dateWithTimeIntervalSince1970:[row[@"end"] doubleValue] / 1000];
        event.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
        event.allDay = [row[@"allDay"] boolValue];
        if (![_store saveEvent:event span:EKSpanThisEvent commit:YES error:error]) return NO;
        EKEvent *saved = [[EKEventStore new] eventWithIdentifier:event.eventIdentifier];
        if (saved.allDay != [row[@"allDay"] boolValue]) {
            *error = [NSError errorWithDomain:@"CalendarFixture" code:2 userInfo:@{
                NSLocalizedDescriptionKey: @"EventKit did not preserve the synthetic event's all-day flag"}];
            return NO;
        }
    }
    return YES;
}
- (BOOL)remove:(NSError **)error {
    if (!_calendar) return YES;
    BOOL removed = [_store removeCalendar:_calendar commit:YES error:error];
    if (removed) _calendar = nil;
    return removed;
}
@end

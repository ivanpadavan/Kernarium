// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#import <Foundation/Foundation.h>

@interface KernariumCalendarFixture : NSObject
- (BOOL)prepare:(NSURL *)specification error:(NSError **)error;
- (BOOL)remove:(NSError **)error;
@end

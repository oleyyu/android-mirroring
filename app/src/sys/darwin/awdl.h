#ifndef SC_AWDL_H
#define SC_AWDL_H

#include "common.h"

#import <Foundation/Foundation.h>

// Pause AWDL (AirDrop, AirPlay…) while mirroring, because it interrupts the
// Wi-Fi of the Mac twice per second (see awdl_helper.c).
//
// The helper is a launch daemon of the application bundle, the user must approve
// it in the system settings.

typedef NS_ENUM(NSInteger, SCAwdlStatus) {
    SCAwdlUnavailable, // not run from a bundle signed by a team
    SCAwdlDisabled,
    SCAwdlNeedsApproval,
    SCAwdlEnabled,
};

SCAwdlStatus
sc_awdl_status(void);

// Register the helper (the system asks the user to approve it), return the new
// status
SCAwdlStatus
sc_awdl_enable(void);

void
sc_awdl_disable(void);

void
sc_awdl_open_system_settings(void);

// Keep AWDL down until it is called with NO, or the process exits. If the helper
// is not available yet, it is used as soon as it is approved.
void
sc_awdl_hold(BOOL hold);

#endif

#pragma once

#import <IOUSBHost/IOUSBHost.h>

BOOL Dtu245PrintAsiReceiveStatus(IOUSBHostDevice *device, uint16_t revision, NSError **error);
BOOL Dtu245CaptureAsi(IOUSBHostDevice *device, IOUSBHostPipe *pipe, uint16_t revision,
                     const char *path, unsigned seconds, BOOL (^shouldStop)(void),
                     void (^startPlayback)(void), NSError **error);

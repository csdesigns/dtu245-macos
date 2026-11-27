#pragma once

#import <IOUSBHost/IOUSBHost.h>

BOOL Dtu245TestAsiTransmitFifo(IOUSBHostDevice *device, IOUSBHostPipe *pipe,
                              uint16_t revision, NSError **error);

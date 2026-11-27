#pragma once

#import <IOUSBHost/IOUSBHost.h>

BOOL Dtu245RunAsiSession(IOUSBHostDevice *device, IOUSBHostPipe *transmit, IOUSBHostPipe *receive,
                         uint16_t revision, const char *input, const char *output,
                         uint32_t bitrate, unsigned seconds, NSError **error);

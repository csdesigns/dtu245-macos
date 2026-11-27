#pragma once

#import <IOUSBHost/IOUSBHost.h>

NSString * _Nullable Dtu245ReadSerial(IOUSBHostDevice * _Nonnull device, uint16_t revision,
                                      NSError * _Nullable * _Nullable error);

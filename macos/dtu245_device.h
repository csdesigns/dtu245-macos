#pragma once

#import <IOKit/IOKitLib.h>
#import "usb.h"

// Shared DTU-245 device discovery / open / bring-up. Used by the dtu245
// command-line tool (main.m) and by the C API (dtu245_api.h).

typedef struct {
    uint32_t location;
    uint64_t session;
    uint32_t linkSpeed;
    uint16_t product;
    uint16_t revision;
    BOOL hasStrings;
} Dtu245DeviceInfo;

Dtu245DeviceInfo Dtu245ReadDeviceInfo(io_service_t service);
void Dtu245PrintDeviceInfo(Dtu245DeviceInfo info);

// All matching USB devices (vendor + product IDs), released after the block.
void Dtu245ForeachDevice(void (^found)(Dtu245DeviceInfo info));

// Select one device: location 0 = any. If more than one matches, returns
// NULL and sets *ambiguous. Sets *list via the block when non-NULL.
// The caller releases the returned service (IOObjectRelease).
io_service_t Dtu245FindDevice(uint32_t location, void (^list)(Dtu245DeviceInfo info),
                              BOOL *ambiguous);

IOUSBHostDevice *Dtu245OpenDevice(io_service_t service, NSError **error);
BOOL Dtu245LoadFx2(IOUSBHostDevice *device, uint16_t revision, NSError **error);
io_service_t Dtu245WaitForRuntime(Dtu245DeviceInfo cold);
IOUSBHostInterface *Dtu245OpenStreamingInterface(IOUSBHostDevice *device, NSError **error);

// Full bring-up sequence shared by every data-moving command:
//   cold boot  -> load FX2 firmware, wait for re-enumeration, reopen
//   always     -> open the streaming interface and the bulk OUT/IN pipes,
//                 check the FPGA identity, load the FPGA image if needed.
// Prints the same progress lines as the command-line tool. On success the
// caller owns and destroys the returned objects (pipes, then interface,
// then device). `info` is updated to the runtime state (and the revision
// is adjusted for the alternate product ID).
BOOL Dtu245EnsureReady(io_service_t service, Dtu245DeviceInfo *info,
                       IOUSBHostDevice **device, IOUSBHostInterface **interface,
                       IOUSBHostPipe **firmwarePipe, IOUSBHostPipe **receivePipe,
                       NSError **error);

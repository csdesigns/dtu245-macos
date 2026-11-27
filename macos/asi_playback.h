#import <IOUSBHost/IOUSBHost.h>

BOOL Dtu245PlayAsi(IOUSBHostDevice *device, IOUSBHostPipe *pipe, uint16_t revision,
                   const char *path, uint32_t bitrate, BOOL (^shouldStop)(void), NSError **error);

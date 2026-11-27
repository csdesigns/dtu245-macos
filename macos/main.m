#import "usb.h"
#include "asi_receive.h"
#include "asi_session.h"
#include "asi_transmit.h"
#include "firmware.h"
#include "pld.h"
#include "vpd.h"

#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint32_t location;
    uint64_t session;
    uint32_t linkSpeed;
    uint16_t product;
    uint16_t revision;
    BOOL hasStrings;
} DeviceInfo;

typedef enum { Probe, Init, Status, Serial, Capture, Play, Loopback, TestTx } Command;

static uint64_t RegistryNumber(io_service_t service, CFStringRef key)
{
    CFTypeRef property = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    uint64_t value = 0;
    if (property != NULL) {
        if (CFGetTypeID(property) == CFNumberGetTypeID()) {
            CFNumberGetValue(property, kCFNumberSInt64Type, &value);
        }
        CFRelease(property);
    }
    return value;
}

static DeviceInfo ReadDeviceInfo(io_service_t service)
{
    return (DeviceInfo){
        .location = (uint32_t)RegistryNumber(service, CFSTR("locationID")),
        .session = RegistryNumber(service, CFSTR("sessionID")),
        .linkSpeed = (uint32_t)RegistryNumber(service, CFSTR("UsbLinkSpeed")),
        .product = (uint16_t)RegistryNumber(service, CFSTR("idProduct")),
        .revision = (uint16_t)RegistryNumber(service, CFSTR("bcdDevice")),
        .hasStrings = RegistryNumber(service, CFSTR("iManufacturer")) != 0 ||
                      RegistryNumber(service, CFSTR("iProduct")) != 0,
    };
}

static void PrintDevice(DeviceInfo info)
{
    printf("%04x:%04x at 0x%08x, bcdDevice 0x%04x, %u Mb/s, %s\n",
           Dtu245VendorID, (unsigned)info.product, info.location, (unsigned)info.revision,
           info.linkSpeed / 1000000, info.hasStrings ? "FX2 firmware present" : "cold boot");
}

static io_iterator_t DeviceIterator(void)
{
    CFMutableDictionaryRef match = [IOUSBHostDevice
        createMatchingDictionaryWithVendorID:@(Dtu245VendorID)
                                   productID:nil
                                    bcdDevice:nil
                                  deviceClass:nil
                               deviceSubclass:nil
                               deviceProtocol:nil
                                        speed:nil
                               productIDArray:@[@(Dtu245ProductID), @(Dtu245AlternateProductID)]];
    io_iterator_t iterator = IO_OBJECT_NULL;
    IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator);
    return iterator;
}

static io_service_t FindDevice(uint32_t location, BOOL list, BOOL *ambiguous)
{
    io_iterator_t iterator = DeviceIterator();
    io_service_t selected = IO_OBJECT_NULL;
    *ambiguous = NO;
    if (iterator == IO_OBJECT_NULL) {
        return IO_OBJECT_NULL;
    }

    io_service_t service;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        DeviceInfo info = ReadDeviceInfo(service);
        if (location != 0 && info.location != location) {
            IOObjectRelease(service);
            continue;
        }
        if (list) {
            PrintDevice(info);
        }
        if (selected == IO_OBJECT_NULL) {
            selected = service;
        } else {
            *ambiguous = YES;
            IOObjectRelease(service);
        }
    }
    IOObjectRelease(iterator);
    return selected;
}

static IOUSBHostDevice *OpenDevice(io_service_t service, NSError **error)
{
    return [[IOUSBHostDevice alloc] initWithIOService:service
                                            options:IOUSBHostObjectInitOptionsNone
                                              queue:nil
                                              error:error
                                    interestHandler:nil];
}

static BOOL LoadFx2(IOUSBHostDevice *device, uint16_t revision, NSError **error)
{
    const Dtu245Fx2Record *firmware = revision >= 6 ? Dtu245Fx2Rev6 : Dtu245Fx2Legacy;
    size_t count = revision >= 6 ? Dtu245Fx2Rev6Count : Dtu245Fx2LegacyCount;

    // CPUCS controls the FX2's 8051. Vendor request 0xa0 writes internal RAM.
    uint8_t reset = 1;
    if (!Dtu245Control(device, 0x40, 0xa0, 0xe600, 0, &reset, sizeof(reset), error)) {
        return NO;
    }
    for (size_t i = 0; i < count && firmware[i].type == 0; ++i) {
        Dtu245Fx2Record record = firmware[i];
        if (!Dtu245Control(device, 0x40, 0xa0, record.address, 0, record.data,
                           record.length, error)) {
            return NO;
        }
    }
    reset = 0;
    return Dtu245Control(device, 0x40, 0xa0, 0xe600, 0, &reset, sizeof(reset), error);
}

static io_service_t WaitForRuntime(DeviceInfo cold)
{
    for (unsigned attempt = 0; attempt < 120; ++attempt) {
        BOOL ambiguous;
        io_service_t service = FindDevice(cold.location, NO, &ambiguous);
        if (service != IO_OBJECT_NULL) {
            DeviceInfo info = ReadDeviceInfo(service);
            if (!ambiguous && info.hasStrings && info.session != cold.session) {
                return service;
            }
            IOObjectRelease(service);
        }
        [NSThread sleepForTimeInterval:0.1];
    }
    return IO_OBJECT_NULL;
}

static IOUSBHostInterface *OpenInterface(IOUSBHostDevice *device, uint8_t number, NSError **error)
{
    // The service can register asynchronously after selecting the configuration.
    for (unsigned attempt = 0; attempt < 20; ++attempt) {
        io_iterator_t children = IO_OBJECT_NULL;
        if (IORegistryEntryGetChildIterator(device.ioService, kIOServicePlane, &children)
            == KERN_SUCCESS) {
            io_service_t child;
            while ((child = IOIteratorNext(children)) != IO_OBJECT_NULL) {
                if (IOObjectConformsTo(child, "IOUSBHostInterface") &&
                    RegistryNumber(child, CFSTR("bInterfaceNumber")) == number) {
                    IOUSBHostInterface *interface = [[IOUSBHostInterface alloc]
                        initWithIOService:child options:IOUSBHostObjectInitOptionsNone
                        queue:nil error:error interestHandler:nil];
                    IOObjectRelease(child);
                    IOObjectRelease(children);
                    return interface;
                }
                IOObjectRelease(child);
            }
            IOObjectRelease(children);
        }
        [NSThread sleepForTimeInterval:0.1];
    }
    if (error != NULL) {
        *error = [NSError errorWithDomain:@"DTU-245 USB" code:1
                                 userInfo:@{NSLocalizedDescriptionKey:
                                     @"USB streaming interface did not appear"}];
    }
    return nil;
}

static IOUSBHostInterface *OpenStreamingInterface(IOUSBHostDevice *device, NSError **error)
{
    const IOUSBConfigurationDescriptor *config =
        [device configurationDescriptorWithIndex:0 error:error];
    if (config == NULL) {
        return nil;
    }
    const IOUSBInterfaceDescriptor *interface = NULL;
    while ((interface = IOUSBGetNextInterfaceDescriptor(config,
                                   (const IOUSBDescriptorHeader *)interface)) != NULL) {
        BOOL bulkOut = NO;
        BOOL bulkIn = NO;
        const IOUSBEndpointDescriptor *endpoint = NULL;
        while ((endpoint = IOUSBGetNextEndpointDescriptor(config, interface,
                                  (const IOUSBDescriptorHeader *)endpoint)) != NULL) {
            if ((endpoint->bmAttributes & 3) == 2) {
                bulkOut |= endpoint->bEndpointAddress == Dtu245FirmwareEndpoint;
                bulkIn |= endpoint->bEndpointAddress == Dtu245ReceiveEndpoint;
            }
        }
        if (bulkOut && bulkIn) {
            if (device.configurationDescriptor == NULL &&
                ![device configureWithValue:config->bConfigurationValue
                            matchInterfaces:YES error:error]) {
                return nil;
            }
            IOUSBHostInterface *opened = OpenInterface(device, interface->bInterfaceNumber, error);
            const IOUSBInterfaceDescriptor *active = opened.interfaceDescriptor;
            if (opened != nil && (active == NULL ||
                                  active->bAlternateSetting != interface->bAlternateSetting) &&
                ![opened selectAlternateSetting:interface->bAlternateSetting error:error]) {
                [opened destroy];
                return nil;
            }
            return opened;
        }
    }
    if (error != NULL) {
        *error = [NSError errorWithDomain:@"DTU-245 USB" code:1
                                 userInfo:@{NSLocalizedDescriptionKey:
                                     @"USB configuration lacks bulk endpoints 0x02 and 0x86"}];
    }
    return nil;
}

static int PrintError(const char *stage, NSError *error)
{
    fprintf(stderr, "%s: %s", stage, error.localizedDescription.UTF8String ?: "unknown error");
    if (error.localizedFailureReason != nil) {
        fprintf(stderr, " %s", error.localizedFailureReason.UTF8String);
    }
    if (error != nil) {
        fprintf(stderr, " [%s 0x%08x]", error.domain.UTF8String, (unsigned)error.code);
    }
    fputc('\n', stderr);
    return EXIT_FAILURE;
}

static int RunCommand(io_service_t service, Command command, const char *input, const char *output,
                      uint32_t bitrate, unsigned seconds)
{
    NSError *error = nil;
    DeviceInfo info = ReadDeviceInfo(service);
    if (command != Serial) {
        PrintDevice(info);
    }
    IOUSBHostDevice *device = OpenDevice(service, &error);
    IOObjectRelease(service);
    if (device == nil) {
        return PrintError("Opening DTU-245", error);
    }

    uint16_t revision = info.revision;
    if (revision < 6 && info.product == Dtu245AlternateProductID) {
        revision = 6;
    }

    uint32_t control = 0;
    if (command == Status || command == Serial) {
        if (!info.hasStrings) {
            fprintf(stderr, "The device is in cold boot. Run dtu245 init first.\n");
            return EXIT_FAILURE;
        }
        if (command == Serial) {
            NSString *serial = Dtu245ReadSerial(device, revision, &error);
            if (serial == nil) {
                return PrintError("Reading the factory serial number", error);
            }
            puts(serial.UTF8String);
            [device destroy];
            return EXIT_SUCCESS;
        }
        if (!Dtu245ReadRegister(device, 0, &control, &error)) {
            return PrintError("Reading FPGA general control", error);
        }
        if (((control >> 16) & 0xff) != 245) {
            fprintf(stderr, "FPGA is offline. Run dtu245 init first.\n");
            return EXIT_FAILURE;
        }
        printf("FPGA firmware version %u (GENCTRL 0x%08x)\n", (control >> 8) & 0xff, control);
        NSError *serialError = nil;
        NSString *serial = Dtu245ReadSerial(device, revision, &serialError);
        if (serial != nil) {
            printf("DekTec factory serial number: %s\n", serial.UTF8String);
        } else {
            PrintError("Factory serial number unavailable", serialError);
        }
        if (!Dtu245PrintAsiReceiveStatus(device, revision, &error)) {
            return PrintError("Reading ASI input status", error);
        }
        return EXIT_SUCCESS;
    }

    if (!info.hasStrings) {
        if (info.product != Dtu245ProductID) {
            fprintf(stderr, "Unexpected product ID in cold boot: 0x%04x\n", (unsigned)info.product);
            return EXIT_FAILURE;
        }
        printf("Loading FX2 firmware into RAM for hardware revision %u...\n", (unsigned)revision);
        if (!LoadFx2(device, revision, &error)) {
            return PrintError("Loading FX2 firmware; reconnect USB before retrying", error);
        }
        [device destroy];
        service = WaitForRuntime(info);
        if (service == IO_OBJECT_NULL) {
            fprintf(stderr, "Timed out waiting for FX2 re-enumeration at 0x%08x\n", info.location);
            return EXIT_FAILURE;
        }
        DeviceInfo runtime = ReadDeviceInfo(service);
        PrintDevice(runtime);
        device = OpenDevice(service, &error);
        IOObjectRelease(service);
        if (device == nil) {
            return PrintError("Opening re-enumerated DTU-245", error);
        }
    }

    IOUSBHostInterface *interface = OpenStreamingInterface(device, &error);
    if (interface == nil) {
        return PrintError("Opening the DTU-245 USB streaming interface", error);
    }
    IOUSBHostPipe *firmwarePipe = [interface copyPipeWithAddress:Dtu245FirmwareEndpoint error:&error];
    if (firmwarePipe == nil) {
        return PrintError("Opening bulk OUT 0x02", error);
    }
    IOUSBHostPipe *receivePipe = [interface copyPipeWithAddress:Dtu245ReceiveEndpoint error:&error];
    if (receivePipe == nil) {
        return PrintError("Opening bulk IN 0x86", error);
    }

    if (!Dtu245ReadRegister(device, 0, &control, NULL) || ((control >> 16) & 0xff) != 245) {
        printf("Loading FPGA firmware for hardware revision %u...\n", (unsigned)revision);
        if (!Dtu245LoadPld(device, firmwarePipe, revision, &error)) {
            return PrintError("Loading FPGA firmware", error);
        }
        if (!Dtu245ReadRegister(device, 0, &control, &error)) {
            return PrintError("Reading FPGA general control", error);
        }
    }
    printf("FPGA reports DTU-%u, firmware version %u (GENCTRL 0x%08x)\n",
           (control >> 16) & 0xff, (control >> 8) & 0xff, control);
    printf("Bulk endpoints available: OUT 0x%02x, IN 0x%02x\n",
           Dtu245FirmwareEndpoint, Dtu245ReceiveEndpoint);
    int result = EXIT_SUCCESS;
    if (command == TestTx) {
        if (!Dtu245TestAsiTransmitFifo(device, firmwarePipe, revision, &error)) {
            result = PrintError("Testing the ASI transmit FIFO", error);
        } else {
            printf("USB transmit FIFO test passed in HOLD mode.\n");
        }
    } else if (command == Capture || command == Play || command == Loopback) {
        if (!Dtu245RunAsiSession(device, firmwarePipe, receivePipe, revision, input, output,
                                 bitrate, seconds, &error)) {
            const char *stage = command == Capture ? "Capturing ASI" : "Playing ASI";
            if (command == Loopback) {
                stage = "ASI loopback";
            }
            result = PrintError(stage, error);
        }
    }
    [interface destroy];
    [device destroy];
    return result;
}

static void Usage(FILE *stream)
{
    fprintf(stream, "Usage: dtu245 probe\n"
                    "       dtu245 init [USB-location-hex]\n"
                    "       dtu245 status [USB-location-hex]\n"
                    "       dtu245 serial [USB-location-hex]\n"
                    "       dtu245 capture OUTPUT.ts SECONDS [USB-location-hex]\n"
                    "       dtu245 play INPUT.ts BITRATE [USB-location-hex]\n"
                    "       dtu245 loopback INPUT.ts OUTPUT.ts BITRATE SECONDS [USB-location-hex]\n"
                    "       dtu245 test-tx [USB-location-hex]\n");
}

static unsigned long ParsePositive(const char *text, int base, unsigned long max)
{
    if (!isxdigit((unsigned char)*text)) {
        return 0;
    }
    char *end;
    errno = 0;
    unsigned long parsed = strtoul(text, &end, base);
    if (errno != 0 || end == text || *end != '\0' || parsed > max) {
        return 0;
    }
    return parsed;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        if (argc == 2 && strcmp(argv[1], "--help") == 0) {
            Usage(stdout);
            return EXIT_SUCCESS;
        }
        Command command;
        const char *input = NULL;
        const char *output = NULL;
        uint32_t bitrate = 0;
        unsigned seconds = 0;
        unsigned locationIndex = 0;
        if (argc == 2 && strcmp(argv[1], "probe") == 0) {
            command = Probe;
        } else if ((argc == 4 || argc == 5) && strcmp(argv[1], "capture") == 0) {
            command = Capture;
            output = argv[2];
            seconds = (unsigned)ParsePositive(argv[3], 10, UINT_MAX);
            locationIndex = 4;
        } else if ((argc == 4 || argc == 5) && strcmp(argv[1], "play") == 0) {
            command = Play;
            input = argv[2];
            bitrate = (uint32_t)ParsePositive(argv[3], 10, UINT32_MAX);
            locationIndex = 4;
        } else if ((argc == 6 || argc == 7) && strcmp(argv[1], "loopback") == 0) {
            command = Loopback;
            input = argv[2];
            output = argv[3];
            bitrate = (uint32_t)ParsePositive(argv[4], 10, UINT32_MAX);
            seconds = (unsigned)ParsePositive(argv[5], 10, UINT_MAX);
            locationIndex = 6;
        } else if ((argc == 2 || argc == 3) && strcmp(argv[1], "init") == 0) {
            command = Init;
            locationIndex = 2;
        } else if ((argc == 2 || argc == 3) && strcmp(argv[1], "status") == 0) {
            command = Status;
            locationIndex = 2;
        } else if ((argc == 2 || argc == 3) && strcmp(argv[1], "serial") == 0) {
            command = Serial;
            locationIndex = 2;
        } else if ((argc == 2 || argc == 3) && strcmp(argv[1], "test-tx") == 0) {
            command = TestTx;
            locationIndex = 2;
        } else {
            Usage(stderr);
            return EXIT_FAILURE;
        }
        if (output != NULL && seconds == 0) {
            fprintf(stderr, "Capture duration must be a positive number of seconds.\n");
            return EXIT_FAILURE;
        }
        if (input != NULL && bitrate == 0) {
            fprintf(stderr, "Playback bitrate must be a positive number of bits per second.\n");
            return EXIT_FAILURE;
        }
        uint32_t location = 0;
        if (locationIndex != 0 && locationIndex < (unsigned)argc) {
            location = (uint32_t)ParsePositive(argv[locationIndex], 16, UINT32_MAX);
            if (location == 0) {
                fprintf(stderr, "Invalid USB location: %s\n", argv[locationIndex]);
                return EXIT_FAILURE;
            }
        }

        BOOL ambiguous;
        io_service_t service = FindDevice(location, command == Probe, &ambiguous);
        if (service == IO_OBJECT_NULL) {
            fprintf(stderr, "No DekTec DTU-245 found.\n");
            return EXIT_FAILURE;
        }
        if (command == Probe) {
            IOObjectRelease(service);
            return EXIT_SUCCESS;
        }
        if (ambiguous) {
            IOObjectRelease(service);
            fprintf(stderr, "Several DTU-245 devices found. Run probe and pass a USB location.\n");
            return EXIT_FAILURE;
        }
        return RunCommand(service, command, input, output, bitrate, seconds);
    }
}

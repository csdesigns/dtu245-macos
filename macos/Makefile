CC := xcrun clang
PYTHON ?= python3
CFLAGS ?= -O2 -g
WARNINGS := -Wall -Wextra -Werror
FRAMEWORKS := -framework Foundation -framework IOKit -framework IOUSBHost
BUILD := build
SDK_FIRMWARE := ../LinuxSDK/Drivers/Dtu/Source/DtuFwStore.c
LIB_OBJECTS := $(BUILD)/usb.o $(BUILD)/pld.o $(BUILD)/firmware.o \
               $(BUILD)/asi_receive.o $(BUILD)/asi_transmit.o $(BUILD)/asi_playback.o \
               $(BUILD)/asi_session.o $(BUILD)/vpd.o $(BUILD)/dtu245_device.o $(BUILD)/dtu245_api.o
OBJECTS := $(BUILD)/main.o $(LIB_OBJECTS)

.PHONY: all clean package
.DELETE_ON_ERROR:

all: $(BUILD)/dtu245 $(BUILD)/libdtu245.a

$(BUILD)/libdtu245.a: $(LIB_OBJECTS)
	ar rcs $@ $^

package: $(BUILD)/DTU-245-macOS.pkg

$(BUILD)/DTU-245-macOS.pkg: $(BUILD)/dtu245 $(BUILD)/libdtu245.a package.sh README.md \
                            dtu245_api.h ../LinuxSDK/License pld.m extract_firmware.py
	/bin/sh package.sh $(BUILD)/dtu245 $(BUILD)/libdtu245.a $@

$(BUILD):
	mkdir -p $@

ifneq ($(wildcard firmware/firmware.c),)
$(BUILD)/firmware.c: firmware/firmware.c | $(BUILD)
	cp $< $@
else
$(BUILD)/firmware.c: extract_firmware.py $(SDK_FIRMWARE) | $(BUILD)
	$(PYTHON) extract_firmware.py $(SDK_FIRMWARE) > $@
endif

$(BUILD)/firmware.o: $(BUILD)/firmware.c firmware.h
	$(CC) $(CFLAGS) $(WARNINGS) -I. -c $< -o $@

$(BUILD)/%.o: %.m | $(BUILD)
	$(CC) $(CFLAGS) $(WARNINGS) -fobjc-arc -MMD -MP -c $< -o $@

$(BUILD)/dtu245: $(OBJECTS)
	$(CC) $(LDFLAGS) $^ $(FRAMEWORKS) -o $@

clean:
	rm -f $(OBJECTS) $(OBJECTS:.o=.d) $(BUILD)/firmware.c $(BUILD)/dtu245 \
        $(BUILD)/libdtu245.a $(BUILD)/DTU-245-macOS.pkg

-include $(OBJECTS:.o=.d)

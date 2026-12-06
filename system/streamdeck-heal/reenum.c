// Managed by kosako/dotfiles (streamdeck-heal module, #653).
//
// streamdeck-reenum: ask macOS to enumerate the Stream Deck MK.2 (USB vendor
// 4057, product 165) again, as unplugging and plugging it back in would.
// When the device's control channel has gone out of step, the Stream Deck
// app fails to read its firmware version on the next wake ("Preheat ...
// Read FW version: FAILED") and drops it until it is replugged; a new
// enumeration clears that (measured twice, 2026-11-26 and 11-27: the device
// came back under a new registry id, and the app connected to it again on
// its own, with no app restart). See docs/streamdeck.md.
//
// Usage:
//   streamdeck-reenum                 list each matching device's registry
//                                     id; opens nothing
//   streamdeck-reenum --reenumerate   open each matching device and ask for
//                                     a new enumeration (USBDeviceReEnumerate)
//
// Output, one line each: "found registry id 0x<hex>" per device, and with
// --reenumerate "open: 0x<kern_return_t>" and "reenumerate: 0x<...>". The
// registry id is the IORegistry entry's id, not the device's serial number;
// nothing else of the device is printed.
// Exit status: 0 done, 1 an open or the re-enumeration failed, 2 the
// registry could not be searched, 3 no matching device, 64 usage.
//
// Built by scripts/streamdeck-heal-build.sh (a person runs it; chezmoi apply
// never builds): no root, IOKit and CoreFoundation only.
#include <stdio.h>
#include <string.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>

enum { kVendor = 4057, kProduct = 165 };

static int reenumerate(io_service_t service) {
  IOCFPlugInInterface **plug = NULL;
  SInt32 score = 0;
  kern_return_t kr = IOCreatePlugInInterfaceForService(service, kIOUSBDeviceUserClientTypeID,
                                                       kIOCFPlugInInterfaceID, &plug, &score);
  if (kr != KERN_SUCCESS || plug == NULL) {
    printf("plugin: 0x%x\n", kr);
    return 1;
  }
  IOUSBDeviceInterface245 **dev = NULL;
  HRESULT hr = (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID245),
                                       (LPVOID *)&dev);
  (*plug)->Release(plug);
  if (hr != S_OK || dev == NULL) {
    printf("query interface: 0x%x\n", (unsigned int)hr);
    return 1;
  }
  int rc = 0;
  kr = (*dev)->USBDeviceOpen(dev);
  printf("open: 0x%x\n", kr);
  if (kr == kIOReturnSuccess) {
    kr = (*dev)->USBDeviceReEnumerate(dev, 0);
    printf("reenumerate: 0x%x\n", kr);
    if (kr != kIOReturnSuccess) {
      rc = 1;
    }
    (*dev)->USBDeviceClose(dev);
  } else {
    rc = 1;
  }
  (*dev)->Release(dev);
  return rc;
}

int main(int argc, char **argv) {
  int doit = 0;
  if (argc == 2 && strcmp(argv[1], "--reenumerate") == 0) {
    doit = 1;
  } else if (argc != 1) {
    fprintf(stderr, "usage: streamdeck-reenum [--reenumerate]\n");
    return 64;
  }
  int vendor = kVendor, product = kProduct;
  CFMutableDictionaryRef match = IOServiceMatching("IOUSBHostDevice");
  if (match == NULL) {
    printf("match: no dictionary\n");
    return 2;
  }
  CFNumberRef v = CFNumberCreate(NULL, kCFNumberIntType, &vendor);
  CFNumberRef p = CFNumberCreate(NULL, kCFNumberIntType, &product);
  CFDictionarySetValue(match, CFSTR("idVendor"), v);
  CFDictionarySetValue(match, CFSTR("idProduct"), p);
  CFRelease(v);
  CFRelease(p);
  io_iterator_t it = IO_OBJECT_NULL;
  // IOServiceGetMatchingServices consumes the matching dictionary.
  kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, match, &it);
  if (kr != KERN_SUCCESS) {
    printf("match: 0x%x\n", kr);
    return 2;
  }
  int found = 0, rc = 0;
  io_service_t service;
  while ((service = IOIteratorNext(it)) != IO_OBJECT_NULL) {
    found++;
    uint64_t id = 0;
    IORegistryEntryGetRegistryEntryID(service, &id);
    printf("found registry id 0x%llx\n", (unsigned long long)id);
    if (doit && reenumerate(service) != 0) {
      rc = 1;
    }
    IOObjectRelease(service);
  }
  IOObjectRelease(it);
  if (found == 0) {
    printf("no device\n");
    return 3;
  }
  return rc;
}

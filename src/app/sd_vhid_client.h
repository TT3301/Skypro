// sd_vhid_client.h — Dual-channel client for SkyDriverHIDBridge + IOKit VHID discovery

#ifndef SD_VHID_CLIENT_H
#define SD_VHID_CLIENT_H

#include "sd_vhid_proto.h"
#include <stdatomic.h>
#include <stdint.h>

extern _Atomic int     gVHIDBridgeOnline;
extern _Atomic int     gVHIDMouseReady;
extern _Atomic int     gVHIDKbdReady;
extern _Atomic int64_t gVHIDMouseDevID;
extern _Atomic int64_t gVHIDKbdDevID;

// Lock-free VHID IORegistryEntryID matchers (supports multiple DriverKit service instances)
int  sdVHIDHasMouseDevID(void);
int  sdVHIDHasKbdDevID(void);
int  sdVHIDMatchesMouseDevID(int64_t f87);
int  sdVHIDMatchesKbdDevID(int64_t f87);

// Dedicated lock-free channel for hidRelayThread only
int  sdVHIDRelayRequest(const SDBridgeRequest *req);

// Status/reset channel (mutex-guarded, safe from any thread)
int  sdVHIDIsReady(void);
void sdVHIDProbeStatus(void);
void sdVHIDSendReset(void);
void sdVHIDGetStatusSnapshot(SDBridgeReply *outReply, int *outOnline);
void sdVHIDRefreshRegistryIDs(void);
void sdVHIDStartStatusThread(void);

#endif // SD_VHID_CLIENT_H

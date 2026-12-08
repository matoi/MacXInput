/*
 * MacXInput CrossOver / Wine XInput Bridge DLL (xinput1_4.dll / xinput1_3.dll / xinput9_1_0.dll)
 *
 * Reads controller state directly from the macOS host shared memory file
 * mapped at Z:\tmp\macxinput.shm using a lock-free seqlock.
 * Zero syscalls on the per-frame XInputGetState hot path.
 *
 * Incoming player slots are first served from MacXInput shared memory; any
 * slot that MacXInput does not own is forwarded to Wine's own
 * xinput1_4_wine.dll (loaded lazily from the bridge DLL directory).  This keeps
 * native macOS controllers (paired wirelessly with CrossOver) working while
 * MacXInput controllers are merged into the same 0..3 player range.
 */

#ifdef MXIP_HOST_TEST
#include <stddef.h>
#include <stdint.h>
#include <string.h>
typedef uint32_t DWORD;
#else
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdint.h>
#include <string.h>
#endif

#define MXIP_MAGIC     0x5049584DU /* "MXIP" */
#define MXIP_VERSION   1U
#define MXIP_MAX_SLOTS 4U
#define MXIP_SHM_PATH  "Z:\\tmp\\macxinput.shm"

#define MXIP_FLAG_WINE_PRIORITY 0x00000001U
#define MXIP_FLAG_AUTO_REASSIGN 0x00000002U

/* Host heartbeat is written by MacXInput into slots[2].wineFeedback. */
#define MXIP_HOST_HEARTBEAT_TIMEOUT_MS 3000ULL

#define MXIP_ROUTE_AUTO  0U
#define MXIP_ROUTE_NONE  1U
#define MXIP_ROUTE_SHM   2U
#define MXIP_ROUTE_WINE  3U
#define MXIP_ROUTE_KIND_MASK 0xFFU

#define MXIP_TARGET_NONE 0
#define MXIP_TARGET_SHM  1
#define MXIP_TARGET_WINE 2

#ifndef ERROR_DEVICE_NOT_CONNECTED
#define ERROR_DEVICE_NOT_CONNECTED 1167L
#endif
#ifndef ERROR_EMPTY
#define ERROR_EMPTY 4306L
#endif

#pragma pack(push, 1)
typedef struct {
    uint32_t magic;
    uint32_t version;
    uint32_t maxSlots;
    uint32_t flags;
} SharedHeader;

typedef struct {
    volatile int32_t sequence;
    uint32_t connected;
    uint32_t packetNumber;
    uint16_t buttons;
    uint8_t  leftTrigger;
    uint8_t  rightTrigger;
    int16_t  leftStickX;
    int16_t  leftStickY;
    int16_t  rightStickX;
    int16_t  rightStickY;
    uint32_t routeSpec;
    uint32_t wineFeedback;
} SharedSlot;

typedef struct {
    SharedHeader header;
    SharedSlot   slots[MXIP_MAX_SLOTS];
} SharedMemoryBlock;
#pragma pack(pop)

typedef struct {
    int   target;
    DWORD index;
} MXSlotRoute;

static MXSlotRoute make_slot_route(int target, DWORD index) {
    MXSlotRoute route;
    route.target = target;
    route.index = index;
    return route;
}

/*
 * Host liveness tracker. `hostHeartbeat == 0` means the host has not started publishing
 * a heartbeat yet, so legacy writers stay "alive" forever. Once a non-zero value has been
 * observed, the host must keep advancing it at least every 3000 ms.
 */
typedef struct {
    uint32_t lastHeartbeat;
    uint64_t lastChangeMs;
    int      seenNonZero;
} MXHostHeartbeatTracker;

static int is_host_heartbeat_alive(
    MXHostHeartbeatTracker *tracker,
    uint32_t currentHeartbeat,
    uint64_t nowMs
) {
    if (tracker == NULL) {
        return 1;
    }

    if (currentHeartbeat == 0) {
        if (!tracker->seenNonZero) {
            return 1;
        }
        if (nowMs < tracker->lastChangeMs) {
            return 1;
        }
        /* Survive the brief window where a restarted host has just memset the file. */
        return (nowMs - tracker->lastChangeMs) < MXIP_HOST_HEARTBEAT_TIMEOUT_MS;
    }

    if (!tracker->seenNonZero) {
        tracker->seenNonZero = 1;
        tracker->lastHeartbeat = currentHeartbeat;
        tracker->lastChangeMs = nowMs;
        return 1;
    }

    if (currentHeartbeat != tracker->lastHeartbeat) {
        tracker->lastHeartbeat = currentHeartbeat;
        tracker->lastChangeMs = nowMs;
        return 1;
    }

    if (nowMs < tracker->lastChangeMs) {
        return 1;
    }
    return (nowMs - tracker->lastChangeMs) < MXIP_HOST_HEARTBEAT_TIMEOUT_MS;
}

/*
 * Sticky per-player latch. It remembers which SHM/Wine source owned each game-facing player
 * slot so an unplugged controller keeps its slot reserved until the routing epoch changes.
 */
typedef struct {
    int      initialized;
    uint32_t resetEpoch;
    uint32_t lastFlags;
    uint8_t  latched[MXIP_MAX_SLOTS];
    uint8_t  latchTarget[MXIP_MAX_SLOTS];
    DWORD    latchIndex[MXIP_MAX_SLOTS];
} MXSlotStickyState;

static int route_spec_is_auto(uint32_t spec) {
    return (spec & MXIP_ROUTE_KIND_MASK) == MXIP_ROUTE_AUTO;
}

static void clear_sticky_conflict(
    MXSlotStickyState *state,
    DWORD count,
    DWORD keepSlot,
    int target,
    DWORD index
) {
    for (DWORD q = 0; q < count; ++q) {
        if (q == keepSlot || !state->latched[q]) {
            continue;
        }
        if (state->latchTarget[q] == target && state->latchIndex[q] == index) {
            state->latched[q] = 0;
        }
    }
}

static DWORD first_unused_wine(
    const uint8_t *usedWine,
    DWORD slotCount,
    uint32_t wineMask,
    int connectedOnly
) {
    for (DWORD w = 0; w < slotCount; ++w) {
        if (!usedWine[w] && (!connectedOnly || (wineMask & (1U << w)) != 0)) {
            return w;
        }
    }
    return slotCount;
}

static DWORD first_unused_connected_shm(
    const uint32_t *connected,
    const uint8_t *usedShm,
    DWORD slotCount
) {
    for (DWORD s = 0; s < slotCount; ++s) {
        if (connected[s] != 0 && !usedShm[s]) {
            return s;
        }
    }
    return slotCount;
}

/*
 * Pure deterministic slot-routing decision shared by every XInput entry point.
 * Explicit routes are reserved first, then AUTO routes are filled in player
 * order. The four-source arrays make every assignment unique without depending
 * on Win32 state, which also keeps this helper host-testable.
 */
static MXSlotRoute resolve_slot_route_ex(
    DWORD dwUserIndex,
    const uint32_t *connected,
    const uint32_t *routeSpecs,
    DWORD slotCount,
    uint32_t flags,
    uint32_t wineMask
) {
    MXSlotRoute routes[MXIP_MAX_SLOTS];
    uint8_t usedShm[MXIP_MAX_SLOTS] = {0, 0, 0, 0};
    uint8_t usedWine[MXIP_MAX_SLOTS] = {0, 0, 0, 0};
    DWORD count = slotCount < MXIP_MAX_SLOTS ? slotCount : MXIP_MAX_SLOTS;

    if (connected == NULL) {
        return make_slot_route(MXIP_TARGET_WINE, dwUserIndex);
    }
    if (dwUserIndex >= slotCount || dwUserIndex >= count) {
        return make_slot_route(MXIP_TARGET_NONE, dwUserIndex);
    }

    for (DWORD p = 0; p < count; ++p) {
        routes[p] = make_slot_route(MXIP_TARGET_NONE, p);
    }

    /* Pass 1: reserve every explicit source before assigning any AUTO slot. */
    if (routeSpecs != NULL) {
        for (DWORD p = 0; p < count; ++p) {
            uint32_t spec = routeSpecs[p];
            uint32_t kind = spec & MXIP_ROUTE_KIND_MASK;
            DWORD source = spec >> 8;
            if (kind == MXIP_ROUTE_AUTO) {
                continue;
            }
            if (kind == MXIP_ROUTE_SHM && source < count) {
                routes[p] = make_slot_route(MXIP_TARGET_SHM, source);
                usedShm[source] = 1;
            } else if (kind == MXIP_ROUTE_WINE && source < count) {
                routes[p] = make_slot_route(MXIP_TARGET_WINE, source);
                usedWine[source] = 1;
            }
        }
    }

    /* Pass 2: fill AUTO slots according to the selected source priority. */
    if ((flags & MXIP_FLAG_WINE_PRIORITY) == 0) {
        for (DWORD p = 0; p < count; ++p) {
            if (routes[p].target == MXIP_TARGET_NONE &&
                (routeSpecs == NULL || routeSpecs[p] == MXIP_ROUTE_AUTO) &&
                connected[p] != 0 && !usedShm[p]) {
                routes[p] = make_slot_route(MXIP_TARGET_SHM, p);
                usedShm[p] = 1;
            }
        }
        for (DWORD p = 0; p < count; ++p) {
            if (routes[p].target != MXIP_TARGET_NONE ||
                (routeSpecs != NULL && routeSpecs[p] != MXIP_ROUTE_AUTO)) {
                continue;
            }
            DWORD s = first_unused_connected_shm(connected, usedShm, count);
            if (s < count) {
                routes[p] = make_slot_route(MXIP_TARGET_SHM, s);
                usedShm[s] = 1;
            }
        }
        for (DWORD p = 0; p < count; ++p) {
            if (routes[p].target != MXIP_TARGET_NONE ||
                (routeSpecs != NULL && routeSpecs[p] != MXIP_ROUTE_AUTO)) {
                continue;
            }
            DWORD w = first_unused_wine(usedWine, count, wineMask, 1);
            if (w < count) {
                routes[p] = make_slot_route(MXIP_TARGET_WINE, w);
                usedWine[w] = 1;
            }
        }
        for (DWORD p = 0; p < count; ++p) {
            if (routes[p].target != MXIP_TARGET_NONE ||
                (routeSpecs != NULL && routeSpecs[p] != MXIP_ROUTE_AUTO)) {
                continue;
            }
            DWORD w = first_unused_wine(usedWine, count, wineMask, 0);
            if (w < count) {
                routes[p] = make_slot_route(MXIP_TARGET_WINE, w);
                usedWine[w] = 1;
            }
        }
    } else {
        for (DWORD p = 0; p < count; ++p) {
            if (routes[p].target != MXIP_TARGET_NONE ||
                (routeSpecs != NULL && routeSpecs[p] != MXIP_ROUTE_AUTO)) {
                continue;
            }
            DWORD w = first_unused_wine(usedWine, count, wineMask, 1);
            if (w < count) {
                routes[p] = make_slot_route(MXIP_TARGET_WINE, w);
                usedWine[w] = 1;
            }
        }
        for (DWORD p = 0; p < count; ++p) {
            if (routes[p].target != MXIP_TARGET_NONE ||
                (routeSpecs != NULL && routeSpecs[p] != MXIP_ROUTE_AUTO)) {
                continue;
            }
            DWORD s = first_unused_connected_shm(connected, usedShm, count);
            if (s < count) {
                routes[p] = make_slot_route(MXIP_TARGET_SHM, s);
                usedShm[s] = 1;
            }
        }
        for (DWORD p = 0; p < count; ++p) {
            if (routes[p].target != MXIP_TARGET_NONE ||
                (routeSpecs != NULL && routeSpecs[p] != MXIP_ROUTE_AUTO)) {
                continue;
            }
            DWORD w = first_unused_wine(usedWine, count, wineMask, 0);
            if (w < count) {
                routes[p] = make_slot_route(MXIP_TARGET_WINE, w);
                usedWine[w] = 1;
            }
        }
    }

    return routes[dwUserIndex];
}

/*
 * Sticky resolver used while `MXIP_FLAG_AUTO_REASSIGN` is off (the default).
 *
 * The latch keeps a disconnected source pinned to its player slot. New sources fill only the
 * remaining unlatched AUTO slots, and never reuse a slot belonging to a reserved source.
 */
static MXSlotRoute resolve_slot_route_sticky(
    MXSlotStickyState *state,
    DWORD dwUserIndex,
    const uint32_t *connected,
    const uint32_t *routeSpecs,
    DWORD slotCount,
    uint32_t flags,
    uint32_t wineMask,
    uint32_t resetEpoch
) {
    MXSlotRoute routes[MXIP_MAX_SLOTS];
    uint8_t usedShm[MXIP_MAX_SLOTS] = {0, 0, 0, 0};
    uint8_t usedWine[MXIP_MAX_SLOTS] = {0, 0, 0, 0};
    DWORD count = slotCount < MXIP_MAX_SLOTS ? slotCount : MXIP_MAX_SLOTS;

    if (state == NULL) {
        return resolve_slot_route_ex(
            dwUserIndex, connected, routeSpecs, slotCount, flags, wineMask
        );
    }

    /* Dynamic mode restores the historical promotion/shift behavior immediately. */
    if ((flags & MXIP_FLAG_AUTO_REASSIGN) != 0) {
        state->initialized = 0;
        state->lastFlags = flags;
        memset(state->latched, 0, sizeof(state->latched));
        return resolve_slot_route_ex(
            dwUserIndex, connected, routeSpecs, slotCount, flags, wineMask
        );
    }

    if (connected == NULL) {
        state->initialized = 0;
        return make_slot_route(MXIP_TARGET_WINE, dwUserIndex);
    }
    if (dwUserIndex >= slotCount || dwUserIndex >= count) {
        return make_slot_route(MXIP_TARGET_NONE, dwUserIndex);
    }

    int reset = !state->initialized || state->resetEpoch != resetEpoch ||
        ((state->lastFlags & MXIP_FLAG_AUTO_REASSIGN) != 0);
    state->lastFlags = flags;
    if (reset) {
        memset(state->latched, 0, sizeof(state->latched));
        memset(state->latchTarget, 0, sizeof(state->latchTarget));
        memset(state->latchIndex, 0, sizeof(state->latchIndex));
        state->initialized = 1;
        state->resetEpoch = resetEpoch;
    }

    for (DWORD p = 0; p < count; ++p) {
        routes[p] = make_slot_route(MXIP_TARGET_NONE, p);
    }

    /* Pass 1: explicit routes always win and evict conflicting stale latches. */
    if (routeSpecs != NULL) {
        for (DWORD p = 0; p < count; ++p) {
            uint32_t spec = routeSpecs[p];
            uint32_t kind = spec & MXIP_ROUTE_KIND_MASK;
            DWORD source = spec >> 8;
            if (route_spec_is_auto(spec)) {
                continue;
            }
            state->latched[p] = 0;
            if (kind == MXIP_ROUTE_SHM && source < count) {
                routes[p] = make_slot_route(MXIP_TARGET_SHM, source);
                usedShm[source] = 1;
                clear_sticky_conflict(
                    state, count, p, MXIP_TARGET_SHM, source
                );
            } else if (kind == MXIP_ROUTE_WINE && source < count) {
                routes[p] = make_slot_route(MXIP_TARGET_WINE, source);
                usedWine[source] = 1;
                clear_sticky_conflict(
                    state, count, p, MXIP_TARGET_WINE, source
                );
            }
        }
    }

    /* Pass 2: preserve latched AUTO slots even when their source is currently disconnected. */
    for (DWORD p = 0; p < count; ++p) {
        if (routeSpecs != NULL && !route_spec_is_auto(routeSpecs[p])) {
            continue;
        }
        if (!state->latched[p]) {
            continue;
        }
        int target = state->latchTarget[p];
        DWORD index = state->latchIndex[p];
        if (target == MXIP_TARGET_SHM && index < count && !usedShm[index]) {
            routes[p] = make_slot_route(MXIP_TARGET_SHM, index);
            usedShm[index] = 1;
        } else if (target == MXIP_TARGET_WINE && index < count && !usedWine[index]) {
            routes[p] = make_slot_route(MXIP_TARGET_WINE, index);
            usedWine[index] = 1;
        } else {
            state->latched[p] = 0;
        }
    }

    /* Pass 3: only currently connected, unused sources may fill unlatched AUTO slots. */
    for (DWORD p = 0; p < count; ++p) {
        if (routeSpecs != NULL && !route_spec_is_auto(routeSpecs[p])) {
            continue;
        }
        if (routes[p].target != MXIP_TARGET_NONE || state->latched[p]) {
            continue;
        }

        DWORD chosenShm = count;
        DWORD chosenWine = count;
        if ((flags & MXIP_FLAG_WINE_PRIORITY) == 0) {
            chosenShm = first_unused_connected_shm(connected, usedShm, count);
            if (chosenShm >= count) {
                chosenWine = first_unused_wine(usedWine, count, wineMask, 1);
            }
        } else {
            chosenWine = first_unused_wine(usedWine, count, wineMask, 1);
            if (chosenWine >= count) {
                chosenShm = first_unused_connected_shm(connected, usedShm, count);
            }
        }

        if (chosenShm < count) {
            routes[p] = make_slot_route(MXIP_TARGET_SHM, chosenShm);
            usedShm[chosenShm] = 1;
            state->latched[p] = 1;
            state->latchTarget[p] = MXIP_TARGET_SHM;
            state->latchIndex[p] = chosenShm;
        } else if (chosenWine < count) {
            routes[p] = make_slot_route(MXIP_TARGET_WINE, chosenWine);
            usedWine[chosenWine] = 1;
            state->latched[p] = 1;
            state->latchTarget[p] = MXIP_TARGET_WINE;
            state->latchIndex[p] = chosenWine;
        }
    }

    return routes[dwUserIndex];
}

/* Legacy AUTO routing is the new resolver with no explicit metadata. */
static MXSlotRoute resolve_slot_route(
    DWORD dwUserIndex,
    const uint32_t *connected,
    DWORD slotCount
) {
    return resolve_slot_route_ex(dwUserIndex, connected, NULL, slotCount, 0, 0);
}

#ifndef MXIP_HOST_TEST

/* Standard Win32 XInput structures */
typedef struct {
    WORD  wButtons;
    BYTE  bLeftTrigger;
    BYTE  bRightTrigger;
    SHORT sThumbLX;
    SHORT sThumbLY;
    SHORT sThumbRX;
    SHORT sThumbRY;
} MX_XINPUT_GAMEPAD;

typedef struct {
    DWORD             dwPacketNumber;
    MX_XINPUT_GAMEPAD Gamepad;
} MX_XINPUT_STATE;

typedef struct {
    WORD wLeftMotorSpeed;
    WORD wRightMotorSpeed;
} MX_XINPUT_VIBRATION;

typedef struct {
    BYTE                Type;
    BYTE                SubType;
    WORD                Flags;
    MX_XINPUT_GAMEPAD   Gamepad;
    MX_XINPUT_VIBRATION Vibration;
} MX_XINPUT_CAPABILITIES;

typedef struct {
    BYTE BatteryType;
    BYTE BatteryLevel;
} MX_XINPUT_BATTERY_INFORMATION;

typedef struct {
    WORD  VirtualKey;
    WCHAR Unicode;
    WORD  Flags;
    BYTE  UserIndex;
    BYTE  HidCode;
} MX_XINPUT_KEYSTROKE;

typedef DWORD (WINAPI *MX_PFN_XInputGetState)(DWORD, MX_XINPUT_STATE *);
typedef DWORD (WINAPI *MX_PFN_XInputGetStateEx)(DWORD, MX_XINPUT_STATE *);
typedef DWORD (WINAPI *MX_PFN_XInputSetState)(DWORD, MX_XINPUT_VIBRATION *);
typedef DWORD (WINAPI *MX_PFN_XInputGetCapabilities)(DWORD, DWORD, MX_XINPUT_CAPABILITIES *);
typedef void (WINAPI *MX_PFN_XInputEnable)(BOOL);
typedef DWORD (WINAPI *MX_PFN_XInputGetBatteryInformation)(DWORD, BYTE, MX_XINPUT_BATTERY_INFORMATION *);
typedef DWORD (WINAPI *MX_PFN_XInputGetKeystroke)(DWORD, DWORD, MX_XINPUT_KEYSTROKE *);
typedef DWORD (WINAPI *MX_PFN_XInputGetAudioDeviceIds)(DWORD, LPWSTR, UINT *, LPWSTR, UINT *);
typedef DWORD (WINAPI *MX_PFN_XInputGetDSoundAudioDeviceGuids)(DWORD, GUID *, GUID *);

typedef struct {
    MX_PFN_XInputGetState                  getState;
    MX_PFN_XInputGetStateEx                getStateEx;
    MX_PFN_XInputSetState                  setState;
    MX_PFN_XInputGetCapabilities           getCapabilities;
    MX_PFN_XInputEnable                    enable;
    MX_PFN_XInputGetBatteryInformation     getBatteryInformation;
    MX_PFN_XInputGetKeystroke              getKeystroke;
    MX_PFN_XInputGetAudioDeviceIds         getAudioDeviceIds;
    MX_PFN_XInputGetDSoundAudioDeviceGuids getDSoundAudioDeviceGuids;
} MXFallbackApi;

static HINSTANCE          g_hInstance = NULL;
static HANDLE             g_file = INVALID_HANDLE_VALUE;
static HANDLE             g_mapping = NULL;
static SharedMemoryBlock *g_shm = NULL;
static CRITICAL_SECTION   g_initLock;
static BOOL               g_lockInitialized = FALSE;
static BOOL               g_mapAttempted = FALSE;
static ULONGLONG          g_lastMapAttempt = 0;
static HMODULE            g_fallbackModule = NULL;
static MXFallbackApi      g_fallback;
/* 0 = uninitialized, 1 = loading in progress, 2 = ready */
static volatile LONG      g_fallbackState = 0;
static BOOL               g_shmWritable = FALSE;
static volatile uint32_t  g_wineConnectedMask = 0;
static ULONGLONG          g_lastWineProbe = 0;
static BOOL               g_wineProbePerformed = FALSE;
static volatile LONG      g_wineProbeInProgress = 0;

/* Sticky routing state and host heartbeat tracking, guarded by g_stateLock. */
static CRITICAL_SECTION   g_stateLock;
static BOOL               g_stateLockInitialized = FALSE;
static MXSlotStickyState  g_stickyState;
static MXHostHeartbeatTracker g_hostHeartbeat;

static BOOL try_map_shared_memory(BOOL writable) {
    DWORD access = GENERIC_READ | (writable ? GENERIC_WRITE : 0);
    DWORD protection = writable ? PAGE_READWRITE : PAGE_READONLY;
    DWORD mapAccess = FILE_MAP_READ | (writable ? FILE_MAP_WRITE : 0);
    HANDLE f = CreateFileA(
        MXIP_SHM_PATH,
        access,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        FILE_ATTRIBUTE_NORMAL,
        NULL
    );
    if (f == INVALID_HANDLE_VALUE) {
        return FALSE;
    }

    HANDLE m = CreateFileMappingA(f, NULL, protection, 0, sizeof(SharedMemoryBlock), NULL);
    if (m == NULL) {
        CloseHandle(f);
        return FALSE;
    }

    SharedMemoryBlock *view = (SharedMemoryBlock *)MapViewOfFile(
        m, mapAccess, 0, 0, sizeof(SharedMemoryBlock)
    );
    if (view == NULL) {
        CloseHandle(m);
        CloseHandle(f);
        return FALSE;
    }
    if (view->header.magic != MXIP_MAGIC || view->header.version != MXIP_VERSION) {
        UnmapViewOfFile(view);
        CloseHandle(m);
        CloseHandle(f);
        return FALSE;
    }

    g_file = f;
    g_mapping = m;
    g_shm = view;
    g_shmWritable = writable;
    return TRUE;
}

static void ensure_mapped(void) {
    if (g_shm != NULL) {
        return;
    }
    if (!g_lockInitialized) {
        return;
    }

    EnterCriticalSection(&g_initLock);
    if (g_shm == NULL) {
        ULONGLONG now = GetTickCount64();
        if (g_mapAttempted && (now - g_lastMapAttempt) < 500ULL) {
            LeaveCriticalSection(&g_initLock);
            return;
        }
        g_mapAttempted = TRUE;
        g_lastMapAttempt = now;

        if (!try_map_shared_memory(TRUE)) {
            g_shmWritable = FALSE;
            try_map_shared_memory(FALSE);
        }
    }
    LeaveCriticalSection(&g_initLock);
}

/* Must never be called from DllMain or while holding g_initLock (loader lock). */
static HMODULE load_fallback_module(void) {
    WCHAR path[MAX_PATH];
    DWORD length = GetModuleFileNameW(g_hInstance, path, MAX_PATH);
    if (length == 0 || length >= MAX_PATH) {
        return NULL;
    }

    int lastSeparator = -1;
    for (DWORD i = 0; i < length; ++i) {
        if (path[i] == L'\\' || path[i] == L'/') {
            lastSeparator = (int)i;
        }
    }
    if (lastSeparator < 0) {
        return NULL;
    }

    static const WCHAR fallbackName[] = L"xinput1_4_wine.dll";
    DWORD nameLength = (DWORD)(sizeof(fallbackName) / sizeof(fallbackName[0])) - 1U;
    DWORD baseLength = (DWORD)lastSeparator + 1U;
    if (baseLength + nameLength + 1U > MAX_PATH) {
        return NULL;
    }

    for (DWORD i = 0; i <= nameLength; ++i) {
        path[baseLength + i] = fallbackName[i];
    }

    DWORD attrs = GetFileAttributesW(path);
    if (attrs == INVALID_FILE_ATTRIBUTES || (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
        return NULL;
    }

    return LoadLibraryW(path);
}

static BOOL ensure_fallback_loaded(void) {
    LONG state = __atomic_load_n(&g_fallbackState, __ATOMIC_ACQUIRE);
    if (state == 2) {
        return TRUE;
    }
    if (state == 1) {
        return FALSE;
    }

    if (InterlockedCompareExchange(&g_fallbackState, 1, 0) != 0) {
        return __atomic_load_n(&g_fallbackState, __ATOMIC_ACQUIRE) == 2;
    }

    HMODULE module = load_fallback_module();
    g_fallbackModule = module;
    if (module != NULL) {
        g_fallback.getState =
            (MX_PFN_XInputGetState)(void *)GetProcAddress(module, "XInputGetState");
        g_fallback.getStateEx =
            (MX_PFN_XInputGetStateEx)(void *)GetProcAddress(module, "XInputGetStateEx");
        if (g_fallback.getStateEx == NULL) {
            g_fallback.getStateEx =
                (MX_PFN_XInputGetStateEx)(void *)GetProcAddress(module, (LPCSTR)100);
        }
        g_fallback.setState =
            (MX_PFN_XInputSetState)(void *)GetProcAddress(module, "XInputSetState");
        g_fallback.getCapabilities =
            (MX_PFN_XInputGetCapabilities)(void *)GetProcAddress(module, "XInputGetCapabilities");
        g_fallback.enable =
            (MX_PFN_XInputEnable)(void *)GetProcAddress(module, "XInputEnable");
        g_fallback.getBatteryInformation =
            (MX_PFN_XInputGetBatteryInformation)(void *)GetProcAddress(
                module, "XInputGetBatteryInformation"
            );
        g_fallback.getKeystroke =
            (MX_PFN_XInputGetKeystroke)(void *)GetProcAddress(module, "XInputGetKeystroke");
        g_fallback.getAudioDeviceIds =
            (MX_PFN_XInputGetAudioDeviceIds)(void *)GetProcAddress(
                module, "XInputGetAudioDeviceIds"
            );
        g_fallback.getDSoundAudioDeviceGuids =
            (MX_PFN_XInputGetDSoundAudioDeviceGuids)(void *)GetProcAddress(
                module, "XInputGetDSoundAudioDeviceGuids"
            );
    }

    __atomic_store_n(&g_fallbackState, 2, __ATOMIC_RELEASE);
    return TRUE;
}

static void probe_wine_slots(void) {
    if (g_shm == NULL) {
        return;
    }
    /* Load on the first mapped XInput call so Wine Native First has a real mask
       even when a game initially polls only a player currently assigned to SHM. */
    if (__atomic_load_n(&g_fallbackState, __ATOMIC_ACQUIRE) == 0) {
        ensure_fallback_loaded();
    }
    if (__atomic_load_n(&g_fallbackState, __ATOMIC_ACQUIRE) != 2 || g_fallback.getState == NULL) {
        return;
    }

    ULONGLONG now = GetTickCount64();
    if (g_wineProbePerformed && (now - g_lastWineProbe) < 250ULL) {
        return;
    }
    if (InterlockedCompareExchange(&g_wineProbeInProgress, 1, 0) != 0) {
        return;
    }

    uint32_t mask = 0;
    for (DWORD w = 0; w < MXIP_MAX_SLOTS; ++w) {
        MX_XINPUT_STATE state;
        if (g_fallback.getState(w, &state) == ERROR_SUCCESS) {
            mask |= (1U << w);
        }
    }

    g_lastWineProbe = now;
    g_wineProbePerformed = TRUE;
    __atomic_store_n(&g_wineConnectedMask, mask, __ATOMIC_RELEASE);
    if (g_shmWritable) {
        __atomic_store_n(&g_shm->slots[0].wineFeedback, mask & 0x0FU, __ATOMIC_RELEASE);
        __atomic_add_fetch(&g_shm->slots[1].wineFeedback, 1U, __ATOMIC_ACQ_REL);
    }
    __atomic_store_n(&g_wineProbeInProgress, 0, __ATOMIC_RELEASE);
}

static BOOL host_heartbeat_alive_locked(void) {
    uint32_t heartbeat = __atomic_load_n(
        &g_shm->slots[2].wineFeedback, __ATOMIC_ACQUIRE
    );
    return is_host_heartbeat_alive(&g_hostHeartbeat, heartbeat, GetTickCount64()) ? TRUE : FALSE;
}

static BOOL host_heartbeat_alive(void) {
    if (g_shm == NULL) {
        return TRUE;
    }
    if (!g_stateLockInitialized) {
        return TRUE;
    }
    EnterCriticalSection(&g_stateLock);
    BOOL alive = host_heartbeat_alive_locked();
    LeaveCriticalSection(&g_stateLock);
    return alive;
}

static MXSlotRoute resolve_slot(DWORD dwUserIndex) {
    if (g_shm == NULL || !g_stateLockInitialized) {
        return resolve_slot_route(dwUserIndex, NULL, 0);
    }

    probe_wine_slots();

    uint32_t connected[MXIP_MAX_SLOTS];
    uint32_t routeSpecs[MXIP_MAX_SLOTS];
    MXSlotRoute route;

    EnterCriticalSection(&g_stateLock);
    BOOL alive = host_heartbeat_alive_locked();
    for (DWORD i = 0; i < MXIP_MAX_SLOTS; ++i) {
        connected[i] = alive
            ? __atomic_load_n(&g_shm->slots[i].connected, __ATOMIC_ACQUIRE)
            : 0;
        routeSpecs[i] = __atomic_load_n(&g_shm->slots[i].routeSpec, __ATOMIC_ACQUIRE);
    }
    uint32_t flags = __atomic_load_n(&g_shm->header.flags, __ATOMIC_ACQUIRE);
    uint32_t wineMask = __atomic_load_n(&g_wineConnectedMask, __ATOMIC_ACQUIRE);
    uint32_t resetEpoch = __atomic_load_n(
        &g_shm->slots[3].wineFeedback, __ATOMIC_ACQUIRE
    );
    route = resolve_slot_route_sticky(
        &g_stickyState,
        dwUserIndex,
        connected,
        routeSpecs,
        MXIP_MAX_SLOTS,
        flags,
        wineMask,
        resetEpoch
    );
    LeaveCriticalSection(&g_stateLock);
    return route;
}

static BOOL shm_slot_is_connected(DWORD slotIndex) {
    if (g_shm == NULL || slotIndex >= MXIP_MAX_SLOTS) {
        return FALSE;
    }
    if (!host_heartbeat_alive()) {
        return FALSE;
    }
    return __atomic_load_n(&g_shm->slots[slotIndex].connected, __ATOMIC_ACQUIRE) != 0;
}

static DWORD read_shm_slot(DWORD slotIndex, MX_XINPUT_STATE *pState, BOOL includeGuide) {
    if (pState == NULL) {
        return ERROR_BAD_ARGUMENTS;
    }
    if (slotIndex >= MXIP_MAX_SLOTS) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (g_shm == NULL) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (!host_heartbeat_alive()) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }

    SharedSlot *slot = &g_shm->slots[slotIndex];
    for (int attempt = 0; attempt < 64; ++attempt) {
        uint32_t seq1 = __atomic_load_n((volatile uint32_t *)&slot->sequence, __ATOMIC_ACQUIRE);
        if ((seq1 & 1U) != 0) {
            YieldProcessor();
            continue;
        }

        uint32_t connected = slot->connected;
        uint32_t packetNumber = slot->packetNumber;
        uint16_t buttons = slot->buttons;
        uint8_t  lt = slot->leftTrigger;
        uint8_t  rt = slot->rightTrigger;
        int16_t  lx = slot->leftStickX;
        int16_t  ly = slot->leftStickY;
        int16_t  rx = slot->rightStickX;
        int16_t  ry = slot->rightStickY;

        __atomic_thread_fence(__ATOMIC_ACQUIRE);
        uint32_t seq2 = __atomic_load_n((volatile uint32_t *)&slot->sequence, __ATOMIC_ACQUIRE);
        if (seq1 == seq2) {
            if (!connected) {
                return ERROR_DEVICE_NOT_CONNECTED;
            }
            pState->dwPacketNumber = packetNumber;
            pState->Gamepad.wButtons = includeGuide ? buttons : (WORD)(buttons & ~(WORD)0x0400U);
            pState->Gamepad.bLeftTrigger = lt;
            pState->Gamepad.bRightTrigger = rt;
            pState->Gamepad.sThumbLX = lx;
            pState->Gamepad.sThumbLY = ly;
            pState->Gamepad.sThumbRX = rx;
            pState->Gamepad.sThumbRY = ry;
            return ERROR_SUCCESS;
        }
        YieldProcessor();
    }

    return ERROR_DEVICE_NOT_CONNECTED;
}

DWORD WINAPI XInputGetState(DWORD dwUserIndex, MX_XINPUT_STATE *pState) {
    if (dwUserIndex >= MXIP_MAX_SLOTS) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (pState == NULL) {
        return ERROR_BAD_ARGUMENTS;
    }

    ensure_mapped();
    MXSlotRoute route = resolve_slot(dwUserIndex);
    if (route.target == MXIP_TARGET_NONE) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (route.target == MXIP_TARGET_SHM) {
        return read_shm_slot(route.index, pState, FALSE);
    }

    if (ensure_fallback_loaded() && g_fallback.getState != NULL) {
        return g_fallback.getState(route.index, pState);
    }
    return ERROR_DEVICE_NOT_CONNECTED;
}

/* Undocumented ordinal 100: includes Guide (HOME) button bit 0x0400 */
DWORD WINAPI XInputGetStateEx(DWORD dwUserIndex, MX_XINPUT_STATE *pState) {
    if (dwUserIndex >= MXIP_MAX_SLOTS) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (pState == NULL) {
        return ERROR_BAD_ARGUMENTS;
    }

    ensure_mapped();
    MXSlotRoute route = resolve_slot(dwUserIndex);
    if (route.target == MXIP_TARGET_NONE) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (route.target == MXIP_TARGET_SHM) {
        return read_shm_slot(route.index, pState, TRUE);
    }

    if (ensure_fallback_loaded()) {
        if (g_fallback.getStateEx != NULL) {
            return g_fallback.getStateEx(route.index, pState);
        }
        if (g_fallback.getState != NULL) {
            return g_fallback.getState(route.index, pState);
        }
    }
    return ERROR_DEVICE_NOT_CONNECTED;
}

DWORD WINAPI XInputSetState(DWORD dwUserIndex, MX_XINPUT_VIBRATION *pVibration) {
    if (dwUserIndex >= MXIP_MAX_SLOTS) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }

    ensure_mapped();
    MXSlotRoute route = resolve_slot(dwUserIndex);
    if (route.target == MXIP_TARGET_NONE) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (route.target == MXIP_TARGET_SHM) {
        return shm_slot_is_connected(route.index) ? ERROR_SUCCESS : ERROR_DEVICE_NOT_CONNECTED;
    }

    if (ensure_fallback_loaded() && g_fallback.setState != NULL) {
        return g_fallback.setState(route.index, pVibration);
    }
    return ERROR_DEVICE_NOT_CONNECTED;
}

DWORD WINAPI XInputGetCapabilities(DWORD dwUserIndex, DWORD dwFlags, MX_XINPUT_CAPABILITIES *pCapabilities) {
    if (dwUserIndex >= MXIP_MAX_SLOTS) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (pCapabilities == NULL) {
        return ERROR_BAD_ARGUMENTS;
    }

    ensure_mapped();
    MXSlotRoute route = resolve_slot(dwUserIndex);
    if (route.target == MXIP_TARGET_NONE) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (route.target == MXIP_TARGET_WINE) {
        if (ensure_fallback_loaded() && g_fallback.getCapabilities != NULL) {
            return g_fallback.getCapabilities(route.index, dwFlags, pCapabilities);
        }
        return ERROR_DEVICE_NOT_CONNECTED;
    }

    if (!shm_slot_is_connected(route.index)) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    memset(pCapabilities, 0, sizeof(*pCapabilities));
    pCapabilities->Type = 0x01;    /* XINPUT_DEVTYPE_GAMEPAD */
    pCapabilities->SubType = 0x01; /* XINPUT_DEVSUBTYPE_GAMEPAD */
    pCapabilities->Flags = 0x00;
    pCapabilities->Gamepad.wButtons = 0xF3FF;
    pCapabilities->Gamepad.bLeftTrigger = 0xFF;
    pCapabilities->Gamepad.bRightTrigger = 0xFF;
    pCapabilities->Gamepad.sThumbLX = (SHORT)0x7FFF;
    pCapabilities->Gamepad.sThumbLY = (SHORT)0x7FFF;
    pCapabilities->Gamepad.sThumbRX = (SHORT)0x7FFF;
    pCapabilities->Gamepad.sThumbRY = (SHORT)0x7FFF;
    return ERROR_SUCCESS;
}

void WINAPI XInputEnable(BOOL enable) {
    if (__atomic_load_n(&g_fallbackState, __ATOMIC_ACQUIRE) == 2 && g_fallback.enable != NULL) {
        g_fallback.enable(enable);
    }
}

DWORD WINAPI XInputGetBatteryInformation(
    DWORD dwUserIndex,
    BYTE devType,
    MX_XINPUT_BATTERY_INFORMATION *pBatteryInformation
) {
    if (dwUserIndex >= MXIP_MAX_SLOTS) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (pBatteryInformation == NULL) {
        return ERROR_BAD_ARGUMENTS;
    }

    ensure_mapped();
    MXSlotRoute route = resolve_slot(dwUserIndex);
    if (route.target == MXIP_TARGET_NONE) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (route.target == MXIP_TARGET_WINE) {
        if (ensure_fallback_loaded() && g_fallback.getBatteryInformation != NULL) {
            return g_fallback.getBatteryInformation(route.index, devType, pBatteryInformation);
        }
        return ERROR_DEVICE_NOT_CONNECTED;
    }

    if (!shm_slot_is_connected(route.index)) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    pBatteryInformation->BatteryType = 0x01;  /* BATTERY_TYPE_WIRED */
    pBatteryInformation->BatteryLevel = 0x03; /* BATTERY_LEVEL_FULL */
    return ERROR_SUCCESS;
}

DWORD WINAPI XInputGetKeystroke(DWORD dwUserIndex, DWORD dwReserved, MX_XINPUT_KEYSTROKE *pKeystroke) {
    if (dwUserIndex >= MXIP_MAX_SLOTS) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (pKeystroke == NULL) {
        return ERROR_BAD_ARGUMENTS;
    }

    ensure_mapped();
    MXSlotRoute route = resolve_slot(dwUserIndex);
    if (route.target == MXIP_TARGET_NONE) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (route.target == MXIP_TARGET_WINE) {
        if (ensure_fallback_loaded() && g_fallback.getKeystroke != NULL) {
            return g_fallback.getKeystroke(route.index, dwReserved, pKeystroke);
        }
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    return shm_slot_is_connected(route.index) ? ERROR_EMPTY : ERROR_DEVICE_NOT_CONNECTED;
}

DWORD WINAPI XInputGetAudioDeviceIds(
    DWORD dwUserIndex,
    LPWSTR pRenderDeviceId,
    UINT *pRenderCount,
    LPWSTR pCaptureDeviceId,
    UINT *pCaptureCount
) {
    if (dwUserIndex >= MXIP_MAX_SLOTS) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }

    ensure_mapped();
    MXSlotRoute route = resolve_slot(dwUserIndex);
    if (route.target == MXIP_TARGET_NONE) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (route.target == MXIP_TARGET_WINE) {
        /*
         * Wine's builtin XInputGetAudioDeviceIds is an unimplemented stub that raises
         * EXCEPTION_WINE_STUB and aborts the process. Probe connection via getState
         * instead of forwarding into the stub.
         */
        if (!ensure_fallback_loaded() || g_fallback.getState == NULL) {
            return ERROR_DEVICE_NOT_CONNECTED;
        }
        MX_XINPUT_STATE probe;
        if (g_fallback.getState(route.index, &probe) != ERROR_SUCCESS) {
            return ERROR_DEVICE_NOT_CONNECTED;
        }
    }

    if (route.target == MXIP_TARGET_SHM && !shm_slot_is_connected(route.index)) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (pRenderDeviceId && pRenderCount && *pRenderCount > 0) {
        pRenderDeviceId[0] = L'\0';
    }
    if (pCaptureDeviceId && pCaptureCount && *pCaptureCount > 0) {
        pCaptureDeviceId[0] = L'\0';
    }
    if (pRenderCount) *pRenderCount = 0;
    if (pCaptureCount) *pCaptureCount = 0;
    return ERROR_SUCCESS;
}

DWORD WINAPI XInputGetDSoundAudioDeviceGuids(
    DWORD dwUserIndex,
    GUID *pDSoundRenderGuid,
    GUID *pDSoundCaptureGuid
) {
    if (dwUserIndex >= MXIP_MAX_SLOTS) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }

    ensure_mapped();
    MXSlotRoute route = resolve_slot(dwUserIndex);
    if (route.target == MXIP_TARGET_NONE) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (route.target == MXIP_TARGET_WINE) {
        if (ensure_fallback_loaded() && g_fallback.getDSoundAudioDeviceGuids != NULL) {
            return g_fallback.getDSoundAudioDeviceGuids(
                route.index, pDSoundRenderGuid, pDSoundCaptureGuid
            );
        }
        return ERROR_DEVICE_NOT_CONNECTED;
    }

    if (!shm_slot_is_connected(route.index)) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (pDSoundRenderGuid) memset(pDSoundRenderGuid, 0, sizeof(GUID));
    if (pDSoundCaptureGuid) memset(pDSoundCaptureGuid, 0, sizeof(GUID));
    return ERROR_SUCCESS;
}

BOOL WINAPI DllMain(HINSTANCE hinstDLL, DWORD fdwReason, LPVOID lpvReserved) {
    (void)lpvReserved;
    if (fdwReason == DLL_PROCESS_ATTACH) {
        g_hInstance = hinstDLL;
        DisableThreadLibraryCalls(hinstDLL);
        InitializeCriticalSection(&g_initLock);
        g_lockInitialized = TRUE;
        InitializeCriticalSection(&g_stateLock);
        g_stateLockInitialized = TRUE;
        memset(&g_stickyState, 0, sizeof(g_stickyState));
        memset(&g_hostHeartbeat, 0, sizeof(g_hostHeartbeat));
    } else if (fdwReason == DLL_PROCESS_DETACH) {
        /* Do not call FreeLibrary here: DllMain runs under the loader lock. */
        g_fallbackModule = NULL;
        memset(&g_fallback, 0, sizeof(g_fallback));
        __atomic_store_n(&g_fallbackState, 0, __ATOMIC_RELEASE);
        __atomic_store_n(&g_wineConnectedMask, 0, __ATOMIC_RELEASE);
        g_wineProbePerformed = FALSE;
        g_lastWineProbe = 0;
        g_shmWritable = FALSE;
        if (g_shm != NULL) {
            UnmapViewOfFile(g_shm);
            g_shm = NULL;
        }
        if (g_mapping != NULL) {
            CloseHandle(g_mapping);
            g_mapping = NULL;
        }
        if (g_file != INVALID_HANDLE_VALUE) {
            CloseHandle(g_file);
            g_file = INVALID_HANDLE_VALUE;
        }
        if (g_stateLockInitialized) {
            DeleteCriticalSection(&g_stateLock);
            g_stateLockInitialized = FALSE;
        }
        memset(&g_stickyState, 0, sizeof(g_stickyState));
        memset(&g_hostHeartbeat, 0, sizeof(g_hostHeartbeat));
        if (g_lockInitialized) {
            DeleteCriticalSection(&g_initLock);
            g_lockInitialized = FALSE;
        }
    }
    return TRUE;
}

#endif /* MXIP_HOST_TEST */

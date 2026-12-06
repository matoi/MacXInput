/*
 * MacXInput CrossOver / Wine XInput Bridge DLL (xinput1_4.dll / xinput1_3.dll / xinput9_1_0.dll)
 *
 * Reads controller state directly from the macOS host shared memory file
 * mapped at Z:\tmp\macxinput.shm using a lock-free seqlock.
 * Zero syscalls on the per-frame XInputGetState hot path.
 */

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdint.h>
#include <string.h>

#define MXIP_MAGIC     0x5049584DU /* "MXIP" */
#define MXIP_VERSION   1U
#define MXIP_MAX_SLOTS 4U
#define MXIP_SHM_PATH  "Z:\\tmp\\macxinput.shm"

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
    uint32_t reserved;
} SharedHeader;

typedef struct {
    volatile LONG sequence;
    uint32_t connected;
    uint32_t packetNumber;
    uint16_t buttons;
    uint8_t  leftTrigger;
    uint8_t  rightTrigger;
    int16_t  leftStickX;
    int16_t  leftStickY;
    int16_t  rightStickX;
    int16_t  rightStickY;
    uint32_t reserved0;
    uint32_t reserved1;
} SharedSlot;

typedef struct {
    SharedHeader header;
    SharedSlot   slots[MXIP_MAX_SLOTS];
} SharedMemoryBlock;
#pragma pack(pop)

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

static HANDLE             g_file = INVALID_HANDLE_VALUE;
static HANDLE             g_mapping = NULL;
static SharedMemoryBlock *g_shm = NULL;
static CRITICAL_SECTION   g_initLock;
static BOOL               g_lockInitialized = FALSE;

static void ensure_mapped(void) {
    if (g_shm != NULL) {
        return;
    }
    if (!g_lockInitialized) {
        return;
    }

    EnterCriticalSection(&g_initLock);
    if (g_shm == NULL) {
        HANDLE f = CreateFileA(
            MXIP_SHM_PATH,
            GENERIC_READ,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            NULL,
            OPEN_EXISTING,
            FILE_ATTRIBUTE_NORMAL,
            NULL
        );
        if (f != INVALID_HANDLE_VALUE) {
            HANDLE m = CreateFileMappingA(f, NULL, PAGE_READONLY, 0, sizeof(SharedMemoryBlock), NULL);
            if (m != NULL) {
                SharedMemoryBlock *view = (SharedMemoryBlock *)MapViewOfFile(
                    m, FILE_MAP_READ, 0, 0, sizeof(SharedMemoryBlock)
                );
                if (view != NULL) {
                    if (view->header.magic == MXIP_MAGIC && view->header.version == MXIP_VERSION) {
                        g_file = f;
                        g_mapping = m;
                        g_shm = view;
                    } else {
                        UnmapViewOfFile(view);
                        CloseHandle(m);
                        CloseHandle(f);
                    }
                } else {
                    CloseHandle(m);
                    CloseHandle(f);
                }
            } else {
                CloseHandle(f);
            }
        }
    }
    LeaveCriticalSection(&g_initLock);
}

static DWORD read_slot(DWORD dwUserIndex, MX_XINPUT_STATE *pState, BOOL includeGuide) {
    if (pState == NULL) {
        return ERROR_BAD_ARGUMENTS;
    }
    if (dwUserIndex >= MXIP_MAX_SLOTS) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }

    ensure_mapped();
    if (g_shm == NULL) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }

    SharedSlot *slot = &g_shm->slots[dwUserIndex];
    for (int attempt = 0; attempt < 8; ++attempt) {
        uint32_t seq1 = __atomic_load_n((volatile uint32_t *)&slot->sequence, __ATOMIC_ACQUIRE);
        if ((seq1 & 1U) != 0) {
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
    }

    return ERROR_DEVICE_NOT_CONNECTED;
}

DWORD WINAPI XInputGetState(DWORD dwUserIndex, MX_XINPUT_STATE *pState) {
    return read_slot(dwUserIndex, pState, FALSE);
}

/* Undocumented ordinal 100: includes Guide (HOME) button bit 0x0400 */
DWORD WINAPI XInputGetStateEx(DWORD dwUserIndex, MX_XINPUT_STATE *pState) {
    return read_slot(dwUserIndex, pState, TRUE);
}

DWORD WINAPI XInputSetState(DWORD dwUserIndex, MX_XINPUT_VIBRATION *pVibration) {
    (void)pVibration;
    if (dwUserIndex >= MXIP_MAX_SLOTS) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    ensure_mapped();
    if (g_shm == NULL || !g_shm->slots[dwUserIndex].connected) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    return ERROR_SUCCESS;
}

DWORD WINAPI XInputGetCapabilities(DWORD dwUserIndex, DWORD dwFlags, MX_XINPUT_CAPABILITIES *pCapabilities) {
    (void)dwFlags;
    if (pCapabilities == NULL) {
        return ERROR_BAD_ARGUMENTS;
    }
    if (dwUserIndex >= MXIP_MAX_SLOTS) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    ensure_mapped();
    if (g_shm == NULL || !g_shm->slots[dwUserIndex].connected) {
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
    (void)enable;
}

DWORD WINAPI XInputGetBatteryInformation(
    DWORD dwUserIndex,
    BYTE devType,
    MX_XINPUT_BATTERY_INFORMATION *pBatteryInformation
) {
    (void)devType;
    if (pBatteryInformation == NULL) {
        return ERROR_BAD_ARGUMENTS;
    }
    if (dwUserIndex >= MXIP_MAX_SLOTS) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    ensure_mapped();
    if (g_shm == NULL || !g_shm->slots[dwUserIndex].connected) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    pBatteryInformation->BatteryType = 0x01;  /* BATTERY_TYPE_WIRED */
    pBatteryInformation->BatteryLevel = 0x03; /* BATTERY_LEVEL_FULL */
    return ERROR_SUCCESS;
}

DWORD WINAPI XInputGetKeystroke(DWORD dwUserIndex, DWORD dwReserved, MX_XINPUT_KEYSTROKE *pKeystroke) {
    (void)dwReserved;
    (void)pKeystroke;
    if (dwUserIndex >= MXIP_MAX_SLOTS) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    ensure_mapped();
    if (g_shm == NULL || !g_shm->slots[dwUserIndex].connected) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    return ERROR_EMPTY;
}

DWORD WINAPI XInputGetAudioDeviceIds(
    DWORD dwUserIndex,
    LPWSTR pRenderDeviceId,
    UINT *pRenderCount,
    LPWSTR pCaptureDeviceId,
    UINT *pCaptureCount
) {
    (void)pRenderDeviceId;
    (void)pCaptureDeviceId;
    if (dwUserIndex >= MXIP_MAX_SLOTS) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    ensure_mapped();
    if (g_shm == NULL || !g_shm->slots[dwUserIndex].connected) {
        return ERROR_DEVICE_NOT_CONNECTED;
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
    if (g_shm == NULL || !g_shm->slots[dwUserIndex].connected) {
        return ERROR_DEVICE_NOT_CONNECTED;
    }
    if (pDSoundRenderGuid) memset(pDSoundRenderGuid, 0, sizeof(GUID));
    if (pDSoundCaptureGuid) memset(pDSoundCaptureGuid, 0, sizeof(GUID));
    return ERROR_SUCCESS;
}

BOOL WINAPI DllMain(HINSTANCE hinstDLL, DWORD fdwReason, LPVOID lpvReserved) {
    (void)hinstDLL;
    (void)lpvReserved;
    if (fdwReason == DLL_PROCESS_ATTACH) {
        DisableThreadLibraryCalls(hinstDLL);
        InitializeCriticalSection(&g_initLock);
        g_lockInitialized = TRUE;
    } else if (fdwReason == DLL_PROCESS_DETACH) {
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
        if (g_lockInitialized) {
            DeleteCriticalSection(&g_initLock);
            g_lockInitialized = FALSE;
        }
    }
    return TRUE;
}

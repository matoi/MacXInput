/*
 * Host-side tests for the MacXInput Windows bridge pure routing logic.
 *
 * Compiles the bridge translation unit with MXIP_HOST_TEST defined so the Win32
 * layer is excluded, then exercises:
 *   - resolve_slot_route_sticky (sticky + dynamic player slot latching)
 *   - resolve_slot_route_ex / resolve_slot_route (legacy dynamic routing)
 *   - is_host_heartbeat_alive (host crash detection boundaries)
 *
 * Build (from the repository root):
 *   cc -Wall -Wextra -Werror -I. Tests/WindowsBridgeTests/test_xinput_bridge.c \
 *     -o /tmp/test_xinput_bridge_wt && /tmp/test_xinput_bridge_wt
 */

#define MXIP_HOST_TEST
#include "../../WindowsBridge/xinput_bridge.c"

#include <stdio.h>

#define SPEC_AUTO 0U
#define SPEC_NONE MXIP_ROUTE_NONE
#define SPEC_SHM(s) (MXIP_ROUTE_SHM | ((uint32_t)(s) << 8))
#define SPEC_WINE(w) (MXIP_ROUTE_WINE | ((uint32_t)(w) << 8))

static int g_failures = 0;

#define CHECK(cond) do {                                                      \
    if (!(cond)) {                                                            \
        printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);                 \
        g_failures++;                                                         \
    }                                                                         \
} while (0)

static int route_is(const MXSlotRoute *route, int target, DWORD index) {
    return route->target == target && route->index == index;
}

/* Sticky (default): 2x SHM on MacXInput. Unplug SHM0 -> P1 keeps its reserved
 * SHM0 (disconnected) and P2 keeps SHM1; replugging SHM0 returns it to P1. */
static void test_sticky_shm_replug(void) {
    MXSlotStickyState state;
    memset(&state, 0, sizeof(state));
    uint32_t connected[MXIP_MAX_SLOTS] = {1, 1, 0, 0};
    uint32_t specs[MXIP_MAX_SLOTS] = {SPEC_AUTO, SPEC_AUTO, SPEC_AUTO, SPEC_AUTO};
    const uint32_t epoch = 1U;

    MXSlotRoute p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, 0, epoch);
    MXSlotRoute p2 = resolve_slot_route_sticky(&state, 1, connected, specs, 4, 0, 0, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_SHM, 0));
    CHECK(route_is(&p2, MXIP_TARGET_SHM, 1));

    connected[0] = 0;
    p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, 0, epoch);
    p2 = resolve_slot_route_sticky(&state, 1, connected, specs, 4, 0, 0, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_SHM, 0));
    CHECK(route_is(&p2, MXIP_TARGET_SHM, 1));

    connected[0] = 1;
    p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, 0, epoch);
    p2 = resolve_slot_route_sticky(&state, 1, connected, specs, 4, 0, 0, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_SHM, 0));
    CHECK(route_is(&p2, MXIP_TARGET_SHM, 1));
}

/* Sticky (MacXInput priority): SHM0 + WINE0. Unplug SHM0 -> P1 stays SHM0 and
 * P2 stays WINE0; WINE0 never warps into the reserved P1. */
static void test_sticky_shm_wine_no_warp(void) {
    MXSlotStickyState state;
    memset(&state, 0, sizeof(state));
    uint32_t connected[MXIP_MAX_SLOTS] = {1, 0, 0, 0};
    uint32_t specs[MXIP_MAX_SLOTS] = {SPEC_AUTO, SPEC_AUTO, SPEC_AUTO, SPEC_AUTO};
    const uint32_t wineMask = 0x1U;
    const uint32_t epoch = 1U;

    MXSlotRoute p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, wineMask, epoch);
    MXSlotRoute p2 = resolve_slot_route_sticky(&state, 1, connected, specs, 4, 0, wineMask, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_SHM, 0));
    CHECK(route_is(&p2, MXIP_TARGET_WINE, 0));

    connected[0] = 0;
    p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, wineMask, epoch);
    p2 = resolve_slot_route_sticky(&state, 1, connected, specs, 4, 0, wineMask, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_SHM, 0));
    CHECK(route_is(&p2, MXIP_TARGET_WINE, 0));
}

/* Sticky (MacXInput priority): WINE0 already active, then SHM0 newly connects ->
 * P1 stays WINE0 and SHM0 lands on P2. */
static void test_sticky_wine_first_then_shm(void) {
    MXSlotStickyState state;
    memset(&state, 0, sizeof(state));
    uint32_t connected[MXIP_MAX_SLOTS] = {0, 0, 0, 0};
    uint32_t specs[MXIP_MAX_SLOTS] = {SPEC_AUTO, SPEC_AUTO, SPEC_AUTO, SPEC_AUTO};
    const uint32_t wineMask = 0x1U;
    const uint32_t epoch = 1U;

    MXSlotRoute p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, wineMask, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_WINE, 0));

    connected[0] = 1;
    p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, wineMask, epoch);
    MXSlotRoute p2 = resolve_slot_route_sticky(&state, 1, connected, specs, 4, 0, wineMask, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_WINE, 0));
    CHECK(route_is(&p2, MXIP_TARGET_SHM, 0));
}

/* Sticky (Wine priority): SHM0 already active, then WINE0 newly connects ->
 * P1 stays SHM0 and WINE0 lands on P2. */
static void test_sticky_wine_priority_new_wine(void) {
    MXSlotStickyState state;
    memset(&state, 0, sizeof(state));
    uint32_t connected[MXIP_MAX_SLOTS] = {1, 0, 0, 0};
    uint32_t specs[MXIP_MAX_SLOTS] = {SPEC_AUTO, SPEC_AUTO, SPEC_AUTO, SPEC_AUTO};
    const uint32_t flags = MXIP_FLAG_WINE_PRIORITY;
    const uint32_t epoch = 1U;

    MXSlotRoute p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, flags, 0, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_SHM, 0));

    MXSlotRoute p2 = resolve_slot_route_sticky(
        &state, 1, connected, specs, 4, flags, 0x1U, epoch
    );
    p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, flags, 0x1U, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_SHM, 0));
    CHECK(route_is(&p2, MXIP_TARGET_WINE, 0));
}

/* Sticky: SHM0 unplugged, then a *different* controller connects on SHM1 ->
 * P1 stays reserved for SHM0 while SHM1 lands on P2. Replugging SHM0 restores
 * P1=SHM0 and P2=SHM1. */
static void test_sticky_replug_different_controller(void) {
    MXSlotStickyState state;
    memset(&state, 0, sizeof(state));
    uint32_t connected[MXIP_MAX_SLOTS] = {1, 0, 0, 0};
    uint32_t specs[MXIP_MAX_SLOTS] = {SPEC_AUTO, SPEC_AUTO, SPEC_AUTO, SPEC_AUTO};
    const uint32_t epoch = 1U;

    MXSlotRoute p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, 0, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_SHM, 0));

    connected[0] = 0;
    connected[1] = 1;
    p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, 0, epoch);
    MXSlotRoute p2 = resolve_slot_route_sticky(&state, 1, connected, specs, 4, 0, 0, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_SHM, 0));
    CHECK(route_is(&p2, MXIP_TARGET_SHM, 1));

    connected[0] = 1;
    p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, 0, epoch);
    p2 = resolve_slot_route_sticky(&state, 1, connected, specs, 4, 0, 0, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_SHM, 0));
    CHECK(route_is(&p2, MXIP_TARGET_SHM, 1));
}

/* Sticky: bumping the host reset epoch clears the latch, so with only SHM1
 * connected after a reset SHM1 cleanly reassigns to P1 (no same-index affinity). */
static void test_sticky_reset_epoch_reassigns_to_p1(void) {
    MXSlotStickyState state;
    memset(&state, 0, sizeof(state));
    uint32_t connected[MXIP_MAX_SLOTS] = {1, 0, 0, 0};
    uint32_t specs[MXIP_MAX_SLOTS] = {SPEC_AUTO, SPEC_AUTO, SPEC_AUTO, SPEC_AUTO};
    uint32_t epoch = 1U;

    MXSlotRoute p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, 0, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_SHM, 0));

    connected[0] = 0;
    connected[1] = 1;
    epoch++;
    p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, 0, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_SHM, 1));
}

/* Sticky: re-routing P1 from an explicit SHM0 to NONE on unplug keeps P2 (Auto)
 * latched to WINE0, and moving another player's explicit route onto a latched
 * source clears the conflicting stale latch. */
static void test_sticky_explicit_route_and_latch_conflicts(void) {
    MXSlotStickyState state;
    memset(&state, 0, sizeof(state));
    uint32_t connected[MXIP_MAX_SLOTS] = {1, 0, 0, 0};
    uint32_t wineMask = 0x1U;
    uint32_t specs[MXIP_MAX_SLOTS] = {SPEC_SHM(0), SPEC_AUTO, SPEC_AUTO, SPEC_AUTO};
    const uint32_t epoch = 1U;

    /* P1 explicit SHM0; P2 auto-fills WINE0. */
    MXSlotRoute p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, wineMask, epoch);
    MXSlotRoute p2 = resolve_slot_route_sticky(&state, 1, connected, specs, 4, 0, wineMask, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_SHM, 0));
    CHECK(route_is(&p2, MXIP_TARGET_WINE, 0));

    /* Unplug SHM0 and disable P1: P2 stays on WINE0 (no warp into P1). */
    connected[0] = 0;
    specs[0] = SPEC_NONE;
    p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, wineMask, epoch);
    p2 = resolve_slot_route_sticky(&state, 1, connected, specs, 4, 0, wineMask, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_NONE, 0));
    CHECK(route_is(&p2, MXIP_TARGET_WINE, 0));

    /* Changing an explicit route onto a latched source clears that stale latch. */
    MXSlotStickyState conflictState;
    memset(&conflictState, 0, sizeof(conflictState));
    uint32_t conflictConnected[MXIP_MAX_SLOTS] = {1, 0, 0, 0};
    uint32_t conflictSpecs[MXIP_MAX_SLOTS] = {SPEC_AUTO, SPEC_AUTO, SPEC_AUTO, SPEC_AUTO};

    MXSlotRoute q = resolve_slot_route_sticky(
        &conflictState, 0, conflictConnected, conflictSpecs, 4, 0, 0, epoch
    );
    CHECK(route_is(&q, MXIP_TARGET_SHM, 0));

    conflictSpecs[1] = SPEC_SHM(0);
    q = resolve_slot_route_sticky(&conflictState, 0, conflictConnected, conflictSpecs, 4, 0, 0, epoch);
    MXSlotRoute p2Explicit = resolve_slot_route_sticky(
        &conflictState, 1, conflictConnected, conflictSpecs, 4, 0, 0, epoch
    );
    CHECK(route_is(&p2Explicit, MXIP_TARGET_SHM, 0));
    CHECK(route_is(&q, MXIP_TARGET_NONE, 0));
}

/* Sticky: an empty startup (0 controllers) leaves every slot unlatched, so the
 * first controller to connect lands on P1. Empty WINE slots must never latch. */
static void test_sticky_empty_startup_then_connect(void) {
    MXSlotStickyState state;
    memset(&state, 0, sizeof(state));
    uint32_t connected[MXIP_MAX_SLOTS] = {0, 0, 0, 0};
    uint32_t specs[MXIP_MAX_SLOTS] = {SPEC_AUTO, SPEC_AUTO, SPEC_AUTO, SPEC_AUTO};
    const uint32_t epoch = 1U;

    for (DWORD p = 0; p < MXIP_MAX_SLOTS; ++p) {
        MXSlotRoute route = resolve_slot_route_sticky(
            &state, p, connected, specs, 4, 0, 0, epoch
        );
        CHECK(route_is(&route, MXIP_TARGET_NONE, p));
        CHECK(state.latched[p] == 0);
    }

    connected[0] = 1;
    MXSlotRoute p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, 0, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_SHM, 0));
}

/* Sticky preserves latched WINE slots too: a Wine controller that disconnects
 * keeps its player slot reserved instead of being overwritten. */
static void test_sticky_preserves_disconnected_wine_latch(void) {
    MXSlotStickyState state;
    memset(&state, 0, sizeof(state));
    uint32_t connected[MXIP_MAX_SLOTS] = {0, 0, 0, 0};
    uint32_t specs[MXIP_MAX_SLOTS] = {SPEC_AUTO, SPEC_AUTO, SPEC_AUTO, SPEC_AUTO};
    const uint32_t epoch = 1U;

    MXSlotRoute p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, 0x1U, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_WINE, 0));

    /* WINE0 disconnects (mask clears): its latch keeps P1 reserved. */
    MXSlotRoute still = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, 0, epoch);
    CHECK(route_is(&still, MXIP_TARGET_WINE, 0));

    /* A newly connected SHM0 lands on P2, not on the reserved P1. */
    connected[0] = 1;
    MXSlotRoute p2 = resolve_slot_route_sticky(&state, 1, connected, specs, 4, 0, 0, epoch);
    still = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, 0, epoch);
    CHECK(route_is(&still, MXIP_TARGET_WINE, 0));
    CHECK(route_is(&p2, MXIP_TARGET_SHM, 0));
}

/* Dynamic mode (MXIP_FLAG_AUTO_REASSIGN): preserves the legacy promotion where
 * WINE0 moves into P1 after SHM0 unplugs. */
static void test_dynamic_mode_promotes_wine_to_p1(void) {
    MXSlotStickyState state;
    memset(&state, 0, sizeof(state));
    uint32_t connected[MXIP_MAX_SLOTS] = {1, 0, 0, 0};
    uint32_t specs[MXIP_MAX_SLOTS] = {SPEC_AUTO, SPEC_AUTO, SPEC_AUTO, SPEC_AUTO};
    const uint32_t flags = MXIP_FLAG_AUTO_REASSIGN;
    const uint32_t wineMask = 0x1U;

    MXSlotRoute p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, flags, wineMask, 0);
    MXSlotRoute p2 = resolve_slot_route_sticky(&state, 1, connected, specs, 4, flags, wineMask, 0);
    CHECK(route_is(&p1, MXIP_TARGET_SHM, 0));
    CHECK(route_is(&p2, MXIP_TARGET_WINE, 0));

    connected[0] = 0;
    p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, flags, wineMask, 0);
    CHECK(route_is(&p1, MXIP_TARGET_WINE, 0));
}

/* Transitioning from AUTO_REASSIGN ON to OFF resets the latch, so the routing is
 * re-derived from the currently connected sources. */
static void test_dynamic_to_sticky_transition_resets_latch(void) {
    MXSlotStickyState state;
    memset(&state, 0, sizeof(state));
    uint32_t connected[MXIP_MAX_SLOTS] = {0, 0, 0, 0};
    uint32_t specs[MXIP_MAX_SLOTS] = {SPEC_AUTO, SPEC_AUTO, SPEC_AUTO, SPEC_AUTO};
    const uint32_t wineMask = 0x1U;
    const uint32_t epoch = 3U;

    /* Dynamic: only WINE0 connected -> it is promoted to P1. */
    MXSlotRoute p1 = resolve_slot_route_sticky(
        &state, 0, connected, specs, 4, MXIP_FLAG_AUTO_REASSIGN, wineMask, epoch
    );
    CHECK(route_is(&p1, MXIP_TARGET_WINE, 0));

    /* Switching back to sticky resets the latch and re-derives the same live
     * source instead of restoring some pre-dynamic assignment. */
    p1 = resolve_slot_route_sticky(&state, 0, connected, specs, 4, 0, wineMask, epoch);
    CHECK(route_is(&p1, MXIP_TARGET_WINE, 0));
    CHECK(state.latched[0] == 1);
}

static void expect_route_ex(
    const char *label,
    DWORD index,
    const uint32_t *connected,
    const uint32_t *route_specs,
    uint32_t flags,
    uint32_t wine_mask,
    int expected_target,
    DWORD expected_index
) {
    MXSlotRoute route = resolve_slot_route_ex(
        index, connected, route_specs, MXIP_MAX_SLOTS, flags, wine_mask
    );
    if (!route_is(&route, expected_target, expected_index)) {
        printf(
            "FAIL %s: slot %u -> target %d index %u (expected target %d index %u)\n",
            label,
            (unsigned)index,
            route.target,
            (unsigned)route.index,
            expected_target,
            (unsigned)expected_index
        );
        g_failures++;
    }
}

static void expect_legacy(
    const char *label,
    DWORD index,
    const uint32_t *connected,
    int expected_target,
    DWORD expected_index
) {
    MXSlotRoute route = resolve_slot_route(index, connected, MXIP_MAX_SLOTS);
    if (!route_is(&route, expected_target, expected_index)) {
        printf(
            "FAIL %s: slot %u -> target %d index %u (expected target %d index %u)\n",
            label,
            (unsigned)index,
            route.target,
            (unsigned)route.index,
            expected_target,
            (unsigned)expected_index
        );
        g_failures++;
    }
}

/* Shared-memory ABI layout that the macOS host writes and the DLL reads. */
static void test_shared_memory_abi_layout(void) {
    CHECK(sizeof(SharedMemoryBlock) == (size_t)144);
    CHECK(offsetof(SharedHeader, flags) == (size_t)12);
    CHECK(offsetof(SharedSlot, routeSpec) == (size_t)24);
    CHECK(offsetof(SharedSlot, wineFeedback) == (size_t)28);
    CHECK(MXIP_TARGET_NONE == 0);
    CHECK(MXIP_TARGET_SHM == 1);
    CHECK(MXIP_TARGET_WINE == 2);
}

/* Missing shared memory always passes through to the same Wine index. */
static void test_missing_shm_passthrough(void) {
    for (DWORD i = 0; i <= MXIP_MAX_SLOTS; ++i) {
        expect_route_ex("null-shm", i, NULL, NULL, 0, 0, MXIP_TARGET_WINE, i);
    }
}

/* Legacy AUTO behavior remains 1:1 SHM plus compacted Wine fallback. */
static void test_legacy_auto_routes(void) {
    uint32_t none[MXIP_MAX_SLOTS] = {0, 0, 0, 0};
    uint32_t slot0[MXIP_MAX_SLOTS] = {1, 0, 0, 0};
    uint32_t sparse[MXIP_MAX_SLOTS] = {1, 0, 1, 0};
    uint32_t all[MXIP_MAX_SLOTS] = {1, 1, 1, 1};

    for (DWORD i = 0; i < MXIP_MAX_SLOTS; ++i) {
        expect_legacy("auto-none", i, none, MXIP_TARGET_WINE, i);
    }
    expect_legacy("slot0-p1", 0, slot0, MXIP_TARGET_SHM, 0);
    expect_legacy("slot0-p2", 1, slot0, MXIP_TARGET_WINE, 0);
    expect_legacy("slot0-p3", 2, slot0, MXIP_TARGET_WINE, 1);
    expect_legacy("slot0-p4", 3, slot0, MXIP_TARGET_WINE, 2);
    expect_legacy("sparse-p1", 0, sparse, MXIP_TARGET_SHM, 0);
    expect_legacy("sparse-p2", 1, sparse, MXIP_TARGET_WINE, 0);
    expect_legacy("sparse-p3", 2, sparse, MXIP_TARGET_SHM, 2);
    expect_legacy("sparse-p4", 3, sparse, MXIP_TARGET_WINE, 1);
    for (DWORD i = 0; i < MXIP_MAX_SLOTS; ++i) {
        expect_legacy("auto-all", i, all, MXIP_TARGET_SHM, i);
    }
}

/* Gapped Wine native indices are filled by connection mask, not compacted. */
static void test_gapped_wine_connection_mask(void) {
    uint32_t none[MXIP_MAX_SLOTS] = {0, 0, 0, 0};
    expect_route_ex("wine-gap", 0, none, NULL, 0, 0x2U, MXIP_TARGET_WINE, 1);
}

/* Wine Native First consumes Wine 0 before assigning connected SHM 0. */
static void test_wine_priority_consumes_wine_first(void) {
    uint32_t slot0[MXIP_MAX_SLOTS] = {1, 0, 0, 0};
    expect_route_ex(
        "wine-priority-p1", 0, slot0, NULL, MXIP_FLAG_WINE_PRIORITY, 0x1U,
        MXIP_TARGET_WINE, 0
    );
    expect_route_ex(
        "wine-priority-p2", 1, slot0, NULL, MXIP_FLAG_WINE_PRIORITY, 0x1U,
        MXIP_TARGET_SHM, 0
    );
}

/* Explicit routes form an arbitrary exact permutation and can disable P4. */
static void test_explicit_route_permutation(void) {
    uint32_t all[MXIP_MAX_SLOTS] = {1, 1, 1, 1};
    uint32_t explicit_routes[MXIP_MAX_SLOTS] = {
        MXIP_ROUTE_WINE | (1U << 8),
        MXIP_ROUTE_SHM,
        MXIP_ROUTE_WINE,
        MXIP_ROUTE_NONE
    };

    expect_route_ex("permute-p1", 0, all, explicit_routes, 0, 0, MXIP_TARGET_WINE, 1);
    expect_route_ex("permute-p2", 1, all, explicit_routes, 0, 0, MXIP_TARGET_SHM, 0);
    expect_route_ex("permute-p3", 2, all, explicit_routes, 0, 0, MXIP_TARGET_WINE, 0);
    expect_route_ex("permute-p4", 3, all, explicit_routes, 0, 0, MXIP_TARGET_NONE, 3);
}

/* Explicit Wine 0 is reserved before AUTO P2 receives connected SHM 0. */
static void test_explicit_wine_reserved_before_auto_shm(void) {
    uint32_t slot0[MXIP_MAX_SLOTS] = {1, 0, 0, 0};
    uint32_t mixed_routes[MXIP_MAX_SLOTS] = {
        MXIP_ROUTE_WINE, MXIP_ROUTE_AUTO, MXIP_ROUTE_AUTO, MXIP_ROUTE_AUTO
    };

    expect_route_ex("reserve-p1", 0, slot0, mixed_routes, 0, 0, MXIP_TARGET_WINE, 0);
    expect_route_ex("reserve-p2", 1, slot0, mixed_routes, 0, 0, MXIP_TARGET_SHM, 0);
}

/* Out-of-range players, invalid source indices, and unknown kinds are safe. */
static void test_invalid_routes_fallback_to_none(void) {
    uint32_t all[MXIP_MAX_SLOTS] = {1, 1, 1, 1};
    uint32_t invalid_source[MXIP_MAX_SLOTS] = {
        MXIP_ROUTE_SHM | (4U << 8), MXIP_ROUTE_AUTO, MXIP_ROUTE_AUTO, MXIP_ROUTE_AUTO
    };
    uint32_t invalid_wine_source[MXIP_MAX_SLOTS] = {
        MXIP_ROUTE_WINE | (4U << 8), MXIP_ROUTE_AUTO, MXIP_ROUTE_AUTO, MXIP_ROUTE_AUTO
    };
    uint32_t unknown_kind[MXIP_MAX_SLOTS] = {
        0x99U, MXIP_ROUTE_AUTO, MXIP_ROUTE_AUTO, MXIP_ROUTE_AUTO
    };

    expect_route_ex("out-of-range-player", 4, all, NULL, 0, 0, MXIP_TARGET_NONE, 4);
    expect_route_ex(
        "invalid-shm-source", 0, all, invalid_source, 0, 0, MXIP_TARGET_NONE, 0
    );
    expect_route_ex(
        "invalid-wine-source", 0, all, invalid_wine_source, 0, 0, MXIP_TARGET_NONE, 0
    );
    expect_route_ex(
        "unknown-route-kind", 0, all, unknown_kind, 0, 0, MXIP_TARGET_NONE, 0
    );
}

/* Legacy dynamic resolver: same-index SHM affinity, explicit reservation, and
 * Wine passthrough when no shared memory is present. */
static void test_legacy_dynamic_routing(void) {
    uint32_t connected[MXIP_MAX_SLOTS] = {1, 1, 0, 0};
    uint32_t specs[MXIP_MAX_SLOTS] = {SPEC_AUTO, SPEC_AUTO, SPEC_AUTO, SPEC_AUTO};
    MXSlotRoute route;

    route = resolve_slot_route(0, connected, 4);
    CHECK(route_is(&route, MXIP_TARGET_SHM, 0));
    route = resolve_slot_route(1, connected, 4);
    CHECK(route_is(&route, MXIP_TARGET_SHM, 1));
    /* With no Wine slots connected, the remaining AUTO slots fall through to a
     * Wine passthrough index (the fallback reports it as not connected). */
    route = resolve_slot_route(2, connected, 4);
    CHECK(route_is(&route, MXIP_TARGET_WINE, 0));
    route = resolve_slot_route(0, NULL, 0);
    CHECK(route_is(&route, MXIP_TARGET_WINE, 0));
    route = resolve_slot_route(9, connected, 4);
    CHECK(route_is(&route, MXIP_TARGET_NONE, 9));

    /* Explicit routes reserve their source before AUTO slots fill. */
    uint32_t explicitSpecs[MXIP_MAX_SLOTS] = {SPEC_SHM(1), SPEC_AUTO, SPEC_AUTO, SPEC_AUTO};
    route = resolve_slot_route_ex(0, connected, explicitSpecs, 4, 0, 0);
    CHECK(route_is(&route, MXIP_TARGET_SHM, 1));
    route = resolve_slot_route_ex(1, connected, explicitSpecs, 4, 0, 0);
    CHECK(route_is(&route, MXIP_TARGET_SHM, 0));

    /* Wine priority fills AUTO slots with Wine sources before SHM. */
    route = resolve_slot_route_ex(0, connected, specs, 4, MXIP_FLAG_WINE_PRIORITY, 0x1U);
    CHECK(route_is(&route, MXIP_TARGET_WINE, 0));
}

/* Host heartbeat tracker boundaries. */
static void test_host_heartbeat_tracker(void) {
    MXHostHeartbeatTracker tracker;
    memset(&tracker, 0, sizeof(tracker));

    /* Legacy writers never publish a heartbeat: alive forever. */
    CHECK(is_host_heartbeat_alive(&tracker, 0, 0) == 1);
    CHECK(is_host_heartbeat_alive(&tracker, 0, 5000) == 1);
    CHECK(is_host_heartbeat_alive(&tracker, 0, 1000000) == 1);
    CHECK(is_host_heartbeat_alive(NULL, 0, 0) == 1);

    /* Advancing heartbeat keeps the host alive. */
    CHECK(is_host_heartbeat_alive(&tracker, 1, 10) == 1);
    CHECK(is_host_heartbeat_alive(&tracker, 2, 500) == 1);
    CHECK(is_host_heartbeat_alive(&tracker, 3, 900) == 1);

    /* Boundary: unchanged for 2999 ms is alive, unchanged for 3000 ms is dead. */
    CHECK(is_host_heartbeat_alive(&tracker, 3, 900 + 2999) == 1);
    CHECK(is_host_heartbeat_alive(&tracker, 3, 900 + 3000) == 0);

    /* Recovery: an advancing heartbeat revives immediately after death. */
    CHECK(is_host_heartbeat_alive(&tracker, 4, 900 + 3001) == 1);

    /* Host restart memset window: 0 after a non-zero heartbeat survives briefly,
     * then times out 3000 ms after the last non-zero change. */
    CHECK(is_host_heartbeat_alive(&tracker, 0, 3902) == 1);
    CHECK(is_host_heartbeat_alive(&tracker, 0, 3901 + 2999) == 1);
    CHECK(is_host_heartbeat_alive(&tracker, 0, 3901 + 3000) == 0);

    /* A restarted host publishing a fresh heartbeat recovers immediately. */
    CHECK(is_host_heartbeat_alive(&tracker, 1, 3902 + 3001) == 1);
    CHECK(is_host_heartbeat_alive(&tracker, 2, 3902 + 3500) == 1);
}

int main(void) {
    test_sticky_shm_replug();
    test_sticky_shm_wine_no_warp();
    test_sticky_wine_first_then_shm();
    test_sticky_wine_priority_new_wine();
    test_sticky_replug_different_controller();
    test_sticky_reset_epoch_reassigns_to_p1();
    test_sticky_explicit_route_and_latch_conflicts();
    test_sticky_empty_startup_then_connect();
    test_sticky_preserves_disconnected_wine_latch();
    test_dynamic_mode_promotes_wine_to_p1();
    test_dynamic_to_sticky_transition_resets_latch();
    test_shared_memory_abi_layout();
    test_missing_shm_passthrough();
    test_legacy_auto_routes();
    test_gapped_wine_connection_mask();
    test_wine_priority_consumes_wine_first();
    test_explicit_route_permutation();
    test_explicit_wine_reserved_before_auto_shm();
    test_invalid_routes_fallback_to_none();
    test_legacy_dynamic_routing();
    test_host_heartbeat_tracker();

    if (g_failures == 0) {
        printf("All Windows bridge host tests passed.\n");
        return 0;
    }
    printf("%d Windows bridge host test failure(s).\n", g_failures);
    return 1;
}

/*
 * SlenderCoop native helper
 *
 * Hooks a few functions in SlenderTheArrival-Win64-Shipping.exe (UE 5.3.0) that can't be reached from Lua.
 *
 * The addresses are for one specific build of the game. The bytes at every address are checked first; if any of them differ,
 * nothing is patched and install() returns the index of the first mismatch.
 *
 * The Lua side calls coop(op, ...) with integers and strings and only gets integers back, so this code never allocates or
 * raises errors inside UE4SS's Lua state.
 *
 * Naming: h_name is our hook, o_name calls the original function, ue_name is a game function that is only called.
 */
#include <windows.h>
#include <stdint.h>
#include <string.h>
#include "lua.h"
#include "net.h"

typedef uint8_t u8;
typedef uint64_t u64;
typedef int64_t i64;

typedef struct {
    void *data;
    int num, max;
} FString;

typedef struct {
    u8 pad[0x18];
    void *Object;
    u8 *Code;
    void **Locals;
} FFrame;

enum {
    RVA_PROGRESS = 0x40515a0,
    RVA_RESTART = 0x40555c0,
    RVA_GAMEOVER = 0x4031e10,
    RVA_SANITY_JNE = 0x4000708,
    RVA_FREE = 0xb7fe40,
    RVA_FSTRING = 0xb2fe40,
    RVA_EX_CHAR = 0x2fc3d60,
    RVA_EX_PC = 0x2fc3e70,
    RVA_EX_PAWN = 0x2fc4180,
    RVA_DIE = 0x3fee590,
    RVA_NOTICE = 0x4032230,
    RVA_GOAL = 0x4056360,
    RVA_DIALOGUE = 0x4032170,
    RVA_TEXTSTR = 0xbbf590,
    RVA_CHAR_PC = 0x3ff6c40,
    RVA_DAMAGE = 0x4014a30,
    RVA_EX_DESTROY = 0x2b8d7f0,
    RVA_MINSHOW = 0x402b531,
    RVA_EX_LOCAL = 0x3edb1e0,
    RVA_EX_PLAYER = 0x32f8280,
    RVA_EX_SELECT = 0x3ebb4b0,
    RVA_FILM = 0x4050800,
    RVA_BACK = 0x40791c0,
    RVA_TOP_WIDGET = 0x407c9f0,
    RVA_USE_ITEM = 0x3ebdb30,
    RVA_REMOVE_ITEM = 0x3ebdae0,
    RVA_SOUND_ON = 0x2fb5c40,
    RVA_SOUND_AT = 0x2fa9c80
};

enum { EV_NONE = 0, EV_PROGRESS = 1, EV_RESTART = 2, EV_GAMEOVER = 3, EV_TEXT = 4, EV_BACK = 5 };

typedef void (*fnProgress)(void *, void *, u8, FString *, u8);
typedef void (*fnRestart)(void *);
typedef void (*fnGameOver)(void *, void *, u8, u8);
typedef void (*fnExec)(void *, FFrame *, void **);
typedef void (*fnFree)(void *);
typedef FString *(*fnFString)(FString *, const char *);
typedef void (*fnText)(void *, void *);
typedef FString *(*fnTextStr)(void *);
typedef void *(*fnCharPC)(void *);
typedef float (*fnDamage)(void *, float, void *, void *, void *);

static u8 *g_base, *g_code;
static int g_code_used;
static int g_status = 0;        /* 0 = not installed, 1 = installed, < 0 = -(index of the mismatch in SITES) */
static volatile int g_mode = 0; /* 0 = single-player (hooks pass everything through), 1 = host, 2 = client */
static int g_replay = 0;
static fnProgress o_progress;
static fnRestart o_restart;
static fnGameOver o_gameover;
static fnExec o_char, o_pc, o_pawn, o_destroy, o_local, o_player, o_select;
static fnFree ue_free;
static fnFString ue_fstring;
static fnText o_text[3];
static fnTextStr ue_textstr;
static fnCharPC ue_charpc;
static fnDamage o_damage;
void *o_die __attribute__((used));

/* ---- Event queue (game thread only), read by OP_POLL ---- */
#define QUEUE_SIZE 256
static i64 g_queue[QUEUE_SIZE][5];
static unsigned g_queue_head, g_queue_tail, g_dropped;

static void push_event(i64 t, i64 a, i64 b, i64 c, i64 d) {
    if (g_queue_tail - g_queue_head >= QUEUE_SIZE) {
        g_dropped++;
        return;
    }
    i64 *e = g_queue[g_queue_tail++ % QUEUE_SIZE];
    e[0] = t;
    e[1] = a;
    e[2] = b;
    e[3] = c;
    e[4] = d;
}

/* ---- "Player 0" redirects: calling Blueprint object -> the player it should see ---- */
#define REDIRECT_SLOTS 512

typedef struct {
    void *key, *pawn, *pc;
} Redirect;

static Redirect g_redirects[REDIRECT_SLOTS];
static int g_redirect_count;
static i64 g_redirect_hits;
static void *g_fallback_player;
static i64 g_fallback_hits;

static unsigned redirect_hash(void *k) {
    return (unsigned)(((u64)k >> 4) * 0x9E3779B1u) % REDIRECT_SLOTS;
}

static Redirect *find_redirect(void *k) {
    unsigned i = redirect_hash(k);
    for (int n = 0; n < REDIRECT_SLOTS; n++, i = (i + 1) % REDIRECT_SLOTS) {
        if (!g_redirects[i].key)
            return 0;
        if (g_redirects[i].key == k)
            return &g_redirects[i];
    }
    return 0;
}

static void add_redirect(void *k, void *pawn, void *pc) {
    if (g_redirect_count > REDIRECT_SLOTS / 2)
        return;
    unsigned i = redirect_hash(k);
    while (g_redirects[i].key && g_redirects[i].key != k)
        i = (i + 1) % REDIRECT_SLOTS;
    if (!g_redirects[i].key)
        g_redirect_count++;
    g_redirects[i].key = k;
    g_redirects[i].pawn = pawn;
    g_redirects[i].pc = pc;
}

/* ---- Hooks ---- */
static void h_progress(void *ctx, void *level, u8 abs, FString *opt, u8 completed) {
    if (g_mode == 0 || g_replay) {
        o_progress(ctx, level, abs, opt, completed);
        return;
    }
    push_event(EV_PROGRESS, (i64)level, abs, completed, 0);
    if (opt && opt->data) {
        ue_free(opt->data);
        opt->data = 0;
        opt->num = opt->max = 0;
    } /* the callee owns Options */
}

static void h_restart(void *ctx) {
    if (g_mode == 0 || g_replay) {
        o_restart(ctx);
        return;
    }
    push_event(EV_RESTART, 0, 0, 0, 0);
}

static void h_gameover(void *ctx, void *pc, u8 effects, u8 haunted) {
    if (g_mode == 0 || g_replay) {
        if (pc)
            o_gameover(ctx, pc, effects, haunted);
        return;
    }
    push_event(EV_GAMEOVER, (i64)pc, effects, haunted, 0);
}

static void h_char(void *c, FFrame *frame, void **res) {
    o_char(c, frame, res);
    if (g_mode == 1 && g_redirect_count) {
        Redirect *r = find_redirect(frame->Object);
        if (r && r->pawn) {
            *res = r->pawn;
            g_redirect_hits++;
        }
    }
    if (g_mode && !*res && g_fallback_player) {
        *res = g_fallback_player;
        g_fallback_hits++;
    }
}

static void h_pawn(void *c, FFrame *frame, void **res) {
    o_pawn(c, frame, res);
    if (g_mode == 1 && g_redirect_count) {
        Redirect *r = find_redirect(frame->Object);
        if (r && r->pawn) {
            *res = r->pawn;
            g_redirect_hits++;
        }
    }
    if (g_mode && !*res && g_fallback_player) {
        *res = g_fallback_player;
        g_fallback_hits++;
    }
}

static void h_pc(void *c, FFrame *frame, void **res) {
    o_pc(c, frame, res);
    if (g_mode == 1 && g_redirect_count) {
        Redirect *r = find_redirect(frame->Object);
        if (r && r->pc) {
            *res = r->pc;
            g_redirect_hits++;
        }
    }
}

/* On-screen texts (notice, goal, dialogue): store the text and its source for Lua, then show it as usual. */
#define TEXT_SLOTS 32
static char g_texts[TEXT_SLOTS][512];
static unsigned g_text_index;
static int g_client_interactions; /* the host is currently processing a client's interaction */

static void h_text(int kind, void *ctx, void *text) {
    if (kind == 2 && g_client_interactions)
        return; /* the client has already seen messages like "It's locked"; don't show them to the host */
    if (g_mode && !g_replay && text) {
        FString *f = ue_textstr(text);
        if (f && f->data && f->num > 1) {
            unsigned i = g_text_index++ % TEXT_SLOTS;
            int n = WideCharToMultiByte(65001, 0, (const wchar_t *)f->data, f->num - 1, g_texts[i], 511, 0, 0);
            if (n > 0)
                push_event(EV_TEXT, kind, (i64)ctx, i, n);
        }
    }
    o_text[kind](ctx, text);
}

static void h_notice(void *c, void *t) {
    h_text(0, c, t);
}

static void h_goal(void *c, void *t) {
    h_text(1, c, t);
}

static void h_dialogue(void *c, void *t) {
    h_text(2, c, t);
}

/*
 * Character death. In multiplayer the shooter framework would ragdoll and respawn the player, so a player's death is turned into
 * a game over event. Enemies die normally. Returns 1 to skip the original.
 */
__attribute__((used)) int die_filter(void *ch) {
    if (g_mode != 1 || g_replay)
        return 0;
    void *pc = ue_charpc(ch);
    if (!pc)
        return 0;
    push_event(EV_GAMEOVER, (i64)pc, 0, 0, 1);
    return 1;
}

/* Preserves all argument registers and the stack for the original function. */
__attribute__((naked, used)) void h_die(void) {
    __asm__ volatile("pushq %rcx\n pushq %rdx\n pushq %r8\n pushq %r9\n subq $0x38, %rsp\n movaps %xmm1, 0x20(%rsp)\n"
                     "call die_filter\n"
                     "movaps 0x20(%rsp), %xmm1\n addq $0x38, %rsp\n popq %r9\n popq %r8\n popq %rdx\n popq %rcx\n"
                     "testl %eax, %eax\n jne 1f\n jmpq *o_die(%rip)\n 1: xorl %eax, %eax\n ret\n");
}

/*
 * Friendly fire. The focused flashlight damages everything it hits, including teammates. The pointers are only compared, never
 * dereferenced.
 */
static void *g_team[4];
static i64 g_blocked_damage;

static int on_team(void *p) {
    for (int i = 0; p && i < 4; i++)
        if (g_team[i] == p)
            return 1;
    return 0;
}

static float h_damage(void *ch, float dmg, void *ev, void *by, void *causer) {
    if (g_mode == 1 && on_team(ch) && on_team(causer) && ch != causer) {
        g_blocked_damage++;
        return 0.0f;
    }
    return o_damage(ch, dmg, ev, by, causer);
}

/*
 * Protected actors. The death scene destroys the level's sky and sun, because the level normally reloads right after it. In co-op
 * the others keep playing, so K2_DestroyActor is ignored for the listed actors.
 */
static void *g_protected[64];
static int g_protected_count;

static void h_destroy(void *ctx, FFrame *frame, void **res) {
    for (int i = 0; i < g_protected_count; i++)
        if (g_protected[i] == ctx) {
            if (frame->Code)
                frame->Code++;
            return;
        } /* skip EX_EndFunctionParms */
    o_destroy(ctx, frame, res);
}

/*
 * Zones: objects whose Blueprint needs a different answer to "is this the local player?".
 *   SHARED    triggered by one player, affects everyone
 *   PERSONAL  only reacts to the local player
 *   DEAF      ignores interactions of other players on the host, e.g. letters that everyone reads for themselves
 */
enum { SHARED = 1, PERSONAL = 2, DEAF = 3 };

typedef struct {
    void *key;
    int kind;
} Zone;

#define ZONE_SLOTS 1024
static Zone g_zones[ZONE_SLOTS];
static int g_zone_count;
static void *g_own_pawn; /* the local player's pawn */

static int zone_kind(void *k) {
    unsigned i = (unsigned)(((u64)k >> 4) * 0x9E3779B1u) % ZONE_SLOTS;
    for (int n = 0; g_zone_count && n < ZONE_SLOTS && g_zones[i].key; n++, i = (i + 1) % ZONE_SLOTS)
        if (g_zones[i].key == k)
            return g_zones[i].kind;
    return 0;
}

static int zone_add(void *k, int kind) {
    unsigned i = (unsigned)(((u64)k >> 4) * 0x9E3779B1u) % ZONE_SLOTS;
    if (!k || g_zone_count > ZONE_SLOTS / 2)
        return g_zone_count;
    while (g_zones[i].key && g_zones[i].key != k)
        i = (i + 1) % ZONE_SLOTS;
    if (!g_zones[i].key)
        g_zone_count++;
    g_zones[i].key = k;
    g_zones[i].kind = kind;
    return g_zone_count;
}

/* IsLocallyPlayerControlled, called from a Blueprint */
static void h_local(void *ch, FFrame *frame, void **res) {
    o_local(ch, frame, res);
    if (g_mode && !*(u8 *)res && on_team(ch) && zone_kind(frame->Object) == SHARED)
        *(u8 *)res = 1;
}

/* IsPlayerControlled, called from a Blueprint */
static void h_player(void *pawn, FFrame *frame, void **res) {
    o_player(pawn, frame, res);
    if (g_mode && *(u8 *)res && pawn != g_own_pawn && zone_kind(frame->Object) == PERSONAL)
        *(u8 *)res = 0;
}

/* Server_Select: a client used an object. The first parameter is its interactable component. */
static void h_select(void *comp, FFrame *frame, void **res) {
    if (g_mode == 1 && !frame->Code && frame->Locals && zone_kind(frame->Locals[0]) == DEAF)
        return;
    g_client_interactions++;
    o_select(comp, frame, res);
    g_client_interactions--;
}

/*
 * Consuming items. When a client uses an object that needs a gas can, the game sends two messages to the host: "remove one can"
 * and "I used this". The host then handles the interaction, looks for the can itself and finds it gone. So clients don't send the
 * first message; the host removes the can, and the client's inventory is replicated from there.
 */
typedef void (*fnUse)(void *, unsigned short, u8);
typedef void (*fnRemove)(void *, unsigned short, u8, u8);
static fnUse o_use;
static fnRemove o_remove;
static i64 g_item_messages_dropped;

static void h_use(void *inventory, unsigned short index, u8 quantity) {
    if (g_mode == 2)
        g_item_messages_dropped++;
    else
        o_use(inventory, index, quantity);
}

static void h_remove(void *inventory, unsigned short index, u8 quantity, u8 equipped) {
    if (g_mode == 2)
        g_item_messages_dropped++;
    else
        o_remove(inventory, index, quantity, equipped);
}

/*
 * Teammates' sounds. Most sounds in the game have no attenuation, because the only player is always next to them. Sounds played
 * by a teammate's pawn, or right next to one, get an attenuation here, unless they already have one. The two attenuation objects
 * are created in Lua, see players/sounds.lua.
 */
typedef void *(*fnSoundOn)(void *, void *, u64, void *, void *, int, u8, float, float, float, void *, void *, u8, u64);
typedef void (*fnSoundAt)(void *, void *, double *, void *, float, float, float, void *, void *, void *, void *);
static fnSoundOn o_sound_on;
static fnSoundAt o_sound_at;
static void *g_teammates[3], *g_pawn_attenuation, *g_nearby_attenuation;
static double g_nearby_distance; /* max. distance for a sound to count as caused by a teammate */
static i64 g_sounds_changed[2];
static int readable(void *p, size_t n);

static double *actor_position(u8 *actor) {
    u8 *root = readable(actor, 0x1c0) ? *(u8 **)(actor + 0x1b8) : 0;
    return readable(root, 0x288) ? (double *)(root + 0x270) : 0;
}

static double distance_squared(const double *a, const double *b) {
    double x = a[0] - b[0], y = a[1] - b[1], z = a[2] - b[2];
    return x * x + y * y + z * z;
}

static int is_teammate(void *p) {
    return p && (p == g_teammates[0] || p == g_teammates[1] || p == g_teammates[2]);
}

static int is_near_teammate(const double *at) {
    double nearest = g_nearby_distance * g_nearby_distance;
    int found = 0;
    for (int i = 0; i < 3; i++) {
        double *p = g_teammates[i] ? actor_position(g_teammates[i]) : 0;
        if (p && distance_squared(p, at) < nearest) {
            nearest = distance_squared(p, at);
            found = 1;
        }
    }
    double *me = found && g_own_pawn ? actor_position(g_own_pawn) : 0;
    return found && !(me && distance_squared(me, at) <= nearest);
}

static void *h_sound_on(void *sound, void *component, u64 name, void *at, void *turn, int type, u8 stop, float volume,
                        float pitch, float start, void *attenuation, void *concurrency, u8 destroy, u64 more) {
    if (g_mode && g_pawn_attenuation && !attenuation && component && is_teammate(*(void **)((u8 *)component + 0xa8))) {
        attenuation = g_pawn_attenuation;
        g_sounds_changed[0]++;
    }
    return o_sound_on(sound, component, name, at, turn, type, stop, volume, pitch, start, attenuation, concurrency, destroy,
                      more);
}

static void h_sound_at(void *ctx, void *sound, double *at, void *turn, float volume, float pitch, float start, void *attenuation,
                       void *concurrency, void *owner, void *params) {
    if (!sound)
        return;
    if (g_mode && g_nearby_attenuation && !attenuation && at && is_near_teammate(at)) {
        attenuation = g_nearby_attenuation;
        g_sounds_changed[1]++;
    }
    o_sound_at(ctx, sound, at, turn, volume, pitch, start, attenuation, concurrency, owner, params);
}

/*
 * Films start for everyone at the same time and are skipped by vote, see story/cutscenes.lua. While the gate is closed, the game
 * gets no film player; the opening of the Prologue then simply retries. The gate opens by itself if Lua stops renewing it.
 */
typedef void *(*fnFilm)(void *, void *, void *);
typedef void (*fnBack)(void *, u8);
typedef void *(*fnTop)(void *);
static fnFilm o_film;
static fnBack o_back;
static fnTop ue_top_widget;
static u64 g_gate_until;
static i64 g_gate_asked;
static void *g_film; /* the film widget on screen */

static void *h_film(void *ctx, void *media, void *subtitles) {
    if (GetTickCount64() < g_gate_until) {
        g_gate_asked++;
        return 0;
    }
    return o_film(ctx, media, subtitles);
}

/* Escape, or "back" on a controller. The game would close the film for this player only. */
static void h_back(void *widgets, u8 forced) {
    if (g_mode && g_film && ue_top_widget(widgets) == g_film) {
        push_event(EV_BACK, 0, 0, 0, 0);
        return;
    }
    o_back(widgets, forced);
}

static float *g_loading_seconds; /* minimum loading screen time in seconds, 10 in the game */

/* ---- Patching ---- */
static u8 *alloc_near_game(void) {
    SYSTEM_INFO si;
    GetSystemInfo(&si);
    u64 g = si.dwAllocationGranularity;
    for (u64 off = g; off < 0x70000000ull; off += g) {
        if ((u64)g_base <= off)
            break;
        void *p =
            VirtualAlloc((void *)(((u64)g_base - off) & ~(g - 1)), 0x1000, MEM_COMMIT | MEM_RESERVE, PAGE_EXECUTE_READWRITE);
        if (p)
            return p;
    }
    return 0;
}

static u8 *alloc_code(int n) {
    u8 *p = g_code + g_code_used;
    g_code_used += (n + 15) & ~15;
    return p;
}

static void write_jump(u8 *p, void *to) {
    p[0] = 0xff;
    p[1] = 0x25;
    memset(p + 2, 0, 4);
    memcpy(p + 6, &to, 8);
}

static void write_code(u8 *at, const u8 *b,
                       int n) { /* functions start 16-byte aligned, so the first 8 bytes can be replaced atomically */
    DWORD old;
    u64 v;
    VirtualProtect(at, 16, PAGE_EXECUTE_READWRITE, &old);
    if (((u64)at & 7) == 0 && n <= 8) {
        memcpy(&v, at, 8);
        memcpy(&v, b, n);
        InterlockedExchange64((volatile LONG64 *)at, (LONG64)v);
    } else
        memcpy(at, b, n);
    VirtualProtect(at, 16, old, &old);
    FlushInstructionCache(GetCurrentProcess(), at, 16);
}

static void hook(u8 *at, void *hook) {
    u8 *relay = alloc_code(14);
    write_jump(relay, hook);
    u8 j[5] = {0xe9};
    int rel = (int)(relay - (at + 5));
    memcpy(j + 1, &rel, 4);
    write_code(at, j, 5);
}

static void *trampoline(u8 *at, int n) {
    u8 *t = alloc_code(n + 14);
    memcpy(t, at, n);
    write_jump(t + n, at + n);
    return t;
}

typedef struct {
    unsigned rva;
    int n;
    u8 b[16];
} Site;

static const Site SITES[] = {
    {RVA_PROGRESS, 16, {0x48, 0x89, 0x5c, 0x24, 0x10, 0x55, 0x56, 0x57, 0x41, 0x54, 0x41, 0x55, 0x41, 0x56, 0x41, 0x57}},
    {RVA_RESTART, 16, {0x40, 0x57, 0x48, 0x83, 0xec, 0x40, 0x48, 0x8b, 0xf9, 0x48, 0x8b, 0xd1, 0x48, 0x8b, 0x0d, 0xa5}},
    {RVA_GAMEOVER, 16, {0x48, 0x85, 0xd2, 0x0f, 0x84, 0xf7, 0x00, 0x00, 0x00, 0x48, 0x89, 0x6c, 0x24, 0x10, 0x48, 0x89}},
    {RVA_SANITY_JNE - 2, 12, {0x85, 0xc0, 0x75, 0x4d, 0x8b, 0x97, 0xe8, 0x0f, 0x00, 0x00, 0x48, 0x8b}},
    {RVA_FREE, 16, {0x48, 0x85, 0xc9, 0x74, 0x2e, 0x53, 0x48, 0x83, 0xec, 0x20, 0x48, 0x8b, 0xd9, 0x48, 0x8b, 0x0d}},
    {RVA_FSTRING, 16, {0x48, 0x89, 0x5c, 0x24, 0x08, 0x48, 0x89, 0x6c, 0x24, 0x10, 0x48, 0x89, 0x74, 0x24, 0x18, 0x48}},
    {RVA_EX_CHAR, 16, {0x48, 0x89, 0x5c, 0x24, 0x08, 0x48, 0x89, 0x74, 0x24, 0x20, 0x57, 0x48, 0x83, 0xec, 0x20, 0x33}},
    {RVA_EX_PC, 16, {0x48, 0x89, 0x5c, 0x24, 0x08, 0x48, 0x89, 0x74, 0x24, 0x20, 0x57, 0x48, 0x83, 0xec, 0x20, 0x33}},
    {RVA_EX_PAWN, 16, {0x48, 0x89, 0x5c, 0x24, 0x08, 0x57, 0x48, 0x83, 0xec, 0x20, 0x49, 0x8b, 0xf8, 0x48, 0xc7, 0x44}},
    {RVA_DIE, 16, {0x4c, 0x89, 0x4c, 0x24, 0x20, 0x55, 0x57, 0x41, 0x54, 0x41, 0x56, 0x41, 0x57, 0x48, 0x8d, 0x6c}},
    {RVA_NOTICE, 16, {0x40, 0x57, 0x48, 0x83, 0xec, 0x20, 0x48, 0x8b, 0xfa, 0x41, 0xb8, 0x01, 0x00, 0x00, 0x00, 0x48}},
    {RVA_GOAL, 16, {0x40, 0x57, 0x48, 0x83, 0xec, 0x40, 0x48, 0x8b, 0xfa, 0x41, 0xb8, 0x01, 0x00, 0x00, 0x00, 0x48}},
    {RVA_DIALOGUE, 16, {0x40, 0x57, 0x48, 0x83, 0xec, 0x20, 0x48, 0x8b, 0xfa, 0x41, 0xb8, 0x01, 0x00, 0x00, 0x00, 0x48}},
    {RVA_TEXTSTR, 16, {0x40, 0x53, 0x48, 0x83, 0xec, 0x20, 0x48, 0x8b, 0xd9, 0xe8, 0x82, 0x17, 0x01, 0x00, 0x48, 0x8b}},
    {RVA_CHAR_PC, 16, {0x40, 0x53, 0x48, 0x83, 0xec, 0x20, 0x48, 0x83, 0xb9, 0xa0, 0x0e, 0x00, 0x00, 0x00, 0x48, 0x8b}},
    {RVA_DAMAGE, 16, {0x48, 0x89, 0x5c, 0x24, 0x18, 0x48, 0x89, 0x74, 0x24, 0x20, 0xf3, 0x0f, 0x11, 0x4c, 0x24, 0x10}},
    {RVA_MINSHOW, 16, {0xf3, 0x0f, 0x10, 0x05, 0xa3, 0xe3, 0x7a, 0x01, 0xf3, 0x0f, 0x11, 0x45, 0x90, 0x66, 0xc7, 0x45}},
    {RVA_EX_DESTROY, 16, {0x48, 0x8b, 0x42, 0x20, 0x45, 0x33, 0xc0, 0x48, 0x85, 0xc0, 0x41, 0x0f, 0x95, 0xc0, 0x4c, 0x03}},
    {RVA_EX_LOCAL, 16, {0x40, 0x53, 0x48, 0x83, 0xec, 0x20, 0x48, 0x8b, 0x42, 0x20, 0x45, 0x33, 0xc9, 0x48, 0x85, 0xc0}},
    {RVA_EX_PLAYER, 16, {0x40, 0x53, 0x48, 0x83, 0xec, 0x20, 0x48, 0x8b, 0x42, 0x20, 0x45, 0x33, 0xc9, 0x48, 0x85, 0xc0}},
    {RVA_EX_SELECT, 16, {0x48, 0x89, 0x5c, 0x24, 0x18, 0x48, 0x89, 0x74, 0x24, 0x20, 0x57, 0x48, 0x83, 0xec, 0x20, 0x33}},
    {RVA_FILM, 16, {0x48, 0x89, 0x5c, 0x24, 0x08, 0x48, 0x89, 0x74, 0x24, 0x10, 0x57, 0x48, 0x83, 0xec, 0x20, 0x48}},
    {RVA_BACK, 16, {0x48, 0x89, 0x5c, 0x24, 0x08, 0x48, 0x89, 0x6c, 0x24, 0x10, 0x48, 0x89, 0x74, 0x24, 0x18, 0x57}},
    {RVA_USE_ITEM, 16, {0x48, 0x89, 0x5c, 0x24, 0x08, 0x57, 0x48, 0x83, 0xec, 0x20, 0x48, 0x8b, 0x01, 0x48, 0x8b, 0xf9}},
    {RVA_REMOVE_ITEM, 16, {0x48, 0x89, 0x5c, 0x24, 0x08, 0x57, 0x48, 0x83, 0xec, 0x20, 0x48, 0x8b, 0x01, 0x48, 0x8b, 0xf9}},
    {RVA_SOUND_ON, 16, {0x40, 0x55, 0x53, 0x56, 0x41, 0x54, 0x41, 0x56, 0x41, 0x57, 0x48, 0x8d, 0xac, 0x24, 0xf8, 0xfe}},
    {RVA_SOUND_AT, 16, {0x48, 0x85, 0xd2, 0x0f, 0x84, 0xe0, 0x02, 0x00, 0x00, 0x4c, 0x89, 0x44, 0x24, 0x18, 0x56, 0x41}},
    {RVA_TOP_WIDGET, 16, {0x40, 0x53, 0x48, 0x83, 0xec, 0x20, 0x48, 0x8b, 0xd9, 0xe8, 0x62, 0x00, 0x00, 0x00, 0x85, 0xc0}},
};

static int install(void) {
    if (g_status)
        return g_status;
    g_base = (u8 *)GetModuleHandleW(0);
    IMAGE_NT_HEADERS64 *nt = (void *)(g_base + ((IMAGE_DOS_HEADER *)g_base)->e_lfanew);
    if (nt->OptionalHeader.SizeOfImage < 0x7000000)
        return g_status = -100;
    for (int i = 0; i < (int)(sizeof SITES / sizeof *SITES); i++)
        if (memcmp(g_base + SITES[i].rva, SITES[i].b, SITES[i].n))
            return g_status = -(i + 1);
    if (!(g_code = alloc_near_game()))
        return g_status = -101;
    ue_free = (fnFree)(g_base + RVA_FREE);
    ue_fstring = (fnFString)(g_base + RVA_FSTRING);
    o_progress = trampoline(g_base + RVA_PROGRESS, 5);
    hook(g_base + RVA_PROGRESS, h_progress);
    o_restart = trampoline(g_base + RVA_RESTART, 6);
    hook(g_base + RVA_RESTART, h_restart);
    o_char = trampoline(g_base + RVA_EX_CHAR, 5);
    hook(g_base + RVA_EX_CHAR, h_char);
    o_pc = trampoline(g_base + RVA_EX_PC, 5);
    hook(g_base + RVA_EX_PC, h_pc);
    o_pawn = trampoline(g_base + RVA_EX_PAWN, 5);
    hook(g_base + RVA_EX_PAWN, h_pawn);
    ue_textstr = (fnTextStr)(g_base + RVA_TEXTSTR);
    ue_charpc = (fnCharPC)(g_base + RVA_CHAR_PC);
    o_die = trampoline(g_base + RVA_DIE, 5);
    hook(g_base + RVA_DIE, h_die);
    o_damage = trampoline(g_base + RVA_DAMAGE, 5);
    hook(g_base + RVA_DAMAGE, h_damage);
    o_destroy = trampoline(g_base + RVA_EX_DESTROY, 7);
    hook(g_base + RVA_EX_DESTROY, h_destroy);
    o_local = trampoline(g_base + RVA_EX_LOCAL, 6);
    hook(g_base + RVA_EX_LOCAL, h_local);
    o_player = trampoline(g_base + RVA_EX_PLAYER, 6);
    hook(g_base + RVA_EX_PLAYER, h_player);
    o_select = trampoline(g_base + RVA_EX_SELECT, 5);
    hook(g_base + RVA_EX_SELECT, h_select);
    ue_top_widget = (fnTop)(g_base + RVA_TOP_WIDGET);
    o_film = trampoline(g_base + RVA_FILM, 5);
    hook(g_base + RVA_FILM, h_film);
    o_back = trampoline(g_base + RVA_BACK, 5);
    hook(g_base + RVA_BACK, h_back);
    o_use = trampoline(g_base + RVA_USE_ITEM, 5);
    hook(g_base + RVA_USE_ITEM, h_use);
    o_remove = trampoline(g_base + RVA_REMOVE_ITEM, 5);
    hook(g_base + RVA_REMOVE_ITEM, h_remove);
    o_sound_on = trampoline(g_base + RVA_SOUND_ON, 6);
    hook(g_base + RVA_SOUND_ON, h_sound_on);
    /* the function starts with test+je for a null sound; h_sound_at already checks that, so skip both */
    {
        u8 *t = alloc_code(14);
        write_jump(t, g_base + RVA_SOUND_AT + 9);
        o_sound_at = (fnSoundAt)t;
    }
    hook(g_base + RVA_SOUND_AT, h_sound_at);
    /* movss xmm0, [10.0]: point it to our own variable instead */
    {
        g_loading_seconds = (float *)alloc_code(4);
        *g_loading_seconds = 10.0f;
        int rel = (int)((u8 *)g_loading_seconds - (g_base + RVA_MINSHOW + 8));
        write_code(g_base + RVA_MINSHOW + 4, (u8 *)&rel, 4);
    }
    o_text[0] = trampoline(g_base + RVA_NOTICE, 6);
    hook(g_base + RVA_NOTICE, h_notice);
    o_text[1] = trampoline(g_base + RVA_GOAL, 6);
    hook(g_base + RVA_GOAL, h_goal);
    o_text[2] = trampoline(g_base + RVA_DIALOGUE, 6);
    hook(g_base + RVA_DIALOGUE, h_dialogue);
    /* starts with test+je for a null controller; h_gameover already checks that, so skip both */
    {
        u8 *t = alloc_code(14);
        write_jump(t, g_base + RVA_GAMEOVER + 9);
        o_gameover = (fnGameOver)t;
    }
    hook(g_base + RVA_GAMEOVER, h_gameover);
    /* at zero sanity a server kills the pawn outright; always use the game over path instead */
    {
        u8 nop[2] = {0x90, 0x90};
        write_code(g_base + RVA_SANITY_JNE, nop, 2);
    }
    return g_status = 1;
}

/* ---- Accessing live objects ---- */
static int readable(void *p, size_t n) {
    MEMORY_BASIC_INFORMATION m;
    if (!p || !VirtualQuery(p, &m, sizeof m) || m.State != MEM_COMMIT || (m.Protect & (PAGE_NOACCESS | PAGE_GUARD)))
        return 0;
    return (u8 *)p + n <= (u8 *)m.BaseAddress + m.RegionSize;
}

/* The flag of a Blueprint "do once" node is stored in the persistent event graph frame: *(obj + frame_off) + var_off */
static int set_frame_flag(u8 *obj, i64 frame_off, i64 var_off, u8 v) {
    if (frame_off <= 0 || var_off < 0 || !readable(obj + frame_off, 8))
        return -1;
    u8 *f = *(u8 **)(obj + frame_off);
    if (!readable(f + var_off, 1) || f[var_off] > 1)
        return -2;
    int old = f[var_off];
    f[var_off] = v;
    return old;
}

/*
 * EffectsComponent keeps a raw pointer to the owner's post-process component (+0x100). The character Blueprint destroys that
 * component for remote players, so the next glitch effect after a garbage collection would read freed memory.
 */
static i64 drop_effects_target(u8 *comp) {
    if (!readable(comp + 0x100, 8))
        return -1;
    i64 old = *(i64 *)(comp + 0x100);
    *(i64 *)(comp + 0x100) = 0;
    return old;
}

/*
 * Client timestamp of a player's last movement in milliseconds, or -1. The server keeps it in the prediction data of the movement
 * component (+0x7a8, CurrentClientTimeStamp at +0x98).
 */
static i64 client_clock(u8 *movement) {
    if (!readable(movement + 0x7a8, 8))
        return -1;
    u8 *server_data = *(u8 **)(movement + 0x7a8);
    if (!readable(server_data + 0x98, 4))
        return -1;
    float seconds = *(float *)(server_data + 0x98);
    return seconds > 0.0f && seconds < 1e6f ? (i64)(seconds * 1000.0) : -1;
}

/* ---- Steam friends and invites, through the steam_api64.dll that the game has already loaded ---- */
typedef struct {
    u64 game;
    unsigned ip;
    unsigned short port, query;
    u64 lobby;
} FriendGame;

typedef struct {
    u64 id;
    int state;
    unsigned app;
} Friend;

static struct {
    void *friends, *user;
    int (*count)(void *, int);
    u64 (*by_index)(void *, int, int);
    const char *(*name)(void *, u64);
    int (*state)(void *, u64);
    int (*game)(void *, u64, FriendGame *);
    const char *(*rich)(void *, u64, const char *);
    void (*ask_rich)(void *, u64);
    int (*set_rich)(void *, const char *, const char *);
    int (*invite)(void *, u64, const char *);
    void (*overlay)(void *, const char *);
    u64 (*my_id)(void *);
    void (*reg)(void *, int);
} steam;

static Friend g_friends[512];
static int g_friend_count;
static char g_text_out[1024];

static int set_text_out(const char *t) {
    int n = t ? (int)strlen(t) : 0;
    if (n > 1000)
        n = 1000;
    memset(g_text_out, 0, sizeof g_text_out);
    if (n)
        memcpy(g_text_out, t, n);
    return n;
}

/* A friend accepted an invite or used "Join Game". Steam calls this on the game's online thread. */
static char g_invite[256];
static volatile LONG g_invite_state;

static void on_join(void *data) {
    if (InterlockedCompareExchange(&g_invite_state, 1, 0) == 0) {
        memcpy(g_invite, (char *)data + 8, 255);
        g_invite[255] = 0;
        InterlockedExchange(&g_invite_state, 2);
    }
}

static void callback_run_result(void *self, void *data, char failed, u64 call) {
    (void)self;
    (void)failed;
    (void)call;
    on_join(data);
}

static void callback_run(void *self, void *data) {
    (void)self;
    on_join(data);
}

static int callback_size(void *self) {
    (void)self;
    return 264;
}

static void *g_callback_vtable[3] = {callback_run_result, callback_run, callback_size}; /* MSVC orders overloads in reverse */

static struct {
    void *vt;
    u8 flags;
    int id;
    u64 pad[2];
} g_callback = {g_callback_vtable, 0, 0, {0, 0}};

static int steam_init(void) {
    if (steam.friends)
        return 1;
    HMODULE h = GetModuleHandleA("steam_api64.dll");
    if (!h)
        return -1;
    void *(*f)(void) = (void *)GetProcAddress(h, "SteamAPI_SteamFriends_v017");
    void *(*u)(void) = (void *)GetProcAddress(h, "SteamAPI_SteamUser_v021");
    if (!f || !u)
        return -2;

    struct {
        void **p;
        const char *n;
    } t[] = {{(void **)&steam.count, "SteamAPI_ISteamFriends_GetFriendCount"},
             {(void **)&steam.by_index, "SteamAPI_ISteamFriends_GetFriendByIndex"},
             {(void **)&steam.name, "SteamAPI_ISteamFriends_GetFriendPersonaName"},
             {(void **)&steam.state, "SteamAPI_ISteamFriends_GetFriendPersonaState"},
             {(void **)&steam.game, "SteamAPI_ISteamFriends_GetFriendGamePlayed"},
             {(void **)&steam.rich, "SteamAPI_ISteamFriends_GetFriendRichPresence"},
             {(void **)&steam.ask_rich, "SteamAPI_ISteamFriends_RequestFriendRichPresence"},
             {(void **)&steam.set_rich, "SteamAPI_ISteamFriends_SetRichPresence"},
             {(void **)&steam.invite, "SteamAPI_ISteamFriends_InviteUserToGame"},
             {(void **)&steam.overlay, "SteamAPI_ISteamFriends_ActivateGameOverlayInviteDialogConnectString"},
             {(void **)&steam.my_id, "SteamAPI_ISteamUser_GetSteamID"},
             {(void **)&steam.reg, "SteamAPI_RegisterCallback"}};

    for (int i = 0; i < (int)(sizeof t / sizeof *t); i++)
        if (!(*t[i].p = (void *)GetProcAddress(h, t[i].n)))
            return -10 - i;
    void *F = f(), *U = u();
    if (!F || !U)
        return -3;
    steam.user = U;
    steam.reg(&g_callback, 337); /* GameRichPresenceJoinRequested_t */
    steam.friends = F;
    return 1;
}

static int steam_refresh(void) {
    if (!steam.friends)
        return 0;
    int n = steam.count(steam.friends, 4);
    g_friend_count = 0;
    for (int i = 0; i < n && g_friend_count < 512; i++) {
        Friend *f = &g_friends[g_friend_count];
        FriendGame g = {0};
        f->id = steam.by_index(steam.friends, i, 4);
        f->state = steam.state(steam.friends, f->id);
        f->app = 0;
        if (!f->state)
            continue; /* offline */
        if ((u8)steam.game(steam.friends, f->id, &g))
            f->app = (unsigned)(g.game & 0xffffff);
        g_friend_count++;
    }
    return g_friend_count;
}

static const char *string_arg(lua_State *L, int i) {
    const char *t = i <= lua_gettop(L) && lua_type(L, i) == 4 ? lua_tolstring(L, i, 0) : 0;
    return t ? t : "";
}

/* Commands. Keep in sync with core.lua, steam.lua and lobby.lua. */
enum {
    OP_INSTALL = 0,
    OP_MODE = 1,
    OP_POLL = 2,
    OP_LOAD_LEVEL = 3,
    OP_CLEAR_REDIRECTS = 4,
    OP_REDIRECT = 5,
    OP_STATS = 6,
    OP_FALLBACK_PLAYER = 8,
    OP_FRAME_FLAG = 9,
    OP_DROP_EFFECTS = 10,
    OP_FOCUSED = 11,
    OP_TEXT = 12,
    OP_TEAM = 13,
    OP_KEEP = 14,
    OP_LOADING = 16,
    OP_CLIENT_CLOCK = 17,
    OP_ZONE = 18,
    OP_OWN_PAWN = 19,
    OP_STEAM_INIT = 20,
    OP_STEAM_REFRESH = 21,
    OP_STEAM_FRIEND = 22,
    OP_STEAM_RICH = 23,
    OP_STEAM_SET_RICH = 24,
    OP_STEAM_INVITE = 25,
    OP_STEAM_OVERLAY = 26,
    OP_STEAM_JOINED = 27,
    OP_STEAM_TEXT = 28,
    OP_STEAM_COMMAND_LINE = 29,
    OP_STEAM_ASK = 31,
    OP_NET_OPEN = 40,
    OP_NET_CLOSE = 41,
    OP_NET_SEND = 42,
    OP_NET_RECEIVE = 43,
    OP_NET_RESOLVE = 44,
    OP_NET_RESOLVED = 45,
    OP_FILM_GATE = 46,
    OP_FILM_WIDGET = 47,
    OP_MICROSECONDS = 48,
    OP_TUNNEL = 49,
    OP_TUNNEL_COUNTS = 50,
    OP_SOUNDS = 51,
    OP_MATES = 52,
    OP_CO_OP_COUNTS = 53,
    OP_SWAP_POINTER = 54,
};

/* ---- Lua entry point: coop(op, ...) -> up to 5 integers ---- */
static i64 int_arg(lua_State *L, int i) {
    return i <= lua_gettop(L) ? (i64)lua_tointegerx(L, i, 0) : 0;
}

__declspec(dllexport) int coop(lua_State *L) {
    i64 op = int_arg(L, 1);
    switch (op) {
    case OP_INSTALL:
        lua_pushinteger(L, install());
        lua_pushinteger(L, (i64)GetCurrentProcessId());
        return 2;
    case OP_MODE:
        g_mode = (int)int_arg(L, 2);
        if (!g_mode) {
            memset(g_redirects, 0, sizeof g_redirects);
            g_redirect_count = 0;
            g_fallback_player = 0;
        }
        return 0;
    case OP_POLL: {
        if (g_queue_head == g_queue_tail) {
            lua_pushinteger(L, 0);
            return 1;
        }
        i64 *e = g_queue[g_queue_head++ % QUEUE_SIZE];
        for (int i = 0; i < 5; i++)
            lua_pushinteger(L, e[i]);
        return 5;
    }
    case OP_LOAD_LEVEL: { /* world, level, absolute, completed, listen: calls the original ProgressToLevel */
        if (g_status != 1 || !int_arg(L, 2) || !int_arg(L, 3)) {
            lua_pushinteger(L, 0);
            return 1;
        }
        FString s;
        ue_fstring(&s, int_arg(L, 6) ? "listen" : "");
        g_replay++;
        o_progress((void *)int_arg(L, 2), (void *)int_arg(L, 3), (u8)int_arg(L, 4), &s, (u8)int_arg(L, 5));
        g_replay--;
        lua_pushinteger(L, 1);
        return 1;
    }
    case OP_CLEAR_REDIRECTS:
        memset(g_redirects, 0, sizeof g_redirects);
        g_redirect_count = 0;
        return 0;
    case OP_REDIRECT:
        if (int_arg(L, 2))
            add_redirect((void *)int_arg(L, 2), (void *)int_arg(L, 3), (void *)int_arg(L, 4));
        return 0;
    case OP_STATS:
        lua_pushinteger(L, g_mode);
        lua_pushinteger(L, g_redirect_count);
        lua_pushinteger(L, g_redirect_hits);
        lua_pushinteger(L, g_dropped);
        lua_pushinteger(L, g_fallback_hits);
        return 5;
    case OP_FALLBACK_PLAYER:
        g_fallback_player = (void *)int_arg(L, 2);
        return 0;
    case OP_FRAME_FLAG:
        lua_pushinteger(L, set_frame_flag((u8 *)int_arg(L, 2), int_arg(L, 3), int_arg(L, 4), (u8)int_arg(L, 5)));
        return 1;
    case OP_DROP_EFFECTS:
        lua_pushinteger(L, drop_effects_target((u8 *)int_arg(L, 2)));
        return 1;
    case OP_FOCUSED: { /* is this game window in the foreground? */
        DWORD p = 0;
        HWND w = GetForegroundWindow();
        if (w)
            GetWindowThreadProcessId(w, &p);
        lua_pushinteger(L, p == GetCurrentProcessId());
        return 1;
    }
    case OP_TEXT: { /* index, offset -> 32 bytes of a stored text as four integers */
        i64 v[4] = {0}, i = int_arg(L, 2), o = int_arg(L, 3);
        if (i >= 0 && i < TEXT_SLOTS && o >= 0 && o + 32 <= 512)
            memcpy(v, g_texts[i] + o, 32);
        for (int k = 0; k < 4; k++)
            lua_pushinteger(L, v[k]);
        return 4;
    }
    case OP_TEAM:
        for (int i = 0; i < 4; i++)
            g_team[i] = (void *)int_arg(L, 2 + i);
        lua_pushinteger(L, g_blocked_damage);
        return 1;
    case OP_KEEP:
        if (!int_arg(L, 2))
            g_protected_count = 0;
        else if (g_protected_count < 64)
            g_protected[g_protected_count++] = (void *)int_arg(L, 2);
        lua_pushinteger(L, g_protected_count);
        return 1;
    case OP_LOADING:
        if (g_loading_seconds)
            *g_loading_seconds = (float)int_arg(L, 2) / 1000.0f;
        return 0;
    case OP_CLIENT_CLOCK:
        lua_pushinteger(L, client_clock((u8 *)int_arg(L, 2)));
        return 1;
    case OP_ZONE: /* kind, object; kind 0 = remove all */
        if (!int_arg(L, 2)) {
            memset(g_zones, 0, sizeof g_zones);
            g_zone_count = 0;
        } else
            zone_add((void *)int_arg(L, 3), (int)int_arg(L, 2));
        lua_pushinteger(L, g_zone_count);
        return 1;
    case OP_OWN_PAWN:
        g_own_pawn = (void *)int_arg(L, 2);
        return 0;
    case OP_STEAM_INIT: {
        int k = steam_init();
        lua_pushinteger(L, k);
        lua_pushinteger(L, k == 1 ? (i64)steam.my_id(steam.user) : 0);
        return 2;
    }
    case OP_STEAM_REFRESH:
        lua_pushinteger(L, steam_refresh());
        return 1;
    case OP_STEAM_FRIEND: { /* index -> id, online state, app being played, length of the name */
        i64 i = int_arg(L, 2);
        if (!steam.friends || i < 0 || i >= g_friend_count)
            return 0;
        lua_pushinteger(L, (i64)g_friends[i].id);
        lua_pushinteger(L, g_friends[i].state);
        lua_pushinteger(L, g_friends[i].app);
        lua_pushinteger(L, set_text_out(steam.name(steam.friends, g_friends[i].id)));
        return 4;
    }
    case OP_STEAM_RICH:
        lua_pushinteger(L, steam.friends ? set_text_out(steam.rich(steam.friends, (u64)int_arg(L, 2), string_arg(L, 3))) : 0);
        return 1;
    case OP_STEAM_SET_RICH:
        lua_pushinteger(L, steam.friends ? (u8)steam.set_rich(steam.friends, string_arg(L, 2), string_arg(L, 3)) : 0);
        return 1;
    case OP_STEAM_INVITE:
        lua_pushinteger(L, steam.friends ? (u8)steam.invite(steam.friends, (u64)int_arg(L, 2), string_arg(L, 3)) : 0);
        return 1;
    case OP_STEAM_OVERLAY:
        if (steam.friends)
            steam.overlay(steam.friends, string_arg(L, 2));
        return 0;
    case OP_STEAM_JOINED: { /* -> length of an accepted invite, or 0 */
        int n = 0;
        if (g_invite_state == 2) {
            n = set_text_out(g_invite);
            InterlockedExchange(&g_invite_state, 0);
        }
        lua_pushinteger(L, n);
        return 1;
    }
    case OP_STEAM_TEXT: {
        i64 v[4] = {0}, o = int_arg(L, 2);
        if (o >= 0 && o + 32 <= (i64)sizeof g_text_out)
            memcpy(v, g_text_out + o, 32);
        for (int k = 0; k < 4; k++)
            lua_pushinteger(L, v[k]);
        return 4;
    }
    case OP_STEAM_COMMAND_LINE: { /* -> length of the invite on the command line, if Steam started the game from one */
        const char *c = GetCommandLineA(), *p = c ? strstr(c, "slendercoop=") : 0;
        char b[256] = {0};
        if (p)
            for (int k = 0; k < 255 && p[k] && p[k] != ' ' && p[k] != '"'; k++)
                b[k] = p[k];
        lua_pushinteger(L, set_text_out(b));
        return 1;
    }
    case OP_STEAM_ASK:
        if (steam.friends)
            steam.ask_rich(steam.friends, (u64)int_arg(L, 2));
        return 0;
    case OP_FILM_GATE: /* milliseconds to stay closed, 0 = open -> number of requests since the last call */
        g_gate_until = int_arg(L, 2) > 0 ? GetTickCount64() + (u64)int_arg(L, 2) : 0;
        lua_pushinteger(L, g_gate_asked);
        g_gate_asked = 0;
        return 1;
    case OP_FILM_WIDGET:
        g_film = (void *)int_arg(L, 2);
        return 0;
    case OP_MICROSECONDS: {
        static LARGE_INTEGER per_second;
        LARGE_INTEGER now;
        if (!per_second.QuadPart)
            QueryPerformanceFrequency(&per_second);
        QueryPerformanceCounter(&now);
        lua_pushinteger(L, now.QuadPart / per_second.QuadPart * 1000000 +
                               now.QuadPart % per_second.QuadPart * 1000000 / per_second.QuadPart);
        return 1;
    }
    case OP_TUNNEL: /* mode, Steam id of the host; see net.h */
        lua_pushinteger(L, net_tunnel((int)int_arg(L, 2), int_arg(L, 3)));
        return 1;
    case OP_TUNNEL_COUNTS: {
        int64_t sent, received;
        net_tunnel_counts(&sent, &received);
        lua_pushinteger(L, sent);
        lua_pushinteger(L, received);
        return 2;
    }
    case OP_SOUNDS: /* attenuation for pawns, attenuation for sounds near them, max. distance */
        g_pawn_attenuation = (void *)int_arg(L, 2);
        g_nearby_attenuation = (void *)int_arg(L, 3);
        g_nearby_distance = (double)int_arg(L, 4);
        return 0;
    case OP_MATES: /* pawns of the other players */
        for (int i = 0; i < 3; i++)
            g_teammates[i] = (void *)int_arg(L, i + 2);
        return 0;
    case OP_SWAP_POINTER: { /* object, offset, expected, new -> 1 if the expected value was there */
        i64 *at = (i64 *)(int_arg(L, 2) + int_arg(L, 3));
        int same = int_arg(L, 2) && int_arg(L, 3) > 0 && readable(at, 8) && *at == int_arg(L, 4);
        if (same)
            *at = int_arg(L, 5);
        lua_pushinteger(L, same);
        return 1;
    }
    case OP_CO_OP_COUNTS: /* -> sounds changed (by pawns, near pawns), item messages held back */
        lua_pushinteger(L, g_sounds_changed[0]);
        lua_pushinteger(L, g_sounds_changed[1]);
        lua_pushinteger(L, g_item_messages_dropped);
        return 3;
    case OP_NET_OPEN:
        lua_pushinteger(L, net_open((int)int_arg(L, 2), (int)int_arg(L, 3)));
        return 1;
    case OP_NET_CLOSE:
        net_close();
        return 0;
    case OP_NET_SEND:
        lua_pushinteger(L, net_send(int_arg(L, 2), string_arg(L, 3)));
        return 1;
    case OP_NET_RECEIVE: { /* -> sender, length; the text is read with OP_STEAM_TEXT */
        char text[NET_MAX_TEXT + 1];
        int64_t peer = 0;
        if (net_receive(&peer, text) < 1)
            return 0;
        lua_pushinteger(L, peer);
        lua_pushinteger(L, set_text_out(text));
        return 2;
    }
    case OP_NET_RESOLVE:
        net_resolve(string_arg(L, 2));
        return 0;
    case OP_NET_RESOLVED:
        lua_pushinteger(L, net_resolved());
        return 1;
    }
    return 0;
}

BOOL WINAPI DllMain(HINSTANCE h, DWORD r, LPVOID p) {
    (void)h;
    (void)r;
    (void)p;
    return TRUE;
}

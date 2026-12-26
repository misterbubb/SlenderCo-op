/*
 * Lobby connection and Steam tunnel
 *
 * The game's main menu can't host players, so the lobby doesn't use Unreal's networking. Players exchange single lines of text as
 * datagrams, over UDP (NET_IP) or Steam's peer-to-peer messages (NET_STEAM), or both. Delivery isn't guaranteed; lobby.lua keeps
 * sending its complete state, so lost messages don't matter.
 *
 * A peer is a 64-bit number: IPv4 address * 65536 + port, or a Steam id, which is always larger.
 *
 * The second half of this file tunnels the game connection itself through Steam.
 */
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <string.h>
#include "net.h"

enum { CHANNEL = 5377, TUNNEL_CHANNEL = 5378 }; /* the game uses the low Steam channels itself */

static volatile int g_kinds; /* NET_IP and NET_STEAM, combined */

static int is_steam(int64_t peer) {
    return (peer >> 48) != 0;
}

/* ---- UDP ---- */
static SOCKET g_socket = INVALID_SOCKET;

static int winsock_start(void) {
    static int started;
    WSADATA data;
    if (!started && WSAStartup(MAKEWORD(2, 2), &data) == 0)
        started = 1;
    return started;
}

static int ip_open(int port) {
    struct sockaddr_in a = {0};
    u_long nonblocking = 1;
    BOOL alone = TRUE;
    int error;
    if (!winsock_start())
        return -1;
    g_socket = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (g_socket == INVALID_SOCKET)
        return -WSAGetLastError();
    a.sin_family = AF_INET;
    a.sin_port = htons((u_short)port);
    a.sin_addr.s_addr = htonl(INADDR_ANY);
    if (port) /* otherwise Windows lets two processes share the port and delivers messages to either */
        setsockopt(g_socket, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, (char *)&alone, sizeof alone);
    if (bind(g_socket, (struct sockaddr *)&a, sizeof a) == 0 && ioctlsocket(g_socket, FIONBIO, &nonblocking) == 0)
        return 1;
    error = WSAGetLastError();
    closesocket(g_socket);
    g_socket = INVALID_SOCKET;
    return error ? -error : -1;
}

static int ip_send(int64_t peer, const char *text, int length) {
    struct sockaddr_in a = {0};
    a.sin_family = AF_INET;
    a.sin_port = htons((u_short)(peer & 0xffff));
    a.sin_addr.s_addr = htonl((u_long)(peer >> 16));
    return sendto(g_socket, text, length, 0, (struct sockaddr *)&a, sizeof a) == length;
}

static int ip_receive(int64_t *peer, char *text) {
    for (int tries = 0; tries < 16; tries++) {
        struct sockaddr_in a;
        int size = sizeof a, n = recvfrom(g_socket, text, NET_MAX_TEXT, 0, (struct sockaddr *)&a, &size);
        if (n > 0) {
            *peer = ((int64_t)ntohl(a.sin_addr.s_addr) << 16) | ntohs(a.sin_port);
            return n;
        }
        if (n < 0 && WSAGetLastError() == WSAEWOULDBLOCK)
            return 0;
        /* empty, too long, or an ICMP error from an earlier send: try the next one */
    }
    return 0;
}

/* ---- Steam ---- */
#pragma pack(push, 1)

typedef struct {
    int type, size; /* 16 = Steam id, 8 bytes */

    union {
        uint64_t steam_id;
        char room[128];
    } u;
} Identity;

#pragma pack(pop)

typedef struct {
    void *data;
    int size;
    unsigned connection;
    Identity from;
    /* more fields follow, not needed here */
} Message;

static struct {
    void *messages;
    int (*send)(void *, const Identity *, const void *, unsigned, int, int);
    int (*receive)(void *, int, Message **, int);
    char (*accept)(void *, const Identity *);
    void (*release)(Message *);
    void (*reg)(void *, int);
} steam;

static Identity identity(uint64_t id) {
    Identity i;
    memset(&i, 0, sizeof i);
    i.type = 16;
    i.size = 8;
    i.u.steam_id = id;
    return i;
}

static int tunnel_wants(uint64_t steam_id);

/* Session request. Steam calls this on the game's online thread. Ignored unless a lobby or tunnel is open. */
static void on_request(void *data) {
    if (steam.messages && ((g_kinds & NET_STEAM) || tunnel_wants(((const Identity *)data)->u.steam_id)))
        steam.accept(steam.messages, (const Identity *)data);
}

static void callback_run_result(void *self, void *data, char failed, uint64_t call) {
    (void)self, (void)failed, (void)call;
    on_request(data);
}

static void callback_run(void *self, void *data) {
    (void)self;
    on_request(data);
}

static int callback_size(void *self) {
    (void)self;
    return (int)sizeof(Identity);
}

static void *g_vtable[3] = {callback_run_result, callback_run, callback_size};

static struct {
    void *vtable;
    unsigned char flags;
    int id;
    uint64_t room[2];
} g_callback = {g_vtable, 0, 0, {0, 0}};

static int steam_open(void) {
    HMODULE h = GetModuleHandleA("steam_api64.dll");
    void *(*get)(void);
    if (steam.messages)
        return 1;
    if (!h || !(get = (void *)GetProcAddress(h, "SteamAPI_SteamNetworkingMessages_SteamAPI_v002")))
        return -2;
    steam.send = (void *)GetProcAddress(h, "SteamAPI_ISteamNetworkingMessages_SendMessageToUser");
    steam.receive = (void *)GetProcAddress(h, "SteamAPI_ISteamNetworkingMessages_ReceiveMessagesOnChannel");
    steam.accept = (void *)GetProcAddress(h, "SteamAPI_ISteamNetworkingMessages_AcceptSessionWithUser");
    steam.release = (void *)GetProcAddress(h, "SteamAPI_SteamNetworkingMessage_t_Release");
    steam.reg = (void *)GetProcAddress(h, "SteamAPI_RegisterCallback");
    if (!steam.send || !steam.receive || !steam.accept || !steam.release || !steam.reg)
        return -3;
    void *messages = get();
    if (!messages)
        return -4;
    steam.messages = messages;
    steam.reg(&g_callback, 1251); /* SteamNetworkingMessagesSessionRequest_t */
    return 1;
}

static int steam_send(int64_t peer, const char *text, int length) {
    Identity to = identity((uint64_t)peer);
    /* unreliable (0) | AutoRestartBrokenSession (32) */
    return steam.send(steam.messages, &to, text, (unsigned)length, 32, CHANNEL) == 1;
}

static int steam_receive(int64_t *peer, char *text) {
    Message *m = 0;
    int n = 0;
    if (steam.receive(steam.messages, CHANNEL, &m, 1) < 1 || !m)
        return 0;
    if (m->size > 0 && m->size <= NET_MAX_TEXT && m->from.type == 16) {
        n = m->size;
        memcpy(text, m->data, (size_t)n);
        *peer = (int64_t)m->from.u.steam_id;
    }
    steam.release(m);
    return n;
}

/* ---- Lobby messages ---- */
int net_open(int kind, int port) {
    if (kind != NET_STEAM && kind != NET_IP)
        return -1;
    if (g_kinds & kind)
        return 1;
    int result = kind == NET_STEAM ? steam_open() : ip_open(port);
    if (result != 1)
        return result;
    if (kind == NET_STEAM) { /* drop leftovers from an earlier lobby */
        char text[NET_MAX_TEXT + 1];
        int64_t peer;
        for (int i = 0; i < 500 && steam_receive(&peer, text); i++) {
        }
    }
    g_kinds |= kind;
    return 1;
}

void net_close(void) {
    if (g_socket != INVALID_SOCKET)
        closesocket(g_socket);
    g_socket = INVALID_SOCKET;
    /* Steam sessions time out by themselves. Closing them here would drop the last message. */
    g_kinds = 0;
}

int net_send(int64_t peer, const char *text) {
    int length = (int)strlen(text);
    if (!(g_kinds & (is_steam(peer) ? NET_STEAM : NET_IP)) || length < 1 || length > NET_MAX_TEXT)
        return 0;
    return is_steam(peer) ? steam_send(peer, text, length) : ip_send(peer, text, length);
}

int net_receive(int64_t *peer, char *text) {
    int n = g_kinds & NET_STEAM ? steam_receive(peer, text) : 0;
    if (!n && (g_kinds & NET_IP))
        n = ip_receive(peer, text);
    text[n] = 0;
    return n;
}

/*
 * ---- Steam tunnel ----
 *
 * The game's own Steam connection doesn't work for this, but its regular UDP connection does. So the game always uses UDP, and
 * between Steam friends the packets travel inside Steam messages:
 *
 *     client's game <-UDP, local-> client's helper <-Steam-> host's helper <-UDP, local-> host's game
 *
 * Every message starts with the two-byte UDP port of the client's game. The game uses a new port for every connection attempt,
 * and the host must be able to tell them apart. On the host every flow has its own socket, so each client has a unique address.
 *
 * A separate thread does the work, so packets keep flowing while the game is loading.
 */
enum { FLOWS = 24, PACKET = 2048, IDLE_MS = 90000 };

typedef struct {
    uint64_t peer;       /* 0 = unused */
    unsigned short port; /* port of the client's game */
    SOCKET socket;       /* host only */
    ULONGLONG used;
} Flow;

static Flow g_flow[FLOWS];
static CRITICAL_SECTION g_lock;
static HANDLE g_thread;
static volatile int g_tunnel;                  /* TUNNEL_OFF, TUNNEL_HOST or TUNNEL_GUEST */
static volatile uint64_t g_tunnel_host;        /* client: Steam id of the host */
static SOCKET g_local_socket = INVALID_SOCKET; /* client: the local socket the game connects to */
static int g_local_port;
static volatile LONG64 g_sent, g_received;

static int tunnel_wants(uint64_t steam_id) {
    return g_tunnel == TUNNEL_HOST || (g_tunnel == TUNNEL_GUEST && steam_id == g_tunnel_host);
}

static struct sockaddr_in loopback(int port) {
    struct sockaddr_in a = {0};
    a.sin_family = AF_INET;
    a.sin_port = htons((u_short)port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    return a;
}

static SOCKET local_socket(void) {
    struct sockaddr_in any = loopback(0);
    u_long nonblocking = 1;
    int room = 1 << 20;
    SOCKET s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (s == INVALID_SOCKET)
        return s;
    setsockopt(s, SOL_SOCKET, SO_RCVBUF, (char *)&room, sizeof room);
    if (bind(s, (struct sockaddr *)&any, sizeof any) == 0 && ioctlsocket(s, FIONBIO, &nonblocking) == 0)
        return s;
    closesocket(s);
    return INVALID_SOCKET;
}

static void end_flow(Flow *f) {
    if (f->peer && f->socket != INVALID_SOCKET)
        closesocket(f->socket);
    f->peer = 0;
    f->socket = INVALID_SOCKET;
}

/* Finds the flow for a peer and port, or creates one if `make` is set. If all are in use, the least recently used one is
 * replaced. */
static Flow *flow_of(uint64_t peer, unsigned short port, int make) {
    Flow *best = 0;
    for (int i = 0; i < FLOWS; i++)
        if (g_flow[i].peer == peer && g_flow[i].port == port)
            return &g_flow[i];
    if (!make)
        return 0;
    for (int i = 0; i < FLOWS; i++) {
        if (!g_flow[i].peer) {
            best = &g_flow[i];
            break;
        }
        if (!best || g_flow[i].used < best->used)
            best = &g_flow[i];
    }
    end_flow(best);
    if (g_tunnel == TUNNEL_HOST) {
        best->socket = local_socket();
        if (best->socket == INVALID_SOCKET)
            return 0;
    }
    best->peer = peer;
    best->port = port;
    best->used = GetTickCount64();
    return best;
}

static void send_to_steam(uint64_t peer, unsigned short port, char *packet, int length) {
    Identity to = identity(peer);
    packet[0] = (char)(port & 0xff);
    packet[1] = (char)(port >> 8);
    /* NoNagle (1) | AutoRestartBrokenSession (32) */
    if (steam.send(steam.messages, &to, packet, (unsigned)length + 2, 1 | 32, TUNNEL_CHANNEL) == 1)
        g_sent++;
}

static void forward_from_game(void) {
    char packet[PACKET + 2];
    struct sockaddr_in a;
    if (g_tunnel == TUNNEL_GUEST) {
        for (int i = 0; i < 256; i++) {
            int size = sizeof a, n = recvfrom(g_local_socket, packet + 2, PACKET, 0, (struct sockaddr *)&a, &size);
            if (n > 0) {
                Flow *f = flow_of(g_tunnel_host, ntohs(a.sin_port), 1);
                if (f) {
                    f->used = GetTickCount64();
                    send_to_steam(f->peer, f->port, packet, n);
                }
            } else if (n < 0 && WSAGetLastError() == WSAEWOULDBLOCK)
                return;
        }
        return;
    }
    for (int k = 0; k < FLOWS; k++) {
        for (int i = 0; g_flow[k].peer && i < 256; i++) {
            int size = sizeof a, n = recvfrom(g_flow[k].socket, packet + 2, PACKET, 0, (struct sockaddr *)&a, &size);
            if (n > 0 && ntohs(a.sin_port) == GAME_PORT)
                send_to_steam(g_flow[k].peer, g_flow[k].port, packet, n);
            else if (n < 0 && WSAGetLastError() == WSAEWOULDBLOCK)
                break;
            /* anything else: the game isn't listening right now */
        }
    }
}

static void forward_from_steam(void) {
    Message *m[32];
    int count;
    while ((count = steam.receive(steam.messages, TUNNEL_CHANNEL, m, 32)) > 0) {
        for (int i = 0; i < count; i++) {
            const unsigned char *data = m[i]->data;
            uint64_t from = m[i]->from.type == 16 ? m[i]->from.u.steam_id : 0;
            if (from && m[i]->size > 2 && m[i]->size <= PACKET + 2 && tunnel_wants(from)) {
                unsigned short port = (unsigned short)(data[0] | data[1] << 8);
                /* clients only accept ports their own game has used */
                Flow *f = flow_of(from, port, g_tunnel == TUNNEL_HOST);
                struct sockaddr_in to = loopback(g_tunnel == TUNNEL_HOST ? GAME_PORT : port);
                if (f) {
                    f->used = GetTickCount64();
                    sendto(g_tunnel == TUNNEL_HOST ? f->socket : g_local_socket, (const char *)data + 2, m[i]->size - 2, 0,
                           (struct sockaddr *)&to, sizeof to);
                    g_received++;
                }
            }
            steam.release(m[i]);
        }
    }
}

static DWORD WINAPI tunnel_thread(LPVOID unused) {
    (void)unused;
    for (;;) {
        if (g_tunnel == TUNNEL_OFF) {
            Sleep(20);
            continue;
        }
        EnterCriticalSection(&g_lock);
        if (g_tunnel != TUNNEL_OFF) {
            forward_from_steam();
            forward_from_game();
            ULONGLONG now =
                GetTickCount64(); /* take the time after handling the packets, or fresh flows would seem to be in the future */
            for (int i = 0; i < FLOWS; i++)
                if (g_flow[i].peer && now - g_flow[i].used > IDLE_MS)
                    end_flow(&g_flow[i]);
        }
        LeaveCriticalSection(&g_lock);
        Sleep(1);
    }
}

static void tunnel_reset(void) { /* call with the lock held */
    for (int i = 0; i < FLOWS; i++)
        end_flow(&g_flow[i]);
    if (g_local_socket != INVALID_SOCKET)
        closesocket(g_local_socket);
    g_local_socket = INVALID_SOCKET;
    g_local_port = 0;
    g_tunnel_host = 0;
    g_tunnel = TUNNEL_OFF;
}

int net_tunnel(int mode, int64_t host) {
    int result;
    if (mode == g_tunnel && (uint64_t)host == g_tunnel_host)
        return mode == TUNNEL_GUEST ? g_local_port : 1;
    if (!g_thread) {
        if (mode == TUNNEL_OFF)
            return 1;
        InitializeCriticalSection(&g_lock);
        for (int i = 0; i < FLOWS; i++)
            g_flow[i].socket = INVALID_SOCKET;
        if ((result = steam_open()) != 1)
            return result;
        if (!winsock_start())
            return -1;
        g_thread = CreateThread(0, 0, tunnel_thread, 0, 0, 0);
        if (!g_thread)
            return -5;
        SetThreadPriority(g_thread, THREAD_PRIORITY_ABOVE_NORMAL);
    }
    result = 1;
    EnterCriticalSection(&g_lock);
    tunnel_reset();
    if (mode == TUNNEL_GUEST) {
        struct sockaddr_in a;
        int size = sizeof a;
        g_local_socket = local_socket();
        if (g_local_socket != INVALID_SOCKET && getsockname(g_local_socket, (struct sockaddr *)&a, &size) == 0) {
            result = g_local_port = ntohs(a.sin_port);
            g_tunnel_host = (uint64_t)host;
        } else
            result = -6;
    }
    if (result > 0)
        g_tunnel = mode;
    LeaveCriticalSection(&g_lock);
    return result;
}

void net_tunnel_counts(int64_t *sent, int64_t *received) {
    *sent = InterlockedExchange64(&g_sent, 0);
    *received = InterlockedExchange64(&g_received, 0);
}

/* ---- Host name lookup ---- */
static char g_lookup_host[256];
static volatile LONG64 g_lookup_result;
static volatile LONG g_lookup_id; /* request counter, to ignore late answers to old requests */

static DWORD WINAPI lookup_thread(LPVOID number) {
    char host[256];
    struct addrinfo want = {0}, *found = 0;
    int64_t address = -1;
    memcpy(host, g_lookup_host, sizeof host);
    want.ai_family = AF_INET;
    want.ai_socktype = SOCK_DGRAM;
    if (getaddrinfo(host, 0, &want, &found) == 0 && found)
        address = ntohl(((struct sockaddr_in *)found->ai_addr)->sin_addr.s_addr);
    if (found)
        freeaddrinfo(found);
    if ((LONG)(intptr_t)number == g_lookup_id)
        InterlockedExchange64(&g_lookup_result, address > 0 ? address : -1);
    return 0;
}

void net_resolve(const char *host) {
    LONG number = InterlockedIncrement(&g_lookup_id);
    unsigned long plain = inet_addr(host);
    InterlockedExchange64(&g_lookup_result, 0);
    if (plain != INADDR_NONE && plain != 0) {
        InterlockedExchange64(&g_lookup_result, ntohl(plain));
        return;
    }
    strncpy(g_lookup_host, host, sizeof g_lookup_host - 1);
    HANDLE thread = winsock_start() ? CreateThread(0, 0, lookup_thread, (LPVOID)(intptr_t)number, 0, 0) : 0;
    if (thread)
        CloseHandle(thread);
    else
        InterlockedExchange64(&g_lookup_result, -1);
}

int64_t net_resolved(void) {
    return g_lookup_result;
}

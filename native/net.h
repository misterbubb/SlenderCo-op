/* Lobby messages between players in the main menu, and a tunnel for the game connection through Steam. See net.c. */
#ifndef NET_H
#define NET_H
#include <stdint.h>

enum { NET_IP = 1, NET_STEAM = 2 };

enum { NET_MAX_TEXT = 1000 };

int net_open(int kind, int port); /* returns 1 or a negative error; port 0 = any. IP and Steam can be open together */
void net_close(void);
int net_send(int64_t peer, const char *text);
int net_receive(int64_t *peer, char *text); /* returns the length, 0 = no message; `text` holds NET_MAX_TEXT + 1 bytes */

/*
 * Tunnels the game's packets through Steam. TUNNEL_GUEST returns the local UDP port that leads to the host's game, the other
 * modes return 1. Errors are negative.
 */
enum { TUNNEL_OFF, TUNNEL_HOST, TUNNEL_GUEST };

enum { GAME_PORT = 7777 };

int net_tunnel(int mode, int64_t host);
void net_tunnel_counts(int64_t *sent, int64_t *received); /* packets since the last call */

/* Resolves a host name in the background. */
void net_resolve(const char *host);
int64_t net_resolved(void); /* 0 = pending, -1 = failed, otherwise the address */

#endif

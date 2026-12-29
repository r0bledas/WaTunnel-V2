// WaProxyHook.m - Pure Objective-C / C LiveContainer tweak (zero Go/Rust runtime, zero signal conflicts).
//
// Phase 3b Universal Traffic Capture for iOS 17+ / LiveContainer Multitask (100% JIT-Less safe):
//   1. NSURLSessionConfiguration + WKWebsiteDataStore swizzling -> local HTTP/CONNECT proxy
//   2. JIT-Less Mach-O GOT symbol pointer rebinding (never patches executable __TEXT pages!):
//      - Uses LiveContainer's litehook_rebind_symbol if exported, else TPRO/VM_PROT_COPY-safe
//        __DATA/__DATA_CONST GOT scanner (scoped strictly to guest app & its embedded frameworks,
//        skipping /System/, /usr/lib/, LiveContainer, and WaProxyHook itself)
//      - getaddrinfo / freeaddrinfo: instant Fake-IP DNS pool (198.18.0.0/15) for 0 MB cellular DNS
//      - connect / connectx: transparent SOCKS5 (ATYP=0x03 domain or IPv4/IPv6) to 127.0.0.1:8080,
//        capturing C++ / Meta Proxygen / Fizz / Flutter / Chromium raw TCP sockets
//      - connect / connectx / sendto: block UDP 443 (ECONNREFUSED) so QUIC/HTTP3 falls back to TCP
//
// Configuration via NSUserDefaults (optional):
//   WaProxyEnabled     (BOOL, default YES)
//   WaProxyHookSockets (BOOL, default YES)
//   WaProxyHost        (NSString, default @"127.0.0.1")
//   WaProxyPort        (NSInteger, default 8080)

#import <Foundation/Foundation.h>
#import <CFNetwork/CFNetwork.h>
#import <WebKit/WebKit.h>
#import <Network/Network.h>
#import <objc/runtime.h>

#import <arpa/inet.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/getsect.h>
#import <mach-o/loader.h>
#import <netdb.h>
#import <netinet/in.h>
#import <pthread.h>
#import <stdbool.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>
#import <strings.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <sys/types.h>
#import <sys/uio.h>
#import <unistd.h>

#if __has_include(<ptrauth.h>)
#import <ptrauth.h>
#endif

// ---------------------------------------------------------------------------
// Config helpers (cached C primitives for lock-free/ObjC-free socket hooks)
// ---------------------------------------------------------------------------

static uint32_t gProxyIPv4Net = 0; // network byte order (default 127.0.0.1)
static uint16_t gProxyPortHost = 8080;
static BOOL gSocketHooksActive = NO;

static NSString *WaProxyHost(void) {
    NSString *h = [[NSUserDefaults standardUserDefaults] stringForKey:@"WaProxyHost"];
    return (h.length > 0) ? h : @"127.0.0.1";
}

static NSInteger WaProxyPort(void) {
    NSInteger p = [[NSUserDefaults standardUserDefaults] integerForKey:@"WaProxyPort"];
    return (p > 0 && p <= 65535) ? p : 8080;
}

static BOOL WaProxyEnabled(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:@"WaProxyEnabled"] == nil) {
        return YES;
    }
    return [ud boolForKey:@"WaProxyEnabled"];
}

static BOOL WaProxySocketsEnabled(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:@"WaProxyHookSockets"] == nil) {
        return YES;
    }
    return [ud boolForKey:@"WaProxyHookSockets"];
}

// ---------------------------------------------------------------------------
// Fake-IP DNS Table (198.18.0.1 .. 198.18.16.0, RFC 2544 benchmark space)
// ---------------------------------------------------------------------------

#define WA_FAKE_DNS_SLOTS 4096
#define WA_FAKE_HOST_MAX 256
#define WA_FAKE_NET_BASE 0xC6120000u // 198.18.0.0
#define WA_FAKE_NET_MASK 0xFFFE0000u // 198.18.0.0/15

static pthread_mutex_t gDnsMutex = PTHREAD_MUTEX_INITIALIZER;
static char gFakeHosts[WA_FAKE_DNS_SLOTS][WA_FAKE_HOST_MAX];
static uint32_t gFakeUsed = 0;
static uint32_t gFakeNext = 0;

static BOOL WaIsFakeIPv4Net(uint32_t ipNet) {
    uint32_t h = ntohl(ipNet);
    if ((h & WA_FAKE_NET_MASK) != WA_FAKE_NET_BASE) return NO;
    uint32_t idx = h & 0x0001FFFFu;
    return (idx >= 1 && idx <= WA_FAKE_DNS_SLOTS);
}

static uint32_t WaAllocFakeIPv4Net(const char *hostname) {
    if (!hostname || hostname[0] == '\0') return 0;
    pthread_mutex_lock(&gDnsMutex);
    uint32_t limit = gFakeUsed < WA_FAKE_DNS_SLOTS ? gFakeUsed : WA_FAKE_DNS_SLOTS;
    for (uint32_t i = 0; i < limit; i++) {
        if (gFakeHosts[i][0] != '\0' && strcasecmp(gFakeHosts[i], hostname) == 0) {
            uint32_t ip = htonl(WA_FAKE_NET_BASE | (i + 1));
            pthread_mutex_unlock(&gDnsMutex);
            return ip;
        }
    }
    uint32_t slot = gFakeNext % WA_FAKE_DNS_SLOTS;
    gFakeNext = (gFakeNext + 1) % WA_FAKE_DNS_SLOTS;
    if (gFakeUsed < WA_FAKE_DNS_SLOTS) gFakeUsed++;
    strlcpy(gFakeHosts[slot], hostname, WA_FAKE_HOST_MAX);
    uint32_t ip = htonl(WA_FAKE_NET_BASE | (slot + 1));
    pthread_mutex_unlock(&gDnsMutex);
    return ip;
}

static BOOL WaLookupFakeIPv4Net(uint32_t ipNet, char *outHost, size_t outSize) {
    if (!WaIsFakeIPv4Net(ipNet) || !outHost || outSize == 0) return NO;
    uint32_t idx = (ntohl(ipNet) & 0x0001FFFFu) - 1;
    pthread_mutex_lock(&gDnsMutex);
    BOOL ok = (gFakeHosts[idx][0] != '\0');
    if (ok) {
        strlcpy(outHost, gFakeHosts[idx], outSize);
    }
    pthread_mutex_unlock(&gDnsMutex);
    return ok;
}

static BOOL WaEndsWithDomain(const char *host, const char *suffix) {
    size_t hlen = strlen(host);
    size_t slen = strlen(suffix);
    if (hlen < slen) return NO;
    if (strcasecmp(host + (hlen - slen), suffix) != 0) return NO;
    if (hlen == slen) return YES;
    return host[hlen - slen - 1] == '.';
}

static BOOL WaShouldSkipHostname(const char *node) {
    if (!node || node[0] == '\0') return YES;
    if (strcasecmp(node, "localhost") == 0) return YES;
    if (WaEndsWithDomain(node, "local") || WaEndsWithDomain(node, "localhost")) return YES;
    // Keep direct WhatsApp carrier domains excluded so companion apps never loop
    if (WaEndsWithDomain(node, "whatsapp.net") ||
        WaEndsWithDomain(node, "whatsapp.com") ||
        WaEndsWithDomain(node, "wa.me")) {
        return YES;
    }
    // Skip numeric IP literals (already resolved)
    struct in_addr a4;
    struct in6_addr a6;
    if (inet_pton(AF_INET, node, &a4) == 1) return YES;
    if (inet_pton(AF_INET6, node, &a6) == 1) return YES;
    return NO;
}

static uint16_t WaParseServicePort(const char *service) {
    if (!service || service[0] == '\0') return 0;
    char *endptr = NULL;
    long v = strtol(service, &endptr, 10);
    if (endptr && *endptr == '\0' && v >= 0 && v <= 65535) {
        return (uint16_t)v;
    }
    if (strcasecmp(service, "https") == 0) return 443;
    if (strcasecmp(service, "http") == 0) return 80;
    if (strcasecmp(service, "domain") == 0 || strcasecmp(service, "dns") == 0) return 53;
    if (strcasecmp(service, "imaps") == 0) return 993;
    if (strcasecmp(service, "smtps") == 0) return 465;
    struct servent *sv = getservbyname(service, NULL);
    if (sv) return ntohs((uint16_t)sv->s_port);
    return 0;
}

static BOOL WaExtractV4Mapped(const struct sockaddr_in6 *sin6, uint32_t *outIPv4Net) {
    if (!IN6_IS_ADDR_V4MAPPED(&sin6->sin6_addr)) return NO;
    if (outIPv4Net) {
        memcpy(outIPv4Net, &sin6->sin6_addr.s6_addr[12], 4);
    }
    return YES;
}

static BOOL WaIsLocalIPv4Net(uint32_t ipNet) {
    if (WaIsFakeIPv4Net(ipNet)) return NO; // 198.18.0.0/15 MUST be intercepted
    uint32_t h = ntohl(ipNet);
    if (h == 0) return YES;                             // 0.0.0.0
    if ((h & 0xFF000000u) == 0x7F000000u) return YES;   // 127.0.0.0/8 loopback
    if ((h & 0xFF000000u) == 0x0A000000u) return YES;   // 10.0.0.0/8 private
    if ((h & 0xFFF00000u) == 0xAC100000u) return YES;   // 172.16.0.0/12 private
    if ((h & 0xFFFF0000u) == 0xC0A80000u) return YES;   // 192.168.0.0/16 private
    if ((h & 0xFFFF0000u) == 0xA9FE0000u) return YES;   // 169.254.0.0/16 link-local
    if ((h & 0xF0000000u) == 0xE0000000u) return YES;   // 224.0.0.0/4 multicast
    return NO;
}

static BOOL WaIsLoopbackOrLocal(const struct sockaddr *sa) {
    if (!sa) return YES;
    if (sa->sa_family == AF_INET) {
        const struct sockaddr_in *sin = (const struct sockaddr_in *)sa;
        return WaIsLocalIPv4Net(sin->sin_addr.s_addr);
    }
    if (sa->sa_family == AF_INET6) {
        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)sa;
        uint32_t v4 = 0;
        if (WaExtractV4Mapped(sin6, &v4)) {
            return WaIsLocalIPv4Net(v4);
        }
        if (IN6_IS_ADDR_LOOPBACK(&sin6->sin6_addr) ||
            IN6_IS_ADDR_UNSPECIFIED(&sin6->sin6_addr) ||
            IN6_IS_ADDR_LINKLOCAL(&sin6->sin6_addr) ||
            IN6_IS_ADDR_MULTICAST(&sin6->sin6_addr)) {
            return YES;
        }
        // Unique local IPv6 fc00::/7
        if ((sin6->sin6_addr.s6_addr[0] & 0xFE) == 0xFC) return YES;
        return NO;
    }
    return YES; // AF_UNIX, AF_SYSTEM, etc.
}

static uint16_t WaSockaddrPortHost(const struct sockaddr *sa) {
    if (!sa) return 0;
    if (sa->sa_family == AF_INET) {
        return ntohs(((const struct sockaddr_in *)sa)->sin_port);
    }
    if (sa->sa_family == AF_INET6) {
        return ntohs(((const struct sockaddr_in6 *)sa)->sin6_port);
    }
    return 0;
}

static BOOL WaIsFakeSockaddr(const struct sockaddr *sa) {
    if (!sa) return NO;
    if (sa->sa_family == AF_INET) {
        return WaIsFakeIPv4Net(((const struct sockaddr_in *)sa)->sin_addr.s_addr);
    }
    if (sa->sa_family == AF_INET6) {
        uint32_t v4 = 0;
        if (WaExtractV4Mapped((const struct sockaddr_in6 *)sa, &v4)) {
            return WaIsFakeIPv4Net(v4);
        }
    }
    return NO;
}

// ---------------------------------------------------------------------------
// Low-level blocking I/O + SOCKS5 client handshake to 127.0.0.1:8080
// ---------------------------------------------------------------------------

typedef void (*litehook_rebind_symbol_t)(const struct mach_header_64 *targetHeader,
                                         void *replacee,
                                         void *replacement,
                                         bool (*exceptionFilter)(const struct mach_header_64 *header));

static int (*orig_getaddrinfo)(const char *, const char *, const struct addrinfo *, struct addrinfo **) = NULL;
static void (*orig_freeaddrinfo)(struct addrinfo *) = NULL;
static int (*orig_connect)(int, const struct sockaddr *, socklen_t) = NULL;
static int (*orig_connect_nocancel)(int, const struct sockaddr *, socklen_t) = NULL;
static int (*orig_connectx)(int, const sa_endpoints_t *, sae_associd_t, unsigned int,
                            const struct iovec *, unsigned int, size_t *, sae_connid_t *) = NULL;
static ssize_t (*orig_sendto)(int, const void *, size_t, int, const struct sockaddr *, socklen_t) = NULL;
static ssize_t (*orig_sendto_nocancel)(int, const void *, size_t, int, const struct sockaddr *, socklen_t) = NULL;
static CFDictionaryRef (*orig_CFNetworkCopySystemProxySettings)(void) = NULL;

static BOOL WaSendAll(int fd, const uint8_t *buf, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, buf + sent, len - sent, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return NO;
        }
        if (n == 0) return NO;
        sent += (size_t)n;
    }
    return YES;
}

static BOOL WaRecvAll(int fd, uint8_t *buf, size_t len) {
    size_t got = 0;
    while (got < len) {
        ssize_t n = recv(fd, buf + got, len - got, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return NO;
        }
        if (n == 0) return NO;
        got += (size_t)n;
    }
    return YES;
}

static int WaConnectViaSocks5(int fd, const struct sockaddr *dst) {
    if (!orig_connect || !dst) {
        errno = EINVAL;
        return -1;
    }

    uint16_t dstPort = WaSockaddrPortHost(dst);
    if (dstPort == 0) {
        errno = EINVAL;
        return -1;
    }

    // Build SOCKS5 CONNECT request packet
    uint8_t req[300];
    size_t reqLen = 0;
    req[0] = 0x05; // VER
    req[1] = 0x01; // CMD = CONNECT
    req[2] = 0x00; // RSV

    uint32_t v4Net = 0;
    BOOL isV4 = NO;
    if (dst->sa_family == AF_INET) {
        v4Net = ((const struct sockaddr_in *)dst)->sin_addr.s_addr;
        isV4 = YES;
    } else if (dst->sa_family == AF_INET6) {
        if (WaExtractV4Mapped((const struct sockaddr_in6 *)dst, &v4Net)) {
            isV4 = YES;
        }
    }

    if (isV4) {
        char domain[WA_FAKE_HOST_MAX];
        if (WaLookupFakeIPv4Net(v4Net, domain, sizeof(domain))) {
            size_t dlen = strlen(domain);
            if (dlen == 0 || dlen > 255) {
                errno = EINVAL;
                return -1;
            }
            req[3] = 0x03; // ATYP = DOMAINNAME
            req[4] = (uint8_t)dlen;
            memcpy(req + 5, domain, dlen);
            reqLen = 5 + dlen;
        } else {
            req[3] = 0x01; // ATYP = IPv4
            memcpy(req + 4, &v4Net, 4);
            reqLen = 8;
        }
    } else if (dst->sa_family == AF_INET6) {
        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)dst;
        req[3] = 0x04; // ATYP = IPv6
        memcpy(req + 4, &sin6->sin6_addr, 16);
        reqLen = 20;
    } else {
        errno = EAFNOSUPPORT;
        return -1;
    }
    req[reqLen++] = (uint8_t)((dstPort >> 8) & 0xFF);
    req[reqLen++] = (uint8_t)(dstPort & 0xFF);

    // Save socket state and switch to blocking mode for clean SOCKS5 handshake
    int origFlags = fcntl(fd, F_GETFL, 0);
    BOOL wasNonBlock = (origFlags >= 0 && (origFlags & O_NONBLOCK) != 0);
    if (wasNonBlock) {
        fcntl(fd, F_SETFL, origFlags & ~O_NONBLOCK);
    }

    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

    struct timeval oldRcv = {0, 0}, oldSnd = {0, 0};
    socklen_t tvLen = sizeof(oldRcv);
    BOOL hasOldRcv = (getsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &oldRcv, &tvLen) == 0);
    tvLen = sizeof(oldSnd);
    BOOL hasOldSnd = (getsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &oldSnd, &tvLen) == 0);

    struct timeval hsTimeout = {25, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &hsTimeout, sizeof(hsTimeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &hsTimeout, sizeof(hsTimeout));

    // Check socket domain (AF_INET vs AF_INET6 dual-stack) to connect to 127.0.0.1:8080
    int sockDomain = dst->sa_family;
    int rc = -1;
    if (sockDomain == AF_INET6) {
        int zero = 0;
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof(zero));
        struct sockaddr_in6 proxy6;
        memset(&proxy6, 0, sizeof(proxy6));
        proxy6.sin6_len = sizeof(proxy6);
        proxy6.sin6_family = AF_INET6;
        proxy6.sin6_port = htons(gProxyPortHost);
        // Use IPv4-mapped ::ffff:127.0.0.1 so it reaches Go's 127.0.0.1 listener on dual-stack sockets
        proxy6.sin6_addr.s6_addr[10] = 0xFF;
        proxy6.sin6_addr.s6_addr[11] = 0xFF;
        memcpy(&proxy6.sin6_addr.s6_addr[12], &gProxyIPv4Net, 4);
        rc = orig_connect(fd, (const struct sockaddr *)&proxy6, sizeof(proxy6));
    } else {
        struct sockaddr_in proxy4;
        memset(&proxy4, 0, sizeof(proxy4));
        proxy4.sin_len = sizeof(proxy4);
        proxy4.sin_family = AF_INET;
        proxy4.sin_port = htons(gProxyPortHost);
        proxy4.sin_addr.s_addr = gProxyIPv4Net;
        rc = orig_connect(fd, (const struct sockaddr *)&proxy4, sizeof(proxy4));
    }

    int savedErr = errno;
    if (rc == 0) {
        // 1. SOCKS5 greeting (no auth)
        static const uint8_t greet[3] = {0x05, 0x01, 0x00};
        uint8_t greetResp[2] = {0, 0};
        BOOL ok = WaSendAll(fd, greet, sizeof(greet)) &&
                  WaRecvAll(fd, greetResp, sizeof(greetResp)) &&
                  greetResp[0] == 0x05 && greetResp[1] == 0x00;

        // 2. SOCKS5 CONNECT request + reply
        if (ok) {
            uint8_t repHdr[4] = {0, 0, 0, 0};
            ok = WaSendAll(fd, req, reqLen) &&
                 WaRecvAll(fd, repHdr, sizeof(repHdr)) &&
                 repHdr[0] == 0x05 && repHdr[1] == 0x00;
            if (ok) {
                uint8_t drain[260];
                if (repHdr[3] == 0x01) {
                    ok = WaRecvAll(fd, drain, 6);
                } else if (repHdr[3] == 0x04) {
                    ok = WaRecvAll(fd, drain, 18);
                } else if (repHdr[3] == 0x03) {
                    uint8_t dlen = 0;
                    ok = WaRecvAll(fd, &dlen, 1) && WaRecvAll(fd, drain, (size_t)dlen + 2);
                } else {
                    ok = NO;
                }
            }
        }
        if (!ok) {
            rc = -1;
            savedErr = ECONNREFUSED;
        }
    }

    // Restore original timeouts and O_NONBLOCK flag
    if (hasOldRcv) setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &oldRcv, sizeof(oldRcv));
    if (hasOldSnd) setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &oldSnd, sizeof(oldSnd));
    if (wasNonBlock) {
        fcntl(fd, F_SETFL, origFlags);
    }

    if (rc != 0) {
        errno = savedErr;
    }
    return rc;
}

// ---------------------------------------------------------------------------
// CydiaSubstrate Hook Implementations
// ---------------------------------------------------------------------------

static int hook_getaddrinfo(const char *node, const char *service,
                            const struct addrinfo *hints, struct addrinfo **res) {
    if (!orig_getaddrinfo) return EAI_FAIL;
    if (!gSocketHooksActive || !res) {
        return orig_getaddrinfo(node, service, hints, res);
    }
    if (hints && (hints->ai_flags & AI_NUMERICHOST)) {
        return orig_getaddrinfo(node, service, hints, res);
    }
    if (WaShouldSkipHostname(node)) {
        return orig_getaddrinfo(node, service, hints, res);
    }

    BOOL wantV4Mapped6 = NO;
    if (hints && hints->ai_family == AF_INET6) {
        if (hints->ai_flags & AI_V4MAPPED) {
            wantV4Mapped6 = YES;
        } else {
            // Force Happy Eyeballs / dual-stack callers onto our instant Fake-IPv4 path
            return EAI_NONAME;
        }
    } else if (hints && hints->ai_family != AF_UNSPEC && hints->ai_family != AF_INET) {
        return orig_getaddrinfo(node, service, hints, res);
    }

    uint32_t fakeIPNet = WaAllocFakeIPv4Net(node);
    if (fakeIPNet == 0) {
        return orig_getaddrinfo(node, service, hints, res);
    }

    uint16_t port = WaParseServicePort(service);
    int socktype = (hints && hints->ai_socktype != 0) ? hints->ai_socktype : SOCK_STREAM;
    int proto = (hints && hints->ai_protocol != 0)
                    ? hints->ai_protocol
                    : ((socktype == SOCK_DGRAM) ? IPPROTO_UDP : IPPROTO_TCP);

    if (wantV4Mapped6) {
        size_t total = sizeof(struct addrinfo) + sizeof(struct sockaddr_in6);
        struct addrinfo *ai = (struct addrinfo *)calloc(1, total);
        if (!ai) return EAI_MEMORY;
        struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)(ai + 1);
        sin6->sin6_len = sizeof(struct sockaddr_in6);
        sin6->sin6_family = AF_INET6;
        sin6->sin6_port = htons(port);
        sin6->sin6_addr.s6_addr[10] = 0xFF;
        sin6->sin6_addr.s6_addr[11] = 0xFF;
        memcpy(&sin6->sin6_addr.s6_addr[12], &fakeIPNet, 4);

        ai->ai_family = AF_INET6;
        ai->ai_socktype = socktype;
        ai->ai_protocol = proto;
        ai->ai_addrlen = sizeof(struct sockaddr_in6);
        ai->ai_addr = (struct sockaddr *)sin6;
        ai->ai_next = NULL;
        *res = ai;
        return 0;
    }

    size_t total = sizeof(struct addrinfo) + sizeof(struct sockaddr_in);
    struct addrinfo *ai = (struct addrinfo *)calloc(1, total);
    if (!ai) return EAI_MEMORY;
    struct sockaddr_in *sin = (struct sockaddr_in *)(ai + 1);
    sin->sin_len = sizeof(struct sockaddr_in);
    sin->sin_family = AF_INET;
    sin->sin_port = htons(port);
    sin->sin_addr.s_addr = fakeIPNet;

    ai->ai_family = AF_INET;
    ai->ai_socktype = socktype;
    ai->ai_protocol = proto;
    ai->ai_addrlen = sizeof(struct sockaddr_in);
    ai->ai_addr = (struct sockaddr *)sin;
    ai->ai_next = NULL;
    *res = ai;
    return 0;
}

static void hook_freeaddrinfo(struct addrinfo *res) {
    if (!res) return;
    if ((void *)res->ai_addr == (void *)(res + 1) && WaIsFakeSockaddr(res->ai_addr)) {
        free(res);
        return;
    }
    if (orig_freeaddrinfo) {
        orig_freeaddrinfo(res);
    }
}

static int hook_connect(int fd, const struct sockaddr *addr, socklen_t len) {
    if (!orig_connect) {
        errno = ENOSYS;
        return -1;
    }
    if (!gSocketHooksActive || !addr || WaIsLoopbackOrLocal(addr)) {
        return orig_connect(fd, addr, len);
    }

    int stype = 0;
    socklen_t slen = sizeof(stype);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &stype, &slen) != 0) {
        return orig_connect(fd, addr, len);
    }

    if (stype == SOCK_DGRAM) {
        if (WaSockaddrPortHost(addr) == 443) {
            errno = ECONNREFUSED;
            return -1;
        }
        return orig_connect(fd, addr, len);
    }

    if (stype == SOCK_STREAM) {
        return WaConnectViaSocks5(fd, addr);
    }
    return orig_connect(fd, addr, len);
}

static int hook_connectx(int fd, const sa_endpoints_t *endpoints, sae_associd_t associd,
                         unsigned int flags, const struct iovec *iov, unsigned int iovcnt,
                         size_t *len, sae_connid_t *connid) {
    if (!orig_connectx) {
        errno = ENOSYS;
        return -1;
    }
    if (!gSocketHooksActive || !endpoints || !endpoints->sae_dstaddr ||
        endpoints->sae_dstaddrlen == 0 || WaIsLoopbackOrLocal(endpoints->sae_dstaddr)) {
        return orig_connectx(fd, endpoints, associd, flags, iov, iovcnt, len, connid);
    }

    int stype = 0;
    socklen_t slen = sizeof(stype);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &stype, &slen) != 0) {
        return orig_connectx(fd, endpoints, associd, flags, iov, iovcnt, len, connid);
    }

    if (stype == SOCK_DGRAM) {
        if (WaSockaddrPortHost(endpoints->sae_dstaddr) == 443) {
            errno = ECONNREFUSED;
            return -1;
        }
        return orig_connectx(fd, endpoints, associd, flags, iov, iovcnt, len, connid);
    }

    if (stype == SOCK_STREAM) {
        int rc = WaConnectViaSocks5(fd, endpoints->sae_dstaddr);
        if (rc != 0) return rc;
        if (connid) *connid = 1;
        if (iov && iovcnt > 0) {
            ssize_t written = writev(fd, iov, (int)iovcnt);
            if (len) {
                *len = (written > 0) ? (size_t)written : 0;
            }
        } else if (len) {
            *len = 0;
        }
        return 0;
    }

    return orig_connectx(fd, endpoints, associd, flags, iov, iovcnt, len, connid);
}

static ssize_t hook_sendto(int fd, const void *buf, size_t len, int flags,
                           const struct sockaddr *dest_addr, socklen_t addrlen) {
    if (!orig_sendto) {
        errno = ENOSYS;
        return -1;
    }
    if (gSocketHooksActive && dest_addr && !WaIsLoopbackOrLocal(dest_addr) &&
        WaSockaddrPortHost(dest_addr) == 443) {
        int stype = 0;
        socklen_t slen = sizeof(stype);
        if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &stype, &slen) == 0 && stype == SOCK_DGRAM) {
            errno = ECONNREFUSED;
            return -1;
        }
    }
    return orig_sendto(fd, buf, len, flags, dest_addr, addrlen);
}

static NSDictionary *WaBuildProxyDict(void);

static CFDictionaryRef hook_CFNetworkCopySystemProxySettings(void) {
    @autoreleasepool {
        NSDictionary *dict = WaBuildProxyDict();
        return (__bridge_retained CFDictionaryRef)dict;
    }
}

static int hook_connect_nocancel(int fd, const struct sockaddr *addr, socklen_t len) {
    if (!orig_connect_nocancel) {
        return hook_connect(fd, addr, len);
    }
    if (!gSocketHooksActive || !addr || WaIsLoopbackOrLocal(addr)) {
        return orig_connect_nocancel(fd, addr, len);
    }
    int stype = 0;
    socklen_t slen = sizeof(stype);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &stype, &slen) != 0) {
        return orig_connect_nocancel(fd, addr, len);
    }
    if (stype == SOCK_DGRAM) {
        if (WaSockaddrPortHost(addr) == 443) {
            errno = ECONNREFUSED;
            return -1;
        }
        return orig_connect_nocancel(fd, addr, len);
    }
    if (stype == SOCK_STREAM) {
        return WaConnectViaSocks5(fd, addr);
    }
    return orig_connect_nocancel(fd, addr, len);
}

static ssize_t hook_sendto_nocancel(int fd, const void *buf, size_t len, int flags,
                                    const struct sockaddr *dest_addr, socklen_t addrlen) {
    if (!orig_sendto_nocancel) {
        return hook_sendto(fd, buf, len, flags, dest_addr, addrlen);
    }
    if (gSocketHooksActive && dest_addr && !WaIsLoopbackOrLocal(dest_addr) &&
        WaSockaddrPortHost(dest_addr) == 443) {
        int stype = 0;
        socklen_t slen = sizeof(stype);
        if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &stype, &slen) == 0 && stype == SOCK_DGRAM) {
            errno = ECONNREFUSED;
            return -1;
        }
    }
    return orig_sendto_nocancel(fd, buf, len, flags, dest_addr, addrlen);
}

// ---------------------------------------------------------------------------
// JIT-Less Mach-O GOT Rebinding (zero __TEXT writes, safe on iOS 17-26)
// ---------------------------------------------------------------------------

typedef struct {
    void *origPtr;
    void *hookPtr;
} WaRebindEntry;

static const struct mach_header_64 *gSelfHeader = NULL;
static WaRebindEntry gFallbackRebinds[16];
static size_t gFallbackRebindCount = 0;

typedef bool (*tpro_supported_t)(void);
typedef void (*tpro_toggle_t)(void);
static tpro_supported_t gTproSupported = NULL;
static tpro_toggle_t gTproToRW = NULL;
static tpro_toggle_t gTproToRO = NULL;

static void *WaStripCodePtr(void *p) {
#if __has_feature(ptrauth_calls)
    return p ? ptrauth_strip(p, ptrauth_key_asia) : NULL;
#else
    return p;
#endif
}

static bool WaShouldRebindImage(const struct mach_header_64 *mh) {
    if (!mh || mh == gSelfHeader) return false;
    Dl_info info;
    if (dladdr(mh, &info) == 0 || !info.dli_fname) return false;
    const char *path = info.dli_fname;
    // Never touch dyld shared cache or Apple system frameworks (handled cleanly by ObjC swizzle)
    if (strncmp(path, "/System/", 8) == 0 ||
        strncmp(path, "/usr/lib/", 9) == 0 ||
        strncmp(path, "/Library/Apple/", 15) == 0) {
        return false;
    }
    // Never touch WaProxyHook, WaTunnelAddOn, LiveContainer, LiveProcess, TweakLoader, Substrate
    if (strstr(path, "WaProxyHook") != NULL ||
        strstr(path, "WaTunnelAddOn") != NULL ||
        strstr(path, "TweakLoader") != NULL ||
        strstr(path, "CydiaSubstrate") != NULL ||
        strstr(path, "LiveContainer") != NULL ||
        strstr(path, "LiveProcess") != NULL) {
        return false;
    }
    return true;
}

static void WaRebindSection(const struct mach_header_64 *mh,
                            const char *segname,
                            const char *sectname,
                            bool isAuthGot) {
    (void)isAuthGot;
    unsigned long secSize = 0;
    uint8_t *secData = getsectiondata(mh, segname, sectname, &secSize);
    if (!secData || secSize < sizeof(void *)) return;

    void **slots = (void **)secData;
    size_t count = secSize / sizeof(void *);
    vm_size_t pageSize = (vm_size_t)sysconf(_SC_PAGESIZE);
    if (pageSize == 0) pageSize = 16384;

    for (size_t i = 0; i < count; i++) {
        void *rawCur = slots[i];
        if (!rawCur) continue;
        void *cur = WaStripCodePtr(rawCur);

        for (size_t r = 0; r < gFallbackRebindCount; r++) {
            if (cur == gFallbackRebinds[r].origPtr) {
                vm_address_t page = ((vm_address_t)&slots[i]) & ~(pageSize - 1);
                bool toggledTpro = false;
                if (gTproSupported && gTproToRW && gTproToRO && gTproSupported()) {
                    gTproToRW();
                    toggledTpro = true;
                }
                kern_return_t kr = vm_protect(mach_task_self(), page, pageSize, FALSE,
                                              VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                if (kr == KERN_SUCCESS) {
                    void *rep = gFallbackRebinds[r].hookPtr;
#if __has_feature(ptrauth_calls)
                    if (isAuthGot) {
                        void *stripped = ptrauth_strip(rep, ptrauth_key_asia);
                        rep = ptrauth_sign_unauthenticated(stripped, ptrauth_key_asia, &slots[i]);
                    }
#endif
                    slots[i] = rep;
                }
                if (toggledTpro) {
                    gTproToRO();
                }
                break;
            }
        }
    }
}

static void WaApplyFallbackToImage(const struct mach_header *header, intptr_t slide) {
    (void)slide;
    if (!header || header->magic != MH_MAGIC_64) return;
    const struct mach_header_64 *mh = (const struct mach_header_64 *)header;
    if (!WaShouldRebindImage(mh)) return;

    WaRebindSection(mh, "__DATA", "__la_symbol_ptr", false);
    WaRebindSection(mh, "__DATA", "__nl_symbol_ptr", false);
    WaRebindSection(mh, "__DATA", "__got", false);
    WaRebindSection(mh, "__DATA_CONST", "__got", false);
    WaRebindSection(mh, "__DATA_CONST", "__auth_got", true);
    WaRebindSection(mh, "__AUTH_CONST", "__auth_got", true);
}

static BOOL WaInstallSocketHooks(void) {
    Dl_info selfInfo;
    if (dladdr((const void *)WaInstallSocketHooks, &selfInfo) != 0 && selfInfo.dli_fbase) {
        gSelfHeader = (const struct mach_header_64 *)selfInfo.dli_fbase;
    }

    orig_getaddrinfo = (int (*)(const char *, const char *, const struct addrinfo *, struct addrinfo **))dlsym(RTLD_DEFAULT, "getaddrinfo");
    orig_freeaddrinfo = (void (*)(struct addrinfo *))dlsym(RTLD_DEFAULT, "freeaddrinfo");
    orig_connect = (int (*)(int, const struct sockaddr *, socklen_t))dlsym(RTLD_DEFAULT, "connect");
    orig_connect_nocancel = (int (*)(int, const struct sockaddr *, socklen_t))dlsym(RTLD_DEFAULT, "connect$NOCANCEL");
    orig_connectx = (int (*)(int, const sa_endpoints_t *, sae_associd_t, unsigned int,
                             const struct iovec *, unsigned int, size_t *, sae_connid_t *))dlsym(RTLD_DEFAULT, "connectx");
    orig_sendto = (ssize_t (*)(int, const void *, size_t, int, const struct sockaddr *, socklen_t))dlsym(RTLD_DEFAULT, "sendto");
    orig_sendto_nocancel = (ssize_t (*)(int, const void *, size_t, int, const struct sockaddr *, socklen_t))dlsym(RTLD_DEFAULT, "sendto$NOCANCEL");
    orig_CFNetworkCopySystemProxySettings = (CFDictionaryRef (*)(void))dlsym(RTLD_DEFAULT, "CFNetworkCopySystemProxySettings");

    if (!orig_connect) {
        return NO;
    }

    // Prefer LiveContainer's built-in JIT-Less litehook_rebind_symbol when exported
    litehook_rebind_symbol_t rebindFn = (litehook_rebind_symbol_t)dlsym(RTLD_DEFAULT, "litehook_rebind_symbol");
    if (rebindFn) {
        if (orig_getaddrinfo && orig_freeaddrinfo) {
            rebindFn(NULL, (void *)orig_getaddrinfo, (void *)hook_getaddrinfo, WaShouldRebindImage);
            rebindFn(NULL, (void *)orig_freeaddrinfo, (void *)hook_freeaddrinfo, WaShouldRebindImage);
        }
        rebindFn(NULL, (void *)orig_connect, (void *)hook_connect, WaShouldRebindImage);
        if (orig_connect_nocancel && orig_connect_nocancel != orig_connect) {
            rebindFn(NULL, (void *)orig_connect_nocancel, (void *)hook_connect_nocancel, WaShouldRebindImage);
        }
        if (orig_connectx) {
            rebindFn(NULL, (void *)orig_connectx, (void *)hook_connectx, WaShouldRebindImage);
        }
        if (orig_sendto) {
            rebindFn(NULL, (void *)orig_sendto, (void *)hook_sendto, WaShouldRebindImage);
        }
        if (orig_sendto_nocancel && orig_sendto_nocancel != orig_sendto) {
            rebindFn(NULL, (void *)orig_sendto_nocancel, (void *)hook_sendto_nocancel, WaShouldRebindImage);
        }
        if (orig_CFNetworkCopySystemProxySettings) {
            rebindFn(NULL, (void *)orig_CFNetworkCopySystemProxySettings, (void *)hook_CFNetworkCopySystemProxySettings, WaShouldRebindImage);
        }
        gSocketHooksActive = YES;
        NSLog(@"[WaProxyHook] Installed JIT-Less hooks via litehook_rebind_symbol");
        return YES;
    }

    // Self-contained JIT-Less GOT rebinding fallback (strictly guest images, never __TEXT)
    gTproSupported = (tpro_supported_t)dlsym(RTLD_DEFAULT, "os_tpro_is_supported");
    gTproToRW = (tpro_toggle_t)dlsym(RTLD_DEFAULT, "os_thread_self_restrict_tpro_to_rw");
    gTproToRO = (tpro_toggle_t)dlsym(RTLD_DEFAULT, "os_thread_self_restrict_tpro_to_ro");

    gFallbackRebindCount = 0;
    if (orig_getaddrinfo && orig_freeaddrinfo) {
        gFallbackRebinds[gFallbackRebindCount++] = (WaRebindEntry){ WaStripCodePtr((void *)orig_getaddrinfo), (void *)hook_getaddrinfo };
        gFallbackRebinds[gFallbackRebindCount++] = (WaRebindEntry){ WaStripCodePtr((void *)orig_freeaddrinfo), (void *)hook_freeaddrinfo };
    }
    gFallbackRebinds[gFallbackRebindCount++] = (WaRebindEntry){ WaStripCodePtr((void *)orig_connect), (void *)hook_connect };
    if (orig_connect_nocancel && orig_connect_nocancel != orig_connect) {
        gFallbackRebinds[gFallbackRebindCount++] = (WaRebindEntry){ WaStripCodePtr((void *)orig_connect_nocancel), (void *)hook_connect_nocancel };
    }
    if (orig_connectx) {
        gFallbackRebinds[gFallbackRebindCount++] = (WaRebindEntry){ WaStripCodePtr((void *)orig_connectx), (void *)hook_connectx };
    }
    if (orig_sendto) {
        gFallbackRebinds[gFallbackRebindCount++] = (WaRebindEntry){ WaStripCodePtr((void *)orig_sendto), (void *)hook_sendto };
    }
    if (orig_sendto_nocancel && orig_sendto_nocancel != orig_sendto) {
        gFallbackRebinds[gFallbackRebindCount++] = (WaRebindEntry){ WaStripCodePtr((void *)orig_sendto_nocancel), (void *)hook_sendto_nocancel };
    }
    if (orig_CFNetworkCopySystemProxySettings) {
        gFallbackRebinds[gFallbackRebindCount++] = (WaRebindEntry){ WaStripCodePtr((void *)orig_CFNetworkCopySystemProxySettings), (void *)hook_CFNetworkCopySystemProxySettings };
    }

    gSocketHooksActive = YES;
    _dyld_register_func_for_add_image(WaApplyFallbackToImage);
    NSLog(@"[WaProxyHook] Installed JIT-Less socket hooks via GOT rebinding (%zu symbols)", gFallbackRebindCount);
    return YES;
}

// ---------------------------------------------------------------------------
// High-level NSURLSession + WKWebView Swizzling
// ---------------------------------------------------------------------------

static NSDictionary *WaBuildProxyDict(void) {
    NSString *host = WaProxyHost();
    NSNumber *port = @(WaProxyPort());
    return @{
        @"HTTPEnable": @YES,
        @"HTTPProxy": host,
        @"HTTPPort": port,
        @"HTTPSEnable": @YES,
        @"HTTPSProxy": host,
        @"HTTPSPort": port,
        @"ExceptionsList": @[@"localhost", @"127.0.0.1", @"::1"],
    };
}

static NSArray *WaBuildNWProxyConfigs(void) {
    if (@available(iOS 17.0, *)) {
        NSString *host = WaProxyHost();
        NSString *portStr = [NSString stringWithFormat:@"%ld", (long)WaProxyPort()];
        nw_endpoint_t ep = nw_endpoint_create_host(host.UTF8String, portStr.UTF8String);
        if (!ep) return nil;
        nw_proxy_config_t cfg = nw_proxy_config_create_http_connect(ep, NULL);
        if (!cfg) return nil;
        nw_proxy_config_add_excluded_domain(cfg, "localhost");
        nw_proxy_config_add_excluded_domain(cfg, "127.0.0.1");
        nw_proxy_config_add_excluded_domain(cfg, ".local");
        // Keep direct WhatsApp transport excluded so companion apps never loop
        nw_proxy_config_add_excluded_domain(cfg, "whatsapp.net");
        nw_proxy_config_add_excluded_domain(cfg, "whatsapp.com");
        nw_proxy_config_add_excluded_domain(cfg, "cdn.whatsapp.net");
        return @[cfg];
    }
    return nil;
}

static void WaApplyToSessionConfig(NSURLSessionConfiguration *config) {
    if (!config || !WaProxyEnabled()) return;
    config.connectionProxyDictionary = WaBuildProxyDict();
    // Disable QUIC / HTTP3 (UDP 443) so apps fall back cleanly to TCP/CONNECT through the proxy
    SEL http3Sel = @selector(setAssumesHTTP3Capable:);
    if ([config respondsToSelector:http3Sel]) {
        void (*fn)(id, SEL, BOOL) = (void (*)(id, SEL, BOOL))[config methodForSelector:http3Sel];
        fn(config, http3Sel, NO);
    }
    if (@available(iOS 17.0, *)) {
        SEL pcSel = @selector(setProxyConfigurations:);
        if ([config respondsToSelector:pcSel]) {
            NSArray *arr = WaBuildNWProxyConfigs();
            if (arr) {
                void (*fn)(id, SEL, NSArray *) = (void (*)(id, SEL, NSArray *))[config methodForSelector:pcSel];
                fn(config, pcSel, arr);
            }
        }
    }
}

static void WaApplyToWebDataStore(WKWebsiteDataStore *store) {
    if (!store || !WaProxyEnabled()) return;
    if (@available(iOS 17.0, *)) {
        SEL pcSel = @selector(setProxyConfigurations:);
        if ([store respondsToSelector:pcSel]) {
            NSArray *arr = WaBuildNWProxyConfigs();
            if (arr) {
                void (*fn)(id, SEL, NSArray *) = (void (*)(id, SEL, NSArray *))[store methodForSelector:pcSel];
                fn(store, pcSel, arr);
            }
        }
    }
}

static void WaSwizzleClassMethod(Class cls, SEL origSel, SEL swizSel) {
    Method orig = class_getClassMethod(cls, origSel);
    Method swiz = class_getClassMethod(cls, swizSel);
    if (orig && swiz) {
        method_exchangeImplementations(orig, swiz);
    }
}

@interface NSURLSessionConfiguration (WaProxyHook)
@end

@implementation NSURLSessionConfiguration (WaProxyHook)
+ (NSURLSessionConfiguration *)wa_defaultSessionConfiguration {
    NSURLSessionConfiguration *cfg = [self wa_defaultSessionConfiguration];
    WaApplyToSessionConfig(cfg);
    return cfg;
}

+ (NSURLSessionConfiguration *)wa_ephemeralSessionConfiguration {
    NSURLSessionConfiguration *cfg = [self wa_ephemeralSessionConfiguration];
    WaApplyToSessionConfig(cfg);
    return cfg;
}
@end

@interface WKWebsiteDataStore (WaProxyHook)
@end

@implementation WKWebsiteDataStore (WaProxyHook)
+ (WKWebsiteDataStore *)wa_defaultDataStore {
    WKWebsiteDataStore *store = [self wa_defaultDataStore];
    WaApplyToWebDataStore(store);
    return store;
}

+ (WKWebsiteDataStore *)wa_nonPersistentDataStore {
    WKWebsiteDataStore *store = [self wa_nonPersistentDataStore];
    WaApplyToWebDataStore(store);
    return store;
}
@end

__attribute__((constructor))
static void WaProxyHookInit(void) {
    @autoreleasepool {
        // Safety guard: never hook the LiveContainer host UI process hosting WaTunnelAddOn
        if (NSClassFromString(@"WaTunnelAddOnBridge") != nil) {
            NSLog(@"[WaProxyHook] Skipping host LiveContainer/WaTunnelAddOn process");
            return;
        }
        if (!WaProxyEnabled()) {
            NSLog(@"[WaProxyHook] Disabled via NSUserDefaults");
            return;
        }

        NSString *host = WaProxyHost();
        gProxyPortHost = (uint16_t)WaProxyPort();
        struct in_addr parsed;
        if (inet_pton(AF_INET, host.UTF8String, &parsed) == 1) {
            gProxyIPv4Net = parsed.s_addr;
        } else {
            gProxyIPv4Net = htonl(INADDR_LOOPBACK);
        }

        // Set standard proxy environment variables for C/C++ stacks (Proxygen/cURL/etc.)
        NSString *httpProxyURL = [NSString stringWithFormat:@"http://%@:%u", host, (unsigned)gProxyPortHost];
        NSString *socksProxyURL = [NSString stringWithFormat:@"socks5h://%@:%u", host, (unsigned)gProxyPortHost];
        setenv("http_proxy", httpProxyURL.UTF8String, 1);
        setenv("https_proxy", httpProxyURL.UTF8String, 1);
        setenv("HTTP_PROXY", httpProxyURL.UTF8String, 1);
        setenv("HTTPS_PROXY", httpProxyURL.UTF8String, 1);
        setenv("ALL_PROXY", socksProxyURL.UTF8String, 1);
        setenv("no_proxy", "localhost,127.0.0.1,.local,whatsapp.net,whatsapp.com", 1);

        // Process-wide iOS 17+ Network.framework default privacy context proxy
        BOOL nwDefaultOK = NO;
        if (@available(iOS 17.0, *)) {
            NSArray *cfgs = WaBuildNWProxyConfigs();
            if (cfgs.count > 0) {
                nw_proxy_config_t cfg = (nw_proxy_config_t)cfgs.firstObject;
                nw_privacy_context_add_proxy(NW_DEFAULT_PRIVACY_CONTEXT, cfg);
                nwDefaultOK = YES;
            }
        }

        WaSwizzleClassMethod(NSURLSessionConfiguration.class,
                             @selector(defaultSessionConfiguration),
                             @selector(wa_defaultSessionConfiguration));
        WaSwizzleClassMethod(NSURLSessionConfiguration.class,
                             @selector(ephemeralSessionConfiguration),
                             @selector(wa_ephemeralSessionConfiguration));
        WaSwizzleClassMethod(WKWebsiteDataStore.class,
                             @selector(defaultDataStore),
                             @selector(wa_defaultDataStore));
        WaSwizzleClassMethod(WKWebsiteDataStore.class,
                             @selector(nonPersistentDataStore),
                             @selector(wa_nonPersistentDataStore));

        BOOL sockOK = NO;
        if (WaProxySocketsEnabled()) {
            sockOK = WaInstallSocketHooks();
        }

        NSLog(@"[WaProxyHook] Active -> %@:%u (ObjC=YES, NWDefault=%@, CFProxy+BSD-GOT=%@, QUIC-blocked=YES)",
              host, (unsigned)gProxyPortHost, nwDefaultOK ? @"YES" : @"NO", sockOK ? @"YES" : @"NO");
    }
}

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/ip.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#define PKT_DATA  1
#define PKT_AUDIO 2

#pragma pack(push, 1)
typedef struct {
    uint8_t  type;
    uint32_t seq;
    uint32_t ts_ms;
    uint16_t len;
} FrameHdr;
#pragma pack(pop)

int main(int argc, char **argv) {
    if (argc < 4) {
        fprintf(stderr, "Uso: %s <iface> <puerto_local> <ip_destino> [puerto_destino]\n", argv[0]);
        return 1;
    }

    const char *iface = argv[1];
    uint16_t local_port = (uint16_t)atoi(argv[2]);
    const char *peer_ip = argv[3];
    uint16_t peer_port = (argc >= 5) ? (uint16_t)atoi(argv[4]) : local_port;

    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) {
        perror("socket");
        return 1;
    }

    /* Fuerza la salida por wlan0 (requiere root / CAP_NET_RAW) */
    if (setsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, iface, (socklen_t)strlen(iface) + 1) < 0) {
        perror("SO_BINDTODEVICE");
    }

    /* DSCP EF (0x2e << 2 = 0xb8) para cola de voz Wi-Fi WMM */
    int tos = 0xb8;
    setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, sizeof(tos));

    struct sockaddr_in local_addr;
    memset(&local_addr, 0, sizeof(local_addr));
    local_addr.sin_family = AF_INET;
    local_addr.sin_addr.s_addr = htonl(INADDR_ANY);
    local_addr.sin_port = htons(local_port);

    if (bind(fd, (struct sockaddr *)&local_addr, sizeof(local_addr)) < 0) {
        perror("bind");
        close(fd);
        return 1;
    }

    struct sockaddr_in peer_addr;
    memset(&peer_addr, 0, sizeof(peer_addr));
    peer_addr.sin_family = AF_INET;
    peer_addr.sin_port = htons(peer_port);
    if (inet_pton(AF_INET, peer_ip, &peer_addr.sin_addr) != 1) {
        fprintf(stderr, "IP destino inválida: %s\n", peer_ip);
        close(fd);
        return 1;
    }

    /* Envío de una trama de prueba (aquí irían bloques Opus de 20 ms) */
    const char *payload = "PING_VOZ_WIFI";
    uint16_t plen = (uint16_t)strlen(payload);
    uint8_t buf[sizeof(FrameHdr) + 512];

    FrameHdr hdr;
    hdr.type = PKT_AUDIO;
    hdr.seq = htonl(1);
    hdr.ts_ms = htonl(20);
    hdr.len = htons(plen);

    memcpy(buf, &hdr, sizeof(hdr));
    memcpy(buf + sizeof(hdr), payload, plen);

    ssize_t sent = sendto(fd, buf, sizeof(hdr) + plen, 0,
                          (struct sockaddr *)&peer_addr, sizeof(peer_addr));
    if (sent < 0) {
        perror("sendto");
        close(fd);
        return 1;
    }

    printf("Enviados %zd bytes por %s hacia %s:%u\n", sent, iface, peer_ip, peer_port);
    close(fd);
    return 0;
}

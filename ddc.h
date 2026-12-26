// DDC/CI packets: "get/set VCP feature", VESA MCCS.
#include <stdint.h>
#include <stdbool.h>
#define DDC_HOST 0x51
#define DDC_BRIGHTNESS 0x10

static inline int ddc_read_request(uint8_t *p, uint8_t code) {
    p[0] = 0x82; p[1] = 0x01; p[2] = code;
    p[3] = 0x6E ^ DDC_HOST ^ p[0] ^ p[1] ^ p[2];
    return 4;
}
static inline int ddc_write_request(uint8_t *p, uint8_t code, int value) {
    p[0] = 0x84; p[1] = 0x03; p[2] = code;
    p[3] = (uint8_t)(value >> 8); p[4] = (uint8_t)value;
    p[5] = 0x6E ^ DDC_HOST ^ p[0] ^ p[1] ^ p[2] ^ p[3] ^ p[4];
    return 6;
}
// r must hold at least 11 bytes. Rejects empty, shifted and corrupted replies.
static inline bool ddc_parse_reply(const uint8_t *r, uint8_t code, int *current, int *max) {
    if (r[0] != 0x6E || (r[1] != 0x88 && r[1] != DDC_HOST) || r[2] != 0x02 || r[3] != 0 || r[4] != code) return false;
    uint8_t sum = 0x50 ^ 0x6E ^ 0x88;
    for (int i = 2; i < 10; i++) sum ^= r[i];
    if (sum != r[10]) return false;
    *max = r[6] << 8 | r[7];
    *current = r[8] << 8 | r[9];
    return *max > 0;
}
static inline int ddc_to_percent(int value, int max) {
    int p = (value * 100 + max / 2) / max;
    return p > 100 ? 100 : p;
}
static inline int ddc_from_percent(int percent, int max) { return (percent * max + 50) / 100; }

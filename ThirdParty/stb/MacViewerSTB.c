#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_JPEG
#define STBI_NO_STDIO
#define STBI_NO_LINEAR
#define STBI_NO_HDR
#define STBI_MAX_DIMENSIONS (1 << 16)
#include "stb_image.h"
#include "MacViewerSTB.h"

int macviewer_decode_jpeg_bgra(const uint8_t *data, size_t length,
                               int expected_width, int expected_height,
                               uint8_t *out) {
    if (!data || !out || length == 0 || length > 0x7fffffff) return 0;
    int w = 0, h = 0, n = 0;
    // Four channels: stb's NEON colour conversion does not run for three.
    unsigned char *rgba = stbi_load_from_memory(data, (int)length, &w, &h, &n, 4);
    if (!rgba) return 0;
    if (w != expected_width || h != expected_height) { stbi_image_free(rgba); return 0; }
    size_t count = (size_t)w * (size_t)h;
    for (size_t i = 0; i < count; i++) {
        out[i * 4 + 0] = rgba[i * 4 + 2];
        out[i * 4 + 1] = rgba[i * 4 + 1];
        out[i * 4 + 2] = rgba[i * 4 + 0];
        out[i * 4 + 3] = 255;
    }
    stbi_image_free(rgba);
    return 1;
}

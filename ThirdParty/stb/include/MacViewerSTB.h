#ifndef MACVIEWER_STB_H
#define MACVIEWER_STB_H
#include <stddef.h>
#include <stdint.h>
/* Software (CPU-only) baseline/progressive JPEG decode to BGRA32, alpha 255.
   Avoids ImageIO's hardware JPEG/scaler path. Returns 1 on success.
   out must hold width*height*4 bytes; width/height must match the stream. */
int macviewer_decode_jpeg_bgra(const uint8_t *data, size_t length,
                               int expected_width, int expected_height,
                               uint8_t *out);
#endif

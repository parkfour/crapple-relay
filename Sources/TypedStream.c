#include "TypedStream.h"
#include <string.h>

// Plain C (no Foundation) so tests/test_attributed_body.py can run it anywhere.
// replay_missed.py:decode_typedstream is the Python twin; keep them in step.
bool TypedStreamFindText(const uint8_t *blob, size_t length,
                         const uint8_t **outText, size_t *outLength) {
    // Header: version 4, then an 11-byte signature that also gives the byte order.
    static const size_t kHeaderLength = 13;
    if (!blob || length < kHeaderLength || blob[0] != 4 || blob[1] != 11) return false;
    bool littleEndian = memcmp(blob + 2, "streamtyped", 11) == 0;
    if (!littleEndian && memcmp(blob + 2, "typedstream", 11) != 0) return false;

    // The first C-string value (type "+", encoded 01 2B) is the attributed
    // string's text; later ones belong to attributes and must not be read.
    size_t i = kHeaderLength;
    while (i + 1 < length && !(blob[i] == 0x01 && blob[i + 1] == 0x2B)) i++;
    i += 2;
    if (i >= length) return false;

    // Length: one byte, or 0x81/0x82 followed by a 16/32-bit integer.
    size_t textLength = blob[i++];
    if (textLength == 0x81 || textLength == 0x82) {
        size_t width = (textLength == 0x81) ? 2 : 4;
        if (width > length - i) return false;
        textLength = 0;
        for (size_t k = 0; k < width; k++) {
            size_t shift = 8 * (littleEndian ? k : width - 1 - k);
            textLength |= (size_t)blob[i + k] << shift;
        }
        i += width;
    } else if (textLength >= 0x80) {
        return false; // reserved typedstream tag, not a length
    }
    if (textLength > length - i) return false;

    *outText = blob + i;
    *outLength = textLength;
    return true;
}

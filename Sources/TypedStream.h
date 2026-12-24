#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/// Locates the message body inside an NSArchiver "typedstream" blob
/// (chat.db message.attributedBody) without deserializing any objects.
/// On success *outText points into `blob` at *outLength bytes of UTF-8.
bool TypedStreamFindText(const uint8_t *blob, size_t length,
                         const uint8_t **outText, size_t *outLength);

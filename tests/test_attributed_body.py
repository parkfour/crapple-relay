#!/usr/bin/env python3
"""Tests attributedBody decoding (Python and C) and replay_missed.get_messages.

Runs anywhere with python3 and a C compiler; needs neither macOS nor a real chat.db.
usage: tests/test_attributed_body.py
"""
import ctypes
import os
import sqlite3
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.dont_write_bytecode = True
sys.path.insert(0, ROOT)
import replay_missed  # noqa: E402

LITTLE = b"\x04\x0bstreamtyped\x81\xe8\x03"
BIG = b"\x04\x0btypedstream\x81\x03\xe8"
# Class chain NSArchiver writes ahead of the string in an NSAttributedString
CLASSES = (b"\x84\x01\x40\x84\x84\x84\x12NSAttributedString\x00\x84\x84\x08NSObject\x00"
           b"\x85\x92\x84\x84\x84\x08NSString\x01\x94\x84\x01\x2b")
# A later attribute key, which is also a C string and must not be picked up
TRAILER = b"\x86\x84\x02iI\x01\x05\x92\x84\x96\x96\x1d__kIMMessagePartAttributeName\x86\x86"


def archive(text, header=LITTLE, order="little"):
    raw = text.encode()
    if len(raw) < 0x80:
        length = bytes([len(raw)])
    elif len(raw) < 0x8000:
        length = b"\x81" + len(raw).to_bytes(2, order)
    else:
        length = b"\x82" + len(raw).to_bytes(4, order)
    return header + CLASSES + length + raw + TRAILER


def load_c_decoder(directory):
    lib_path = os.path.join(directory, "typedstream.so")
    subprocess.run([os.environ.get("CC", "cc"), "-Wall", "-Wextra", "-Werror", "-shared", "-fPIC",
                    os.path.join(ROOT, "Sources/TypedStream.c"), "-o", lib_path], check=True)
    find = ctypes.CDLL(lib_path).TypedStreamFindText
    find.restype = ctypes.c_bool
    find.argtypes = [ctypes.c_char_p, ctypes.c_size_t,
                     ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_size_t)]

    def decode(blob):
        text, length = ctypes.c_void_p(), ctypes.c_size_t()
        if not find(blob, len(blob), ctypes.byref(text), ctypes.byref(length)):
            return ""
        # Same as the Objective-C caller: invalid UTF-8 counts as undecodable
        try:
            return ctypes.string_at(text, length.value).decode()
        except UnicodeDecodeError:
            return ""
    return decode


def test_decoder(name, decode):
    texts = ["", "hello", "\n\nhello", "left\x01+right", "\ufffc", "🎉" * 12, "naïve ↄ"]
    texts += ["a" * n for n in (1, 43, 126, 127, 128, 255, 256, 300, 32767, 32768, 70000)]
    for text in texts:
        assert decode(archive(text)) == text, (name, text[:20], len(text))
        assert decode(archive(text, BIG, "big")) == text, (name, "big-endian", text[:20])

    prefix = LITTLE + CLASSES
    broken = [b"", b"hello", b"\x04\x0b", LITTLE, prefix, b"\x04\x0bnotatyped!!" + CLASSES + b"\x01a",
              prefix + b"\x81", prefix + b"\x81\x01", prefix + b"\x82\x01\x00\x00",
              prefix + b"\x82\xff\xff\xff\xff", prefix + b"\x85", prefix + b"\x05ab", prefix + b"\x01\xff"]
    for blob in broken:
        assert decode(blob) == "", (name, blob)
    full = archive("b" * 300)
    for cut in range(len(prefix) + 303):
        assert decode(full[:cut]) == "", (name, "truncated", cut)


def test_replay(directory):
    path = os.path.join(directory, "chat.db")
    db = sqlite3.connect(path)
    db.executescript("""
        CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid, text, attributedBody BLOB, handle_id, is_from_me, date);
        CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id);
        CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid, chat_identifier, style, display_name);
        CREATE TABLE chat_message_join (chat_id, message_id);
        CREATE TABLE chat_handle_join (chat_id, handle_id);
        CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, filename, mime_type, transfer_name);
        CREATE TABLE message_attachment_join (message_id, attachment_id);
        INSERT INTO handle VALUES (1, '+15551234567');
        INSERT INTO chat VALUES (1, 'any;-;+15551234567', '+15551234567', 45, NULL);
        INSERT INTO chat_handle_join VALUES (1, 1);
    """)
    rows = [("plain", None), (None, archive("\ufffc from body ")), ("", archive("empty text")),
            ("text wins", archive("body loses")), (None, None)]
    for i, (text, body) in enumerate(rows, 1):
        db.execute("INSERT INTO message VALUES (?, ?, ?, ?, 1, 0, 0)", (i, f"GUID-{i}", text, body))
        db.execute("INSERT INTO chat_message_join VALUES (1, ?)", (i,))
    db.commit()
    db.close()

    replay_missed.DB_PATH = path
    payloads = [payload for _, _, payload in replay_missed.get_messages(1)]
    assert [p["message"] for p in payloads] == ["plain", "from body", "empty text", "text wins", ""]
    assert set(payloads[0]) == {
        "sender", "group_chat_id", "correspondent", "from", "participant", "participants", "is_group",
        "chat_identifier", "chat_guid", "group_name", "message",
        "attachment_base64", "attachment_mime", "attachment_name"}


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        test_decoder("python", replay_missed.decode_typedstream)
        test_decoder("c", load_c_decoder(tmp))
        test_replay(tmp)
    print("all passed")

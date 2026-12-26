"""Stands in for the terminal's window: an IBus client with the focus, which reads lines of key names from stdin.

It writes the mode that ibus-hangul tells its client to the file named by TEST_TRUTH, which is what the mark is
compared with.
"""

import os
import sys

import gi

gi.require_version("IBus", "1.0")
from gi.repository import GLib, IBus  # noqa: E402

HANGUL_KEYCODE = 114
OTHER_KEYCODE = 30


def write_truth(prop):
    if prop.get_key() != "InputMode":
        return
    path = os.environ["TEST_TRUTH"]
    with open(path + ".new", "w") as file:
        file.write("한" if prop.get_state() == IBus.PropState.CHECKED else "en")
    os.replace(path + ".new", path)


def on_properties(_context, properties):
    index = 0
    while prop := properties.get(index):
        write_truth(prop)
        index += 1


def on_line(channel, _condition):
    line = channel.readline()
    if not line:
        return False
    for name in line.split():
        keyval = IBus.keyval_from_name(name)
        keycode = HANGUL_KEYCODE if name == "Hangul" else OTHER_KEYCODE
        context.process_key_event(keyval, keycode, 0)
        context.process_key_event(keyval, keycode, IBus.ModifierType.RELEASE_MASK)
    return True


IBus.init()
bus = IBus.Bus()
# IBus gives no keys to a client whose name starts with "fake".
context = bus.create_input_context("terminal")
context.set_capabilities(IBus.Capabilite.FOCUS | IBus.Capabilite.PREEDIT_TEXT | IBus.Capabilite.PROPERTY)
context.connect("register-properties", on_properties)
context.connect("update-property", lambda _context, prop: write_truth(prop))
context.focus_in()
GLib.io_add_watch(sys.stdin, GLib.IO_IN, on_line)
GLib.MainLoop().run()

"""Stands in for the terminal's window: an fcitx5 client that has the focus until it is killed."""

from gi.repository import Gio, GLib

SERVICE = "org.fcitx.Fcitx5"

bus = Gio.bus_get_sync(Gio.BusType.SESSION)
path, _ = bus.call_sync(
    SERVICE,
    "/org/freedesktop/portal/inputmethod",
    "org.fcitx.Fcitx.InputMethod1",
    "CreateInputContext",
    GLib.Variant("(a(ss))", ([("program", "terminal")],)),
    None,
    Gio.DBusCallFlags.NONE,
    -1,
)
bus.call_sync(
    SERVICE, path, "org.fcitx.Fcitx.InputContext1", "FocusIn", None, None, Gio.DBusCallFlags.NONE, -1
)
GLib.MainLoop().run()

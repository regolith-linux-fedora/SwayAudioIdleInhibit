#!/usr/bin/env python3
"""A stand-in for gnome-session's org.gnome.SessionManager that is slow to
answer Inhibit, for tests/late-inhibit-reply.sh.

Usage: slow-session-manager.py DELAY STATE_FILE

Each Inhibit call registers its inhibitor and is answered DELAY seconds after
it arrives, like a busy session manager. Uninhibit releases the inhibitor at
once. As gnome-session does, the inhibitors of a client are dropped when the
client leaves the bus. After every change STATE_FILE is replaced with one line:
"<Inhibit calls received> <Inhibit calls answered> <inhibitors registered>".
"""
import os
import sys

from gi.repository import Gio, GLib

NAME = "org.gnome.SessionManager"
PATH = "/org/gnome/SessionManager"
INTROSPECTION = """
<node>
  <interface name="org.gnome.SessionManager">
    <method name="Inhibit">
      <arg type="s" name="app_id" direction="in"/>
      <arg type="u" name="toplevel_xid" direction="in"/>
      <arg type="s" name="reason" direction="in"/>
      <arg type="u" name="flags" direction="in"/>
      <arg type="u" name="inhibit_cookie" direction="out"/>
    </method>
    <method name="Uninhibit">
      <arg type="u" name="inhibit_cookie" direction="in"/>
    </method>
  </interface>
</node>
"""

delay_ms = int(float(sys.argv[1]) * 1000)
state_file = sys.argv[2]
received = 0
answered = 0
next_cookie = 1
inhibitors = {}  # cookie -> unique name of the client


def write_state():
    tmp = state_file + ".tmp"
    with open(tmp, "w") as f:
        f.write(f"{received} {answered} {len(inhibitors)}\n")
    os.replace(tmp, state_file)


def answer(sender, invocation):
    global answered, next_cookie
    cookie = next_cookie
    next_cookie += 1
    inhibitors[cookie] = sender
    answered += 1
    invocation.return_value(GLib.Variant("(u)", (cookie,)))
    write_state()
    return GLib.SOURCE_REMOVE


def on_method_call(connection, sender, path, interface, method, params,
                   invocation):
    global received
    if method == "Inhibit":
        received += 1
        write_state()
        GLib.timeout_add(delay_ms, answer, sender, invocation)
    elif method == "Uninhibit":
        inhibitors.pop(params.unpack()[0], None)
        invocation.return_value(None)
        write_state()


def on_name_owner_changed(connection, sender, path, interface, signal, params):
    name, old_owner, new_owner = params.unpack()
    if name == old_owner and not new_owner:
        for cookie in [c for c, s in inhibitors.items() if s == name]:
            del inhibitors[cookie]
        write_state()


def on_bus_acquired(connection, name):
    node = Gio.DBusNodeInfo.new_for_xml(INTROSPECTION)
    connection.register_object(PATH, node.interfaces[0], on_method_call)
    connection.signal_subscribe("org.freedesktop.DBus", "org.freedesktop.DBus",
                                "NameOwnerChanged", "/org/freedesktop/DBus",
                                None, Gio.DBusSignalFlags.NONE,
                                on_name_owner_changed)


def on_name_acquired(connection, name):
    write_state()


def on_name_lost(connection, name):
    sys.exit(f"could not own {NAME}")


Gio.bus_own_name(Gio.BusType.SESSION, NAME, Gio.BusNameOwnerFlags.NONE,
                 on_bus_acquired, on_name_acquired, on_name_lost)
GLib.MainLoop().run()

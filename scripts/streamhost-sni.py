#!/usr/bin/env python3
"""Minimalny StatusNotifierWatcher (org.kde.StatusNotifierWatcher).

Po co: Sunshine (Qt) w trybie X11 próbuje postawić ikonę traya przez
StatusNotifierWatcher na sesyjnym D-Busie. Bez watchera tray pada
("Failed to create client: Daemon not running", a w niektórych buildach
kończy się Aborted całego procesu). Na hoście headless prawdziwy panel
nie istnieje, więc watcher przejmuje tylko nazwę na busie i odpowiada
na rejestrację itemów traya — wystarczy, żeby Sunshine żył dalej.

Wymaga: python3-dbus (moduł `dbus`). Bez niego skrypt po prostu kończy.
"""
import dbus
import dbus.service
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib


class Watcher(dbus.service.Object):
    def __init__(self, bus):
        super().__init__(bus, "/StatusNotifierWatcher")
        self.items = []
        self.hosts = []

    @dbus.service.method("org.kde.StatusNotifierWatcher", in_signature="s", out_signature="")
    def RegisterStatusNotifierItem(self, service):
        print(f"[sni] RegisterStatusNotifierItem: {service}", flush=True)
        if service not in self.items:
            self.items.append(service)
        self.StatusNotifierItemRegistered(service)

    @dbus.service.method("org.kde.StatusNotifierWatcher", in_signature="s", out_signature="")
    def RegisterStatusNotifierHost(self, service):
        print(f"[sni] RegisterStatusNotifierHost: {service}", flush=True)
        if service not in self.hosts:
            self.hosts.append(service)
        self.StatusNotifierHostRegistered()

    @dbus.service.signal("org.kde.StatusNotifierWatcher", signature="s")
    def StatusNotifierItemRegistered(self, service):
        pass

    @dbus.service.signal("org.kde.StatusNotifierWatcher")
    def StatusNotifierHostRegistered(self):
        pass

    @dbus.service.method("org.freedesktop.DBus.Properties", in_signature="ss", out_signature="v")
    def Get(self, interface, prop):
        return self.GetAll(interface)[prop]

    @dbus.service.method("org.freedesktop.DBus.Properties", in_signature="s", out_signature="a{sv}")
    def GetAll(self, interface):
        return {
            "RegisteredStatusNotifierItems": dbus.Array(self.items, signature="s"),
            "IsStatusNotifierHostRegistered": dbus.Boolean(bool(self.hosts)),
            "ProtocolVersion": dbus.Int32(0),
        }


def main():
    DBusGMainLoop(set_as_default=True)
    bus = dbus.SessionBus()
    # do_not_queue: jeśli nazwa jest zajęta, kończymy zamiast czekać w kolejce.
    dbus.service.BusName("org.kde.StatusNotifierWatcher", bus=bus, do_not_queue=True)
    Watcher(bus)
    print("[sni] org.kde.StatusNotifierWatcher przejęty", flush=True)
    GLib.MainLoop().run()


if __name__ == "__main__":
    main()

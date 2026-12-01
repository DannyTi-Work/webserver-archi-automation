# Socket directory for per-user tenant nginx (survives reboot).
d /run/web 0755 root root -
d /run/web/__USER__ 0755 __USER__ __USER__ -

# oculus-home-migrate

Moves an existing LUKS home folder to a Btrfs subvolume at its owner's next sign-in, on an encrypted disk
(oculus-desktop/docs ADR 0028).

- `src/`: the service (Vala, with `sys.c` for the Btrfs calls) and `pam_oculus_home_migrate`, which hands it the
  password from the login screen and passes its progress back
- `data/`: the socket and services
- `tests/`: when a home is migrated, when the person is asked, and what a move keeps, also after an interruption
  (`meson test`)

The PAM stack entries, the preset that enables the units and the SELinux policy are part of the OS image
(oculus-desktop/os-image).

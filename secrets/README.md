# `secrets/`

Holds per-build secrets that are **never** committed. Everything in this
directory is gitignored except this README and the `*.example` templates.

## Required files

| File | Purpose | How to produce |
|---|---|---|
| `ssh_authorized_keys` | One public key per line, injected into `~pi/.ssh/authorized_keys` of the image. | `cat ~/.ssh/id_ed25519.pub > secrets/ssh_authorized_keys` |
| `password_hash` | SHA-512 crypt hash for the `pi` user. | `openssl passwd -6 > secrets/password_hash` (you will be prompted twice) |

After creating both files, restrict their permissions:

```bash
chmod 600 secrets/ssh_authorized_keys secrets/password_hash
```

The build script refuses to run if either file is missing or has group/other
read permissions.

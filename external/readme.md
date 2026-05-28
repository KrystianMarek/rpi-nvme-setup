# external soft dependencies

This is where we keep all our soft dependencies. Projects / code / models
we like to look up to or build against, but not depend on at runtime
inside this repository. Treat these as siblings cloned next to the
project; nothing in `external/` is a git submodule, and everything in
this directory is gitignored except this file and `.gitignore` itself.

To pin a known-good revision of any of these, record the commit SHA in
the index below.

## index

### rpi-image-gen

Raspberry Pi's official, declarative image builder (the engine
`scripts/build.sh` drives). Cloned into `external/rpi-image-gen` and
referenced as the first resolver candidate in `scripts/build.sh`.

- <https://github.com/raspberrypi/rpi-image-gen>
- Clone: `git clone https://github.com/raspberrypi/rpi-image-gen.git external/rpi-image-gen`

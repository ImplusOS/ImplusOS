# virglhost — patched virglrenderer for macOS hosts

Two small patches to `virglrenderer`'s `vrend` renderer, and a script that
builds them into `Build/host/virglrenderer`. QEMU started by the `run_*` targets
loads that copy instead of the Homebrew keg (`DYLD_LIBRARY_PATH`, see the
`VIRGL_HOST_PREFIX` block in `Makefile`).

The diagnosis and the before/after measurements are in
`Docs/Others/TODO_Chromium_LinuxABI.md` §25 and §28.

## Why

`-display cocoa,gl=es` hands virglrenderer an **OpenGL ES 3.0** context (ANGLE's
Metal backend). ES 3.0 has multisampled *renderbuffers* but no multisampled
*textures*, so upstream's `FEAT(texture_multisample, 32, 31)` is false and the
capset advertises neither `texture_multisample` nor any
`supported_multisample_formats`. The guest's Mesa then reports
`GL_MAX_SAMPLES = 1`, the guest's ANGLE clamps itself to ES 2.0 (ES 3 needs four
samples on the ES 3 renderbuffer formats), and Chromium — which has no
SwiftShader fallback in this build — gives up on its GPU process:

```
GLES3 is unsupported and ES version fallback is disabled
```

Xorg's glamor only wants GL 2.1, so exactly the same device keeps accelerating
X: "X sees the GPU, Chromium does not".

## The patches

- `0001-vrend-publish-multisampled-textures-on-ES-3.0-hosts.patch`
  Publishes `texture_multisample` on an ES 3.0 host that can multisample a
  renderbuffer, lists the renderable formats in
  `v2.supported_multisample_formats`, and creates multisampled *resources* with
  one sample instead (`vrend_multisample_downgrade()`). The guest gets a real
  ES 3.0 context and correct pixels; MSAA is simply not antialiased. Hosts with
  multisampled textures keep the original meaning of the bit.
  `VIRGL_NO_MSAA_DOWNGRADE=1` opts out.
- `0002-vrend-record-integer-vertex-attribute-masks-without-.patch`
  Records integer vertex-attribute masks when the element state is created,
  instead of only in the GL 4.3 / ES 3.1 vertex-array path. Without it the
  vertex shader declares a float input for a slot that
  `vrend_apply_draw_state` binds with `glVertexAttribIPointer`, and integer
  vertex data — Skia's text geometry — comes out garbled.

Both are host-only: nothing in the guest is faked, and no capability is
invented that the host cannot serve.

## Build

```sh
Tools/virglhost/build.sh        # clone (once) + patch + build + install
make run_uefi_cdrom ARCH=arm64  # uses Build/host/virglrenderer
```

Requirements: `meson`, `ninja`, `python3` (a private venv gets PyYAML),
Homebrew `libepoxy-angle` and `angle`. Overridable with `VIRGL_SRC`,
`VIRGL_COMMIT`, `PREFIX`, `EPOXY_PREFIX`, `ANGLE_PREFIX`.

The patches are generated against upstream `782126ca`; a newer upstream is
likely to need `git am -3` to rebase, and the script reports it rather than
building something unexpected.

## Revert

```sh
rm -rf Build/host/virglrenderer        # run_* go back to the Homebrew keg
```

`/opt/homebrew/opt/virglrenderer` is never touched, so `brew upgrade` and other
tools that link it keep working.

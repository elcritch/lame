# Wayland protocol sources

LAME generates its Nim bindings from the unmodified XML files in this
directory. Each file retains its upstream copyright and permission notice.
Regular builds use the checked-in bindings.

## Regenerate the bindings

Run these commands from the repository root with Nim 2. The first updates
`src/lame/protocol/generated.nim`. The second checks it against a fresh
generation. Both work offline.

```sh
nim r --outdir:build tools/waylandscan.nim
nim r --outdir:build tools/waylandscan.nim --check
```

The XML reader follows the MIT-licensed parser in panno8M's
`wayland-nim`. LAME's emitter generates its own Nim wire codecs.
[Original scanner](https://github.com/panno8M/wayland-nim/blob/c58e58bd6fd6c646cf78f4bf586c655d9f7419d7/src/wayland/scanner.nim) ·
[Scanner license](wayland-nim-LICENSE)

## Upstream versions

| File | Upstream release | SHA-256 |
| --- | --- | --- |
| `wayland.xml` | [Wayland 1.24.0](https://github.com/wayland-mirror/wayland/blob/736d12ac67c20c60dc406dc49bb06be878501f86/protocol/wayland.xml) | `60abb5864546288a660f3d8af0c838fc87c85bb386582da23e52cb8476e9adbf` |
| `xdg-shell.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/stable/xdg-shell/xdg-shell.xml) | `9d9e27038ca722f159a361293f8c6cd270dab907ab52de5b8ecfbb8d6b9651c2` |
| `linux-dmabuf-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/stable/linux-dmabuf/linux-dmabuf-v1.xml) | `ef39de11196083a41e865737f71e89a9ce3d61b94d2dbbed9b156cd89d6bb97f` |
| `xdg-activation-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/staging/xdg-activation/xdg-activation-v1.xml) | `d8418be2d5738d50aff788bef1c7574f33f26659aa045447ff2ef9b78c58fe01` |
| `single-pixel-buffer-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/staging/single-pixel-buffer/single-pixel-buffer-v1.xml) | `4c2cc1355b06a2d2fe68ccb1cf4b72cca51e1ba21c5d3e0c404f577f40d1301e` |
| `xdg-decoration-unstable-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml) | `73101094eedd2295ac48972a2562d6f99881fee68f3d4d403675837434ab7c70` |
| `primary-selection-unstable-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/unstable/primary-selection/primary-selection-unstable-v1.xml) | `d568482ba84df6e531698b1f531810860995ca24d69495427fe43aee6017f52c` |
| `xdg-output-unstable-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/unstable/xdg-output/xdg-output-unstable-v1.xml) | `363d547c3eefe8959160cac903ff90b311d4b183005557d73640d9df2cfd7f79` |
| `viewporter.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/stable/viewporter/viewporter.xml) | `dcb12279a03746301fe490aaed4b38a403485a925abfce2ccfceb644e104fe71` |
| `fractional-scale-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/staging/fractional-scale/fractional-scale-v1.xml) | `5941de5d28f427ecdadddc8623a6f6af0a30b0ab4726847236ba7a7652b81316` |
| `keyboard-shortcuts-inhibit-unstable-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/unstable/keyboard-shortcuts-inhibit/keyboard-shortcuts-inhibit-unstable-v1.xml) | `9117d9e8ec02e9a3c3c55803b41e1227e76986f555f7c12eeb29f796fa63e69b` |
| `presentation-time.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/stable/presentation-time/presentation-time.xml) | `dffac93bcb2bb1d8c385e72b8a8c2c0d4d79a336866322f3ba886dce2b27b1e2` |
| `idle-inhibit-unstable-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/unstable/idle-inhibit/idle-inhibit-unstable-v1.xml) | `c2ac9f002c6669ca6c02eb9b587b8e9108e3ce6deab4a2de58b576f4f864ca38` |
| `xdg-dialog-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/staging/xdg-dialog/xdg-dialog-v1.xml) | `2822956bdf13d51848ff4b5e29c509028c1204c6e06262ee926b001f43a42dbb` |
| `relative-pointer-unstable-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/unstable/relative-pointer/relative-pointer-unstable-v1.xml) | `ab4930dd3084f732b6fdd12ee6dbd0a112a758ed8a57b170366391dbeb1a22ff` |
| `alpha-modifier-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/staging/alpha-modifier/alpha-modifier-v1.xml) | `f0b4a43b9e48783fafdb46319fa72b34a41afd932f8613d7cadaf7203f2ffa35` |
| `cursor-shape-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/staging/cursor-shape/cursor-shape-v1.xml) | `bb57d91e53a79dadab7c612dab87c233393cee73673feefa7442cfbfdd9aed2f` |
| `ext-idle-notify-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/staging/ext-idle-notify/ext-idle-notify-v1.xml) | `e56a9c22684e6b46655f7221b798328e304c1efc8f63f01241a1cf8c070f4c30` |
| `pointer-constraints-unstable-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/unstable/pointer-constraints/pointer-constraints-unstable-v1.xml) | `f980fac900ba1dcfbbe97f588fc17b893926bd2b57624563653a1bfe4d035948` |
| `xdg-foreign-unstable-v2.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/unstable/xdg-foreign/xdg-foreign-unstable-v2.xml) | `625d83fbb068f48e69e739eafde507f10cdfe7480146f3ac10af9a2ddf551c80` |
| `wlr-layer-shell-unstable-v1.xml` | [wlroots 0.20.0](https://gitlab.freedesktop.org/wlroots/wlroots/-/blob/c1d38536c926134698ff2615843e0d4103e84ac4/protocol/wlr-layer-shell-unstable-v1.xml) | `87e0b9c837aecd6977f76f3c47d73088b7159871f5d979dc1840f6cadb5e2ed8` |
| `pointer-gestures-unstable-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/unstable/pointer-gestures/pointer-gestures-unstable-v1.xml) | `5cf5adedae4397b8aebf4d41c8c626112daf87aa689e86316b756e095ecda109` |
| `text-input-unstable-v3.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/unstable/text-input/text-input-unstable-v3.xml) | `2d08f2cddb463e169c23f1c34769de12ae255540e51ee8f515b54667d60b90ba` |
| `ext-session-lock-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/staging/ext-session-lock/ext-session-lock-v1.xml) | `a05df7d95c5e523e457037b3a149484e8064828cda66971f3c7caeb87d597a81` |
| `ext-data-control-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/staging/ext-data-control/ext-data-control-v1.xml) | `293deba5dfdb974fbcf8dcf891a30a51a36a8bba0047dc6bdf6a03194089b7fb` |
| `ext-image-capture-source-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/staging/ext-image-capture-source/ext-image-capture-source-v1.xml) | `eaa9e6c3b9c254762c2d8cbb691192bea777e221f18fbf0ba78c0feb02d54e77` |
| `ext-image-copy-capture-v1.xml` | [wayland-protocols 1.45](https://github.com/wayland-mirror/wayland-protocols/blob/0091197f5c1b1f2c131f1410e99f9c95d50646be/staging/ext-image-copy-capture/ext-image-copy-capture-v1.xml) | `41a446653f788fabb404cab3168c0bd667c1ff4b54f1f0bb1e18810a1f47d73f` |
| `input-method-unstable-v2.xml` | [wlroots 0.20.0](https://gitlab.freedesktop.org/wlroots/wlroots/-/blob/c1d38536c926134698ff2615843e0d4103e84ac4/protocol/input-method-unstable-v2.xml) | `aaf68b2aec481f507a4b915ab7c624bf676495ebb2030eaf207a9c8bcac7630d` |
| `virtual-keyboard-unstable-v1.xml` | [wlroots 0.20.0](https://gitlab.freedesktop.org/wlroots/wlroots/-/blob/c1d38536c926134698ff2615843e0d4103e84ac4/protocol/virtual-keyboard-unstable-v1.xml) | `7ad7870003ecd592cae47dc19d277a609b7f18fd7b7be012623cf3225a7294f5` |
| `river-window-management-v1.xml` | [River 0.5.2](https://codeberg.org/river/river/src/commit/872d9a4938625559e4e03662af985f38e6037d91/protocol/river-window-management-v1.xml) | `2e53b284c06b710e980eeed9d4ad77fbd1eb9ffdebb23ef5b8394933037d7739` |
| `river-xkb-bindings-v1.xml` | [River 0.5.2](https://codeberg.org/river/river/src/commit/872d9a4938625559e4e03662af985f38e6037d91/protocol/river-xkb-bindings-v1.xml) | `5ac514a178395f69391857f10f8486369baf9b435663a8cd582994154715fd95` |

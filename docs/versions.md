# CLAY — source version locks

Single source of truth for every source package in the build. `scripts/fetch-sources.sh`
parses the table below, downloads any missing tarball over HTTPS from its official
upstream, and **fails if a downloaded file's SHA-256 does not match the pinned hash**.

## Rules

1. Change a version only via a documented decision (see `docs/decisions/0002-toolchain.md`),
   then update this table and re-run `scripts/fetch-sources.sh`.
2. Hashes are pinned on 2026-09-18 from official HTTPS mirrors, and since M7 every pin row
   is HTTPS (33 Debian rows used plain `http://deb.debian.org/` and now use the same host
   over TLS). Where a detached signature and a trusted key are both in `sources/`,
   `scripts/fetch-sources.sh` verifies it with `gpgv`; MEASURED 2026-10-17: **16 of 146**
   sources GPG-verified, **3** carry a signature this tree holds no key for (busybox,
   elfutils, shadow) and **127** are sha256-only. See the integrity note below.
3. BusyBox is not required until Phase 3 but is pinned now so the lock is complete.

## Packages (all phases)

| package | version | filename | sha256 | url |
|---------|---------|----------|--------|-----|
| binutils | 2.46.1 | binutils-2.46.1.tar.xz | e127a709cba24c76de8936cb7083dd768f28cd37eb010492e2f19b71eb1294e4 | https://ftp.gnu.org/gnu/binutils/binutils-2.46.1.tar.xz |
| gcc | 15.3.0 | gcc-15.3.0.tar.xz | fa59c1beef8995f27c4d71c1df227587189315d3e6faff1bb4306e61b0c530eb | https://ftp.gnu.org/gnu/gcc/gcc-15.3.0/gcc-15.3.0.tar.xz |
| gmp | 6.3.0 | gmp-6.3.0.tar.xz | a3c2b80201b89e68616f4ad30bc66aee4927c3ce50e33929ca819d5c43538898 | https://ftp.gnu.org/gnu/gmp/gmp-6.3.0.tar.xz |
| mpfr | 4.2.2 | mpfr-4.2.2.tar.xz | b67ba0383ef7e8a8563734e2e889ef5ec3c3b898a01d00fa0a6869ad81c6ce01 | https://ftp.gnu.org/gnu/mpfr/mpfr-4.2.2.tar.xz |
| mpc | 1.4.1 | mpc-1.4.1.tar.xz | 91204cd32f164bd3b7c992d4a6a8ce6519511aadab30f78b6982d0bf8d73e931 | https://ftp.gnu.org/gnu/mpc/mpc-1.4.1.tar.xz |
| glibc | 2.44 | glibc-2.44.tar.xz | 37f600f2bef3c5e8300147059568b2a2e40a7ad6ccc65ce942556d49429cc667 | https://ftp.gnu.org/gnu/glibc/glibc-2.44.tar.xz |
| linux | 6.12.110 | linux-6.12.110.tar.xz | 8cee19e1839bb6ff4d5254d761933ae6ab670492d5ed030e09a80538320d5c4c | https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.12.110.tar.xz |
| busybox | 1.38.0 | busybox-1.38.0.tar.bz2 | 34f9ea6ff8636f2c9241153b9114eefa9e65674a45318ae1ef95bb5f31c53bb2 | https://busybox.net/downloads/busybox-1.38.0.tar.bz2 |
| grub | 2.14 | grub-2.14.tar.xz | bc8d3c73535b8838d8c8e2654d73edc4e6ae8c8acdb45d5df5dc9a1547446d43 | https://ftp.gnu.org/gnu/grub/grub-2.14.tar.xz |
| m4 | 1.4.19 | m4-1.4.19.tar.xz | 63aede5c6d33b6d9b13511cd0be2cac046f2e70fd0a07aa9573a04a82783af96 | https://ftp.gnu.org/gnu/m4/m4-1.4.19.tar.xz |
| ncurses | 6.5 | ncurses-6.5.tar.gz | 136d91bc269a9a5785e5f9e980bc76ab57428f604ce3e5a5a90cebc767971cc6 | https://invisible-island.net/archives/ncurses/ncurses-6.5.tar.gz |
| bash | 5.3 | bash-5.3.tar.gz | 0d5cd86965f869a26cf64f4b71be7b96f90a3ba8b3d74e27e8e9d9d5550f31ba | https://ftp.gnu.org/gnu/bash/bash-5.3.tar.gz |
| coreutils | 9.7 | coreutils-9.7.tar.xz | e8bb26ad0293f9b5a1fc43fb42ba970e312c66ce92c1b0b16713d7500db251bf | https://ftp.gnu.org/gnu/coreutils/coreutils-9.7.tar.xz |
| diffutils | 3.11 | diffutils-3.11.tar.xz | a73ef05fe37dd585f7d87068e4a0639760419f810138bd75c61ddaa1f9e2131e | https://ftp.gnu.org/gnu/diffutils/diffutils-3.11.tar.xz |
| file | 5.46 | file-5.46.tar.gz | c9cc77c7c560c543135edc555af609d5619dbef011997e988ce40a3d75d86088 | https://astron.com/pub/file/file-5.46.tar.gz |
| findutils | 4.10.0 | findutils-4.10.0.tar.xz | 1387e0b67ff247d2abde998f90dfbf70c1491391a59ddfecb8ae698789f0a4f5 | https://ftp.gnu.org/gnu/findutils/findutils-4.10.0.tar.xz |
| gawk | 5.3.2 | gawk-5.3.2.tar.xz | f8c3486509de705192138b00ef2c00bbbdd0e84c30d5c07d23fc73a9dc4cc9cc | https://ftp.gnu.org/gnu/gawk/gawk-5.3.2.tar.xz |
| grep | 3.12 | grep-3.12.tar.xz | 2649b27c0e90e632eadcd757be06c6e9a4f48d941de51e7c0f83ff76408a07b9 | https://ftp.gnu.org/gnu/grep/grep-3.12.tar.xz |
| gzip | 1.14 | gzip-1.14.tar.xz | 01a7b881bd220bfdf615f97b8718f80bdfd3f6add385b993dcf6efd14e8c0ac6 | https://ftp.gnu.org/gnu/gzip/gzip-1.14.tar.xz |
| make | 4.4.1 | make-4.4.1.tar.gz | dd16fb1d67bfab79a72f5e8390735c49e3e8e70b4945a15ab1f81ddb78658fb3 | https://ftp.gnu.org/gnu/make/make-4.4.1.tar.gz |
| patch | 2.7.6 | patch-2.7.6.tar.xz | ac610bda97abe0d9f6b7c963255a11dcb196c25e337c61f94e4778d632f1d8fd | https://ftp.gnu.org/gnu/patch/patch-2.7.6.tar.xz |
| sed | 4.9 | sed-4.9.tar.xz | 6e226b732e1cd739464ad6862bd1a1aba42d7982922da7a53519631d24975181 | https://ftp.gnu.org/gnu/sed/sed-4.9.tar.xz |
| tar | 1.35 | tar-1.35.tar.xz | 4d62ff37342ec7aed748535323930c7cf94acf71c3591882b26a7ea50f3edc16 | https://ftp.gnu.org/gnu/tar/tar-1.35.tar.xz |
| xz | 5.6.4 | xz-5.6.4.tar.xz | 829ccfe79d769748f7557e7a4429a64d06858e27e1e362e25d01ab7b931d9c95 | https://tukaani.org/xz/xz-5.6.4.tar.xz |
| python | 3.12.12 | Python-3.12.12.tar.xz | fb85a13414b028c49ba18bbd523c2d055a30b56b18b92ce454ea2c51edc656c4 | https://www.python.org/ftp/python/3.12.12/Python-3.12.12.tar.xz |
| bison | 3.8.2 | bison-3.8.2.tar.xz | 9bba0214ccf7f1079c5d59210045227bcf619519840ebfa80cd3849cff5a5bf2 | https://ftp.gnu.org/gnu/bison/bison-3.8.2.tar.xz |
| flex | 2.6.4 | flex-2.6.4.tar.gz | e87aae032bf07c26f85ac0ed3250998c37621d95f8bd748b31f15b33c45ee995 | https://github.com/westes/flex/releases/download/v2.6.4/flex-2.6.4.tar.gz |
| bc | 1.08.1 | bc-1.08.1.tar.xz | 515430115b3334c636317503460a0950dff79940aa3259ce2c1aa67c2881d023 | https://ftp.gnu.org/gnu/bc/bc-1.08.1.tar.xz |
| zlib | 1.3.1 | zlib-1.3.1.tar.xz | 38ef96b8dfe510d42707d9c781877914792541133e1870841463bfa73f883e32 | https://github.com/madler/zlib/releases/download/v1.3.1/zlib-1.3.1.tar.xz |
| elfutils | 0.196 | elfutils-0.196.tar.bz2 | fd5cc6b77ad6773cac93cb3f415f9318ac3b3455eecf801f6b4a742c4f6c7209 | https://sourceware.org/elfutils/ftp/0.196/elfutils-0.196.tar.bz2 |
| bzip2 | 1.0.8 | bzip2-1.0.8.tar.gz | ab5a03176ee106d3f0fa90e381da478ddae405918153cca248e682cd0c4a2269 | https://sourceware.org/pub/bzip2/bzip2-1.0.8.tar.gz |
| pkgconf | 2.3.0 | pkgconf-2.3.0.tar.xz | 3a9080ac51d03615e7c1910a0a2a8df08424892b5f13b0628a204d3fcce0ea8b | https://distfiles.dereferenced.org/pkgconf/pkgconf-2.3.0.tar.xz |
| perl | 5.44.0 | perl-5.44.0.tar.gz | 3b855066b92491cb40e86affb1ca57d1a388aa43e51b91c7806a32c2f65f96c3 | https://cpan.metacpan.org/authors/id/L/LE/LEONT/perl-5.44.0.tar.gz |
| go | 1.22.5 | go1.22.5.linux-amd64.tar.gz | 904b924d435eaea086515bc63235b192ea441bd8c9b198c507e85009e6e4c7f0 | https://go.dev/dl/go1.22.5.linux-amd64.tar.gz |
| utillinux | 2.42.3 | util-linux-2.42.3.tar.xz | 66ac7c0e725278eb2b039e3104f2c91119341d941b41bac7a285c695f940bd57 | https://cdn.kernel.org/pub/linux/utils/util-linux/v2.42/util-linux-2.42.3.tar.xz |
| iproute2 | 7.2.0 | iproute2-7.2.0.tar.xz | 4c2fa124c2cf0afd7ca34d1eeacba6ba048a56f6374e2aab93dafbdbd4eea9c0 | https://cdn.kernel.org/pub/linux/utils/net/iproute2/iproute2-7.2.0.tar.xz |
| e2fsprogs | 1.47.4 | e2fsprogs-1.47.4.tar.xz | fd5bf388cbdbe006a3d3b318d983b2948382440acc85a87f1e7d108653e8db0b | https://cdn.kernel.org/pub/linux/kernel/people/tytso/e2fsprogs/v1.47.4/e2fsprogs-1.47.4.tar.xz |
| procps | 4.0.7 | procps-ng-4.0.7.tar.xz | 9d2021f47a4501c667862c9942a92d1953694b21d11bcd1702e83eb594e3d67d | https://sourceforge.net/projects/procps-ng/files/Production/procps-ng-4.0.7.tar.xz/download |
| vim | 9.2.1122 | vim-9.2.1122.tar.gz | 58f681aaa4e78db76952239979d9b13f78de236f61b27a9b4da490fbdf7a70ea | https://github.com/vim/vim/archive/v9.2.1122.tar.gz |
| nano | 9.2 | nano-9.2.tar.xz | 05ecb99247b782e8a5b3a25ed4101dd034b0236902f7449bc9795b717642f7e9 | https://ftp.gnu.org/gnu/nano/nano-9.2.tar.xz |
| mandoc | 1.14.6 | mandoc-1.14.6.tar.gz | 8bf0d570f01e70a6e124884088870cbed7537f36328d512909eb10cd53179d9c | https://mandoc.bsd.lv/snapshots/mandoc-1.14.6.tar.gz |
| manpages | 6.19 | man-pages-6.19.tar.xz | 88a7c42ad2e03d8b96dc72d95e451f2d875ff0f43103a8eb8ac8242133bdcb05 | https://www.kernel.org/pub/linux/docs/man-pages/man-pages-6.19.tar.xz |
| libxcrypt | 4.5.2 | libxcrypt-4.5.2.tar.xz | 71513a31c01a428bccd5367a32fd95f115d6dac50fb5b60c779d5c7942aec071 | https://github.com/besser82/libxcrypt/releases/download/v4.5.2/libxcrypt-4.5.2.tar.xz |
| shadow | 4.20.2 | shadow-4.20.2.tar.xz | b89f432b75ae55a2d852b446d0365484795fdf533ab97d550e325fa15594a224 | https://github.com/shadow-maint/shadow/releases/download/4.20.2/shadow-4.20.2.tar.xz |
| meson | 1.12.1 | meson-1.12.1.tar.gz | ab0a6ca09f8ef70c564c8241fb5a23957886a0b53fb58412b5e07eaf07dba743 | https://github.com/mesonbuild/meson/releases/download/1.12.1/meson-1.12.1.tar.gz |
| ninja | 1.13.2 | ninja-1.13.2.tar.gz | 974d6b2f4eeefa25625d34da3cb36bdcebe7fbce40f4c16ac0835fd1c0cbae17 | https://github.com/ninja-build/ninja/archive/refs/tags/v1.13.2.tar.gz |
| libffi | 3.8.0 | libffi-3.8.0.tar.gz | 7da3e2d9a171eb0a038f592ecad3ff2bb2550f3496d87b3b29ad0cf4430c0db4 | https://github.com/libffi/libffi/releases/download/v3.8.0/libffi-3.8.0.tar.gz |
| expat | 2.8.5 | expat-2.8.5.tar.bz2 | 952c03c33a6b337f12dae7a9b0f9dee86f867550d35c994d6bdaaddd37dc8454 | https://github.com/libexpat/libexpat/releases/download/R_2_8_5/expat-2.8.5.tar.bz2 |
| mako | 1.4.3 | mako-1.4.3.tar.gz | cd6537fe88d5fec315c55c2f8529bc4ce7a9a352ad7db3eeaa6a66e2dd4ec37a | https://files.pythonhosted.org/packages/5a/09/e07c4b5579a79f4b16f8d4f29f6c54514ac787c4ad506b8c4f28a0e6b0bf/mako-1.4.3.tar.gz |
| packaging | 26.3 | packaging-26.3.tar.gz | 94edc256424af38762eb31306eed28beb9f0efc50a8837492c9d6fd6004aed79 | https://files.pythonhosted.org/packages/7d/fa/3944b40b07da9ce895c0e6303a5ab7d53da063554f534556b134a54d6093/packaging-26.3.tar.gz |
| setuptools | 84.0.0 | setuptools-84.0.0.tar.gz | f4695c21257f0d9b537ec2692c941d02ee143b7cc1276941349a546573b2ef73 | https://files.pythonhosted.org/packages/6d/44/f5da03a8ef95d369145c5bb53050e7877c9f3d312e128605fd9504829143/setuptools-84.0.0.tar.gz |
| pyyaml | 6.0.3 | pyyaml-6.0.3.tar.gz | d76623373421df22fb4cf8817020cbb7ef15c725b9d5e45f17e189bfc384190f | https://files.pythonhosted.org/packages/05/8e/961c0007c59b8dd7729d542c61a4d537767a59645b82a0b521206e1e25c2/pyyaml-6.0.3.tar.gz |
| pygments | 2.21.0 | pygments-2.21.0.tar.gz | 610ca751c9bc2492b38eb9a38a7fbc93edbbb2d7182edaf34e66ae493dee5c8c | https://files.pythonhosted.org/packages/49/2e/ced460408999b33da6b31b0021b0f37d329e202d4169aeb164493778f25b/pygments-2.21.0.tar.gz |
| markupsafe | 3.0.3 | markupsafe-3.0.3.tar.gz | 722695808f4b6457b320fdc131280796bdceb04ab50fe1795cd540799ebe1698 | https://files.pythonhosted.org/packages/7e/99/7690b6d4034fffd95959cbe0c02de8deb3098cc577c67bb6a24fe5d7caa7/markupsafe-3.0.3.tar.gz |
| libdrm | 2.4.134 | libdrm-2.4.134.tar.xz | ac5e74d157830eb8bee44c6a6bf3ad49774ef0dd2a72bdad74a8f20308b52a95 | https://dri.freedesktop.org/libdrm/libdrm-2.4.134.tar.xz |
| wayland | 1.26.0 | wayland-1.26.0.tar.xz | 64176eaa46e4969903e286f8e5ef8331affc17fdf03ac9b58381d2b23162b7a3 | https://gitlab.freedesktop.org/wayland/wayland/-/releases/1.26.0/downloads/wayland-1.26.0.tar.xz |
| waylandprotocols | 1.49 | wayland-protocols-1.49.tar.xz | ec4c8f74942d6dff7ace8b4ce4764f0ef9ff618a935d974ea77edee2ad240b14 | https://gitlab.freedesktop.org/wayland/wayland-protocols/-/releases/1.49/downloads/wayland-protocols-1.49.tar.xz |
| pixman | 0.46.4 | pixman-0.46.4.tar.xz | a098c33924754ad43f981b740f6d576c70f9ed1006e12221b1845431ebce1239 | https://cairographics.org/releases/pixman-0.46.4.tar.xz |
| jinja2 | 3.1.6 | jinja2-3.1.6.tar.gz | 0137fb05990d35f1275a587e9aee6d56da821fc83491a0fb838183be43f66d6d | https://files.pythonhosted.org/packages/source/j/jinja2/jinja2-3.1.6.tar.gz |

### Phase 14 — audio: ALSA, PipeWire, WirePlumber

`alsa-lib` gives PipeWire's ALSA backend its PCM plugin API; PipeWire is the
audio server; WirePlumber is the session manager. They are three separate
daemons speaking over the session bus built in the previous step.

**PipeWire must not bundle WirePlumber, and its own defaults try to make it
do so.** `session-managers` defaults to `['wireplumber']`, and `src/daemon/
meson.build` then calls `subproject('wireplumber', required: true)` — which would
fetch the `wireplumber.wrap` at `revision = master` from gitlab.freedesktop.org
(Anubis-walled, and unreproducible even if reachable). CLAY therefore sets
`-Dsession-managers=[]` and runs the two as independent processes talking over
D-Bus, which is how the real session-manager protocol works; PipeWire never
links WirePlumber.

PipeWire also ships `libcamera.wrap`, `media-session.wrap` and
`webrtc-audio-processing.wrap`. The first is vestigial (requested with
`required:` and no `fallback:`, so meson never downloads it), but video and
echo-cancel are disabled outright rather than left to `auto`.

**WirePlumber needs Lua, but not for the reason you would expect.** Its
`system-lua` option defaults to false, which would `subproject('lua')` the 5.5.0
wrap from lua.org plus a wrapdb patch. The obvious justification — that
WirePlumber's configuration is Lua — is **wrong for 0.5**: `src/main.c` only
searches for `main.lua.d` to emit a deprecation notice, because

> Lua configuration files are NOT supported in WirePlumber 0.5.

The 0.5 configuration is built in (`src/scripts/`, shipped as components). Lua is
still a hard build dependency because `daemon = true` *requires*
`modules = true` (`meson.build:58`), and `modules` builds
`module-lua-scripting` unconditionally, which links `liblua`. Lua is therefore
for *user* scripts only — but it is not optional.

That module is linked into a **shared object**, so the static `liblua.a` must be
built with `-fPIC`; and because meson does not consult `Libs.private` for a
non-static `dependency()`, the generated `lua5.4.pc` must put `-lm` in `Libs`,
not `Libs.private`. Lua ships no `.pc` file at all, so the driver generates one
— the same class of upstream packaging defect as hwdata.

| package | version | filename | sha256 | url |
|---------|---------|----------|--------|-----|
| lua | 5.4.9 | lua-5.4.9.tar.gz | 2335b6c582a52654f94612bf10d2f4672805d05329aa6568b1d8cd9e5c6fb8e6 | https://deb.debian.org/debian/pool/main/l/lua5.4/lua5.4_5.4.9.orig.tar.gz |
| alsalib | 1.2.16 | alsa-lib-1.2.16.tar.bz2 | 122b1e3166d55fe19bcde656535d7a36f2ab10e66c72c6ad2f43f20ffded0a96 | https://deb.debian.org/debian/pool/main/a/alsa-lib/alsa-lib_1.2.16.orig.tar.bz2 |
| pipewire | 1.6.9 | pipewire-1.6.9.tar.gz | a0012db8aaca4448fd205035e07d264235e4a4fe50713085fc4a6899e738a298 | https://deb.debian.org/debian/pool/main/p/pipewire/pipewire_1.6.9.orig.tar.gz |
| wireplumber | 0.5.17 | wireplumber-0.5.17.tar.gz | 41999be7bcbf07502d69e4cfe1ffde4cb7f8e3676d8a5b6aad5f956428f1ffe8 | https://deb.debian.org/debian/pool/main/w/wireplumber/wireplumber_0.5.17.orig.tar.gz |
| libpng | 1.6.50 | libpng-1.6.50.tar.xz | 4df396518620a7aa3651443e87d1b2862e4e88cad135a8b93423e01706232307 | https://download.sourceforge.net/libpng/libpng-1.6.50.tar.xz |
| cairo | 1.18.6 | cairo-1.18.6.tar.xz | 1c767308174337a74694da0f3ec069c271452163a1ef4540964c50c301f157d4 | https://cairographics.org/releases/cairo-1.18.6.tar.xz |
| libevdev | 1.13.7 | libevdev-1.13.7.tar.xz | 0caf824971108f15bb2ad356433bae198d7d3bf1e82d43f63626e069e060bfa6 | https://www.freedesktop.org/software/libevdev/libevdev-1.13.7.tar.xz |
| libudevzero | 1.0.5 | libudev-zero-1.0.5.tar.gz | bf4372f79ddbe6b0e266a3d2994ffac7018a7edf4f87632aecb5176565d96138 | https://github.com/illiliti/libudev-zero/archive/refs/tags/1.0.5.tar.gz |
| libinput | 1.32.0 | libinput-1.32.0.tar.gz | 7dd6c1ca964c86eb6810ccd6639cda634e68bdca43bf3afec39e94e942fac8d4 | https://gitlab.freedesktop.org/libinput/libinput/-/archive/1.32.0/libinput-1.32.0.tar.gz |
| libxkbcommon | 1.13.2 | libxkbcommon-1.13.2.tar.gz | acc4d5f7c3cbba5f9f8d08d8bdbeede84ecede46792f47929aa9321873385528 | https://github.com/xkbcommon/libxkbcommon/archive/refs/tags/xkbcommon-1.13.2.tar.gz |
| seatd | 0.9.3 | seatd-0.9.3.tar.gz | 302564d54d8e28191fadfd734f2675ecb0c9e0615a58011b89ef15dfa4dbaa96 | https://git.sr.ht/~kennylevinsen/seatd/archive/0.9.3.tar.gz |
| libglvnd | 1.7.0 | libglvnd-1.7.0.tar.gz | 8797914ff69e62d7d89b331cab311b29fff5cfaddae5aae09695a7ccbaf353d7 | https://gitlab.freedesktop.org/glvnd/libglvnd/-/archive/v1.7.0/libglvnd-1.7.0.tar.gz |
| freetype | 2.13.3 | freetype-2.13.3.tar.xz | 0550350666d427c74daeb85d5ac7bb353acba5f76956395995311a9c6f063289 | https://download.savannah.gnu.org/releases/freetype/freetype-2.13.3.tar.xz |
| gperf | 3.1 | gperf-3.1.tar.gz | 588546b945bba4b70b6a3a616e80b4ab466e3f33024a352fc2198112cdbb3ae2 | https://ftp.gnu.org/gnu/gperf/gperf-3.1.tar.gz |
| fontconfig | 2.15.0 | fontconfig-2.15.0.tar.xz | 63a0658d0e06e0fa886106452b58ef04f21f58202ea02a94c39de0d3335d7c0e | https://www.freedesktop.org/software/fontconfig/release/fontconfig-2.15.0.tar.xz |
| pcre2 | 10.45 | pcre2-10.45.tar.gz | 0e138387df7835d7403b8351e2226c1377da804e0737db0e071b48f07c9d12ee | https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.45/pcre2-10.45.tar.gz |
| glib | 2.84.0 | glib-2.84.0.tar.xz | f8823600cb85425e2815cfad82ea20fdaa538482ab74e7293d58b3f64a5aff6a | https://download.gnome.org/sources/glib/2.84/glib-2.84.0.tar.xz |
| harfbuzz | 8.5.0 | harfbuzz-8.5.0.tar.xz | 77e4f7f98f3d86bf8788b53e6832fb96279956e1c3961988ea3d4b7ca41ddc27 | https://github.com/harfbuzz/harfbuzz/releases/download/8.5.0/harfbuzz-8.5.0.tar.xz |
| fribidi | 1.0.16 | fribidi-1.0.16.tar.xz | 1b1cde5b235d40479e91be2f0e88a309e3214c8ab470ec8a2744d82a5a9ea05c | https://github.com/fribidi/fribidi/releases/download/v1.0.16/fribidi-1.0.16.tar.xz |
| pango | 1.54.0 | pango-1.54.0.tar.xz | 8a9eed75021ee734d7fc0fdf3a65c3bba51dfefe4ae51a9b414a60c70b2d1ed8 | https://download.gnome.org/sources/pango/1.54/pango-1.54.0.tar.xz |
| dejavufonts | 2.37 | dejavu-fonts-ttf-2.37.tar.bz2 | fa9ca4d13871dd122f61258a80d01751d603b4d3ee14095d65453b4e846e17d7 | https://github.com/dejavu-fonts/dejavu-fonts/releases/download/version_2_37/dejavu-fonts-ttf-2.37.tar.bz2 |
| hwdata | 0.411 | hwdata-0.411.tar.gz | 0b0508d1f17014aeb216f1cab9216f1377fd7c211ac94e0498c234e1e4a468d5 | https://deb.debian.org/debian/pool/main/h/hwdata/hwdata_0.411.orig.tar.gz |
| libdisplayinfo | 0.2.0 | libdisplay-info-0.2.0.tar.gz | f7331fcaf5527251b84c8fb84238d06cd2f458422ce950c80e86c72927aa8c2b | https://gitlab.freedesktop.org/emersion/libdisplay-info/-/archive/0.2.0/libdisplay-info-0.2.0.tar.gz |
| wlroots | 0.19.0 | wlroots-0.19.0.tar.gz | 967f3112c82e8ea18cbdc513e22196b30ccc9fad3fb836f1cff80312c66fab96 | https://gitlab.freedesktop.org/wlroots/wlroots/-/archive/0.19.0/wlroots-0.19.0.tar.gz |
| jsonc | 0.19 | json-c-0.19.tar.gz | 37ad0249902e301bd9052bf712e511fcc6acff4ecaad4b5900aad9ce564e26de | https://github.com/json-c/json-c/releases/download/json-c-0.19-20260627/json-c-0.19.tar.gz |
| sway | 1.11 | sway-1.11.tar.gz | 034ec4519326d6af5275814700dde46e852c5174614109affe4c86b2fbee062a | https://github.com/swaywm/sway/archive/refs/tags/1.11.tar.gz |
| xkeyboardconfig | 2.48 | xkeyboard-config-2.48.tar.xz | b77041324f0109f77161ee43743fe04baa485866af8460d31e476ad3f7648fd5 | https://deb.debian.org/debian/pool/main/x/xkeyboard-config/xkeyboard-config_2.48.orig.tar.xz |
| swaybg | 1.2.2 | swaybg-1.2.2.tar.xz | 5fecf4cc1d6c961d93e3d6591a6481d3cc5a3e9af411bd2edd165eb4ba80e7ea | https://deb.debian.org/debian/pool/main/s/swaybg/swaybg_1.2.2.orig.tar.xz |

### Phase 14 — D-Bus (bus1 `c-util` chain + broker + client library)

`dbus-broker` declares all seven `c-util` libraries as **meson wrap-git subprojects**,
which cannot work in CLAY's hermetic chroot (meson would try to download them, and
there is no network). They are therefore real, pinned packages here. Upstream pins
each wrap to a *branch* (`revision = v1`/`v3`), which is not reproducible, so each is
pinned to a release tag instead — the newest tag that satisfies dbus-broker's
declared minimum.

| package | version | filename | sha256 | url |
|---------|---------|----------|--------|-----|
| cstdaux | 1.6.0 | cutil-c-stdaux-v1.6.0.tar.gz | 2ee2b7604a18b919f97f4357e61219520ec0b6e73f4d64ed9902cf1b5af047df | https://github.com/c-util/c-stdaux/archive/refs/tags/v1.6.0.tar.gz |
| cini | 1.1.0 | cutil-c-ini-v1.1.0.tar.gz | df01f3e2bd20a3857d9b9d7e4d13c6bf6cda69580ca110e7e41f14ad5423c950 | https://github.com/c-util/c-ini/archive/refs/tags/v1.1.0.tar.gz |
| clist | 3.1.0 | cutil-c-list-v3.1.0.tar.gz | 7d5b12166859bd729404cba8da575ae47952cbb97d650c5bbe50559c03631e4b | https://github.com/c-util/c-list/archive/refs/tags/v3.1.0.tar.gz |
| crbtree | 3.2.0 | cutil-c-rbtree-v3.2.0.tar.gz | 5440bdce011e37c63e5b8b56c1ecbefc26b08d3e83c9fa2cb94762e7a6fc8749 | https://github.com/c-util/c-rbtree/archive/refs/tags/v3.2.0.tar.gz |
| cdvar | 1.2.0 | cutil-c-dvar-v1.2.0.tar.gz | e4b0661e29611eccccbca122f91e9c0cb161e8c44382f80a77f1b95a0007c264 | https://github.com/c-util/c-dvar/archive/refs/tags/v1.2.0.tar.gz |
| cshquote | 1.1.0 | cutil-c-shquote-v1.1.0.tar.gz | 396fddb4ad0855ae0c68ac104b9a7efd10d92c72eac60ba29e94abdb6dca3279 | https://github.com/c-util/c-shquote/archive/refs/tags/v1.1.0.tar.gz |
| cutf8 | 1.1.0 | cutil-c-utf8-v1.1.0.tar.gz | 8f948eaaa4ac69393adf96632fd06174ca1531bb4bb0728355281411b87bdf7d | https://github.com/c-util/c-utf8/archive/refs/tags/v1.1.0.tar.gz |
| dbusbroker | 37 | dbus-broker-37.tar.gz | c842f844cd052ef1ffacb11da41812c5801c6d1e32450ce26410f1a5143d71bc | https://github.com/bus1/dbus-broker/archive/refs/tags/v37.tar.gz |
| dbus | 1.16.2 | dbus-1.16.2.tar.xz | 0ba2a1a4b16afe7bceb2c07e9ce99a8c2c3508e5dec290dbb643384bd6beb7e2 | https://deb.debian.org/debian/pool/main/d/dbus/dbus_1.16.2.orig.tar.xz |

### Phase 14 — sd-bus, and the packages systemd's build insists on

`libpipewire` (Phase 14 Step 2) links `libsystemd` for sd-bus, and
`dbus-broker-launch` needs it too, so CLAY needs sd-bus regardless of how the
bus is wired. sd-bus ships only inside systemd, so systemd is configured and
built, and **only** `libsystemd.so` + headers + `libsystemd.pc` are packaged —
not the ~200 binaries, units, sysusers and tmpfiles.

systemd's `meson.build` makes three demands unconditionally, none of which have
a disable switch:

- **`sys/capability.h`** — an unconditional `error()` at `meson.build:761`.
  Resolved by building **libcap**.
- **`crypt(3)`** — an `error()` at `meson.build:1068`. Resolved by
  **libxcrypt**, which CLAY already packages; its driver block now
  live-installs so downstream `meson` runs can find `libcrypt.pc`.
- **python3 `jinja2`** — `find_installation('python3', modules:['jinja2'])`.
  Resolved by building **jinja2**, whose pin already existed in the table above
  (it was pinned but never built); its own dependency, MarkupSafe 3.0.3, is a
  Phase 13 package.

`jinja2` is only used to render *data* files (units, sysusers, sysctl, tmpfiles,
an sshd dropin) — none of which are part of `libsystemd.so`, and all of which are
discarded. It is still built rather than patching systemd to skip it, because
patching a 16 MB upstream build to omit a dependency is a worse trade than
building one small pure-Python package.

| package | version | filename | sha256 | url |
|---------|---------|----------|--------|-----|
| libcap | 2.78 | libcap-2.78.tar.xz | 0d621e562fd932ccf67b9660fb018e468a683d7b827541df27813228c996bb11 | https://deb.debian.org/debian/pool/main/libc/libcap2/libcap2_2.78.orig.tar.xz |
| sdlib | 257.13 | systemd-257.13.tar.gz | 1eb7d5f9ff8a426ff880a3cded9ce819613ba8003ac5ddde9eca162f14ddabe7 | https://deb.debian.org/debian/pool/main/s/systemd/systemd_257.13.orig.tar.gz |
| tllist | 1.1.0 | tllist-1.1.0.tar.gz | 85d33ecfa67b47ddf9586fda37b74d6f09c5b630275efdda6ab9d044e5da0ac2 | https://deb.debian.org/debian/pool/main/t/tllist/tllist_1.1.0.orig.tar.gz |
| libutf8proc | 2.11.3 | libutf8proc-2.11.3.tar.gz | abfed50b6d4da51345713661370290f4f4747263ee73dc90356299dfc7990c78 | https://deb.debian.org/debian/pool/main/u/utf8proc/utf8proc_2.11.3.orig.tar.gz |
| scdoc | 1.11.5 | scdoc-1.11.5.tar.xz | f494b538e1d92490026a9cdd40b58e3025553e69dd524f3f12befd6fb1e3ed27 | https://deb.debian.org/debian/pool/main/s/scdoc/scdoc_1.11.5.orig.tar.xz |
| fcft | 3.3.3 | fcft-3.3.3.tar.xz | 67c587e9400405749c700d6f19e5bf6f1607195e5740f90688425073451c6983 | https://deb.debian.org/debian/pool/main/f/fcft/fcft_3.3.3.orig.tar.xz |
| foot | 1.28.0 | foot-1.28.0.tar.gz | 4296be402b5684d049534598e69db92b918f92beac9dab76b585207045f0b037 | https://codeberg.org/dnkl/foot/archive/1.28.0.tar.gz |
| mako | 1.11.0 | mako-1.11.0.tar.gz | e97eb5bd0dc6a9159019949f48b3db4e8781b56bd6377bd65827e1cb440a7def | https://github.com/emersion/mako/releases/download/v1.11.0/mako-1.11.0.tar.gz |
| mesa | 23.3.6 | mesa-23.3.6.tar.xz | cd3d6c60121dea73abbae99d399dc2facaecde1a8c6bd647e6d85410ff4b577b | https://mesa.freedesktop.org/archive/mesa-23.3.6.tar.xz |

### Phase 14 — portals (unprivileged session, Step 3)

`xdg-desktop-portal` is the only name clients talk to
(`org.freedesktop.portal.Desktop`); `xdg-desktop-portal-wlr` is a *backend* that
implements the Wayland-specific interfaces (ScreenCast, Screenshot) by talking to
sway over D-Bus. Both are required: the frontend alone names the bus object but
fails every call, and the backend alone never owns the well-known name.

**The wlr backend needs `libpipewire-0.3 >= 0.3.62`**, which the audio step already
provides — screen capture streams into the session's PipeWire, so the two steps
compose rather than merely coexist. It does **not** need wlroots: it is a Wayland
*client*, and only the client half of the screencopy protocol is compiled in.

**`sd-bus-provider` must be set to `libsystemd`.** The `auto` default probes
`libsystemd`, `libelogind` and `basu` in order; CLAY has no elogind and does not
want basu (its only upstream is Anubis-walled), so `auto` happens to land on
libsystemd — but stating it makes the choice visible instead of incidental.

**Five of the seven packages are hard dependencies of the build, not of the
feature**, and three of those are not optional in any sense:

- `inih` — `iniparser = dependency('inih')` with no `required:` override, so meson
  aborts without it. One `.c`/`.h` pair, MIT-licensed, and not in the Debian pool
  at all, hence the GitHub tag archive.
- `json-glib` — declared at `meson.build:103` and then **referenced by nothing in
  the tree**. It is a dead hard dependency upstream; it still has to exist or
  configure fails. This is the clearest case in CLAY of a dep that is neither used
  nor removable without patching.
- `fuse3 >= 3.10.0` — `subdir('document-portal')` is unconditional, and that
  subdir links `fuse3_dep`.
- `gdk-pixbuf` — builds `xdg-desktop-portal-validate-icon`, which is
  `install: true`.
- `bubblewrap` — `find_program('bwrap', required: bwrap_required)` where
  `bwrap_required = host_machine.system() in ['linux']`. Only used to record
  sandbox info in the icon validator, but a missing program is a configure error.

Debian's `+dfsg`/`+ds` repacks are deliberately **not** used for `gdk-pixbuf` and
`json-glib`: the upstream GNOME tarballs are the same code without the repack, and
the `+` in the version column would also leak into package filenames.

| package | version | filename | sha256 | url |
|---------|---------|----------|--------|-----|
| inih | r62 | inih-r62.tar.gz | 9c15fa751bb8093d042dae1b9f125eb45198c32c6704cd5481ccde460d4f8151 | https://github.com/benhoyt/inih/archive/refs/tags/r62.tar.gz |
| bubblewrap | 0.12.0 | bubblewrap-0.12.0.tar.gz | 3f66d9e3f85396f6d7d7fbd2859f277e4fd3a9303341bfe2ff325251bda65fd4 | https://github.com/containers/bubblewrap/archive/refs/tags/v0.12.0.tar.gz |
| fuse3 | 3.17.2 | fuse-3.17.2.tar.gz | 9d34adf5bd979cd62479340d9854e6a424a7ead7ee632e4a6da104ec0796f923 | https://github.com/libfuse/libfuse/archive/refs/tags/fuse-3.17.2.tar.gz |
| gdkpixbuf | 2.44.8 | gdk-pixbuf-2.44.8.tar.xz | 919f529512961a12e81cd4b4b466a48c3933469e7f9a310c6513cd4fb252ba3c | https://download.gnome.org/sources/gdk-pixbuf/2.44/gdk-pixbuf-2.44.8.tar.xz |
| jsonglib | 1.10.8 | json-glib-1.10.8.tar.xz | 55c5c141a564245b8f8fbe7698663c87a45a7333c2a2c56f06f811ab73b212dd | https://download.gnome.org/sources/json-glib/1.10/json-glib-1.10.8.tar.xz |
| xdgportal | 1.16.0 | xdg-desktop-portal-1.16.0.tar.xz | 5b41a5915c11851493d8c33b9783f147a0a6f419db80ad760e84cd3420fd8c19 | https://deb.debian.org/debian/pool/main/x/xdg-desktop-portal/xdg-desktop-portal_1.16.0.orig.tar.xz |
| xdgportalwlr | 0.8.4 | xdg-desktop-portal-wlr-0.8.4.tar.xz | 530bc3993509bd17d061aedd04fb5a69892764c2cd1d8eb9a60963719c622b3c | https://deb.debian.org/debian/pool/main/x/xdg-desktop-portal-wlr/xdg-desktop-portal-wlr_0.8.4.orig.tar.xz |

### Phase 15 — LLVM, for Mesa's llvmpipe

`pixman` (wlroots' pure-CPU renderer) has carried the session since Phase 13, but
GL applications need a real GL driver, and Mesa's only software GL driver without
LLVM is **softpipe** — which wlroots' GLES2 renderer segfaults on during start-up
(verified in QEMU: sway exits 139 a few seconds in, after creating `wayland-1`).
**llvmpipe** is the same software rasteriser JIT-compiled through LLVM, and it is
the driver that makes a GTK/GL session viable.

**LLVM has no Meson build, so CMake is a hard prerequisite rather than a
convenience.** There is no root `meson.build` in LLVM 15, 16, 17 or 18 — the Meson
build was removed upstream — and Mesa resolves LLVM with
`method: 'config-tool'`, i.e. it needs a working `llvm-config`, which the Meson
build never produced. So the chain is `cmake` → `llvm` → mesa rebuild.

**cmake 3.31.8, not 4.x.** CMake 4.0 dropped support for
`cmake_minimum_required(VERSION <3.5)`, which breaks a long tail of otherwise
fine projects for no benefit here. 3.31 is the last 3.x and is what LLVM 17 is
tested against. The release tarball ships a pre-generated `configure`, so CLAY
does not need autotools to build it.

**llvm 17.0.6** is Mesa 23.3.6's contemporary — both are from September 2023.
The tarball is the whole `llvm-project` (122 MB, including clang and lldb) because
there is no official llvm-only release any more; CLAY configures `-DLLVM_ENABLE_PROJECTS`
empty, so none of that extra source is compiled. Note the tarball's top directory
is `llvm-project-17.0.6.src`, which is exactly what `unpack()` derives from the
filename.

**OpenSSL is in this list because cmake will not configure without it.** Since
3.19 cmake's `Utilities/cmcurl` calls `find_package(OpenSSL REQUIRED)` and aborts
with *"Could not find OpenSSL. Install an OpenSSL development package or configure
CMake with `-DCMAKE_USE_OPENSSL=OFF`"*. That flag is a workaround, not a supported
configuration — and it is unreachable from here anyway, because `bootstrap` has no
`-D` passthrough (see the note in `scripts/chroot-pkg-all.sh`). cmake is not
patched to drop its crypto backend; OpenSSL is built instead. It is wanted in its
own right for Phase 15/16 regardless, and it builds from `./Configure` + `make`, so
it introduces no cycle back through cmake.

**openssl 3.5.7** is the 3.5 LTS line. `perl` (for `Configure`) and `zlib` are
already in CLAY from earlier phases.

**LLVM 17 does not build with GCC 15 without force-includes, and it is not
patched.** libstdc++ 15 dropped a set of transitive includes that code had relied
on for a decade. The first casualty is `llvm/ADT/SmallVector.h:109`, which uses
`uint64_t`/`uint32_t` while including `<cstddef>`, `<cstdlib>` and `<cstring>` but
**not** `<cstdint>`. The first error is `'uint64_t' was not declared in this scope`,
and everything after it is cascade — the raw log ends in forty lines of nonsense
about `SmallVectorImpl` "having no members", which is a class the log has just
spent that long failing to instantiate. Reading the tail rather than the head of a
build log is how this costs an hour instead of five minutes.

The fix is in `CMAKE_CXX_FLAGS`, not in the source tree: the breakage is spread
over many headers, and every distribution that moved to GCC 15 met it.
`<cassert>` is deliberately excluded, because it behaves differently depending on
whether `NDEBUG` is defined at the point of inclusion, so force-including it early
would be a subtle way to change assert behaviour in a Release build.

Mesa 23.3.6 does **not** need this. It was already building under the same GCC
15.3.0 in Phase 12 with `-Dllvm=disabled`, so the gallivm C++ that enabling LLVM
adds is the only newly-compiled C++ in that tree.

| package | version | filename | sha256 | url |
|---------|---------|----------|--------|-----|
| openssl | 3.5.7 | openssl-3.5.7.tar.gz | a8c0d28a529ca480f9f36cf5792e2cd21984552a3c8e4aa11a24aa31aeac98e8 | https://deb.debian.org/debian/pool/main/o/openssl/openssl_3.5.7.orig.tar.gz |
| cmake | 3.31.8 | cmake-3.31.8.tar.gz | e3cde3ca83dc2d3212105326b8f1b565116be808394384007e7ef1c253af6caa | https://github.com/Kitware/CMake/releases/download/v3.31.8/cmake-3.31.8.tar.gz |
| llvm | 17.0.6 | llvm-project-17.0.6.src.tar.xz | 58a8818c60e6627064f312dbf46c02d9949956558340938b71cf731ad8bc0813 | https://github.com/llvm/llvm-project/releases/download/llvmorg-17.0.6/llvm-project-17.0.6.src.tar.xz |

### Phase 15 — GTK3, the gtk portal, and pw-cat

**GTK3 needs one rebuild before it can be built at all.** `meson.build:397`
requires `cairo-gobject`, and CLAY's cairo is configured `-Dglib=disabled`, so
`cairo-gobject.pc` is never produced. The chain therefore starts with a cairo
rebuild, not with GTK3. (`epoxy` and `atk` also appear in GTK's dependency list,
but both are `required: false` and so genuinely optional; `graphene` is the only
package GTK3 actually adds.)

**gtk 3.24.51, from upstream GNOME rather than the Debian pool.** The pool's
newest is 3.24.52, which is a Debian repack; GNOME's own tarball is
`gtk-3.24.51.tar.xz`, so the pinned filename keeps the `gtk-` prefix even though
the package name is `gtk3` — `unpack()` derives the source directory from the
filename, and a mismatch extracts to a directory nothing then looks in.

**libsndfile 1.2.2 is genuinely CMake-only**, which finally unblocks `pw-cat`.
There is no pre-generated `configure` in the tarball, so the autotools path that
`configure.ac` and `Makefile.am` appear to offer would need autoreconf. Two of its
enabled-by-default options are wrong for CLAY and are turned off explicitly:
`ENABLE_EXTERNAL_LIBS` (FLAC, Vorbis, Opus) and `ENABLE_MPEG` (lame, mpg123) —
none of those exist here, and leaving either on is a configure failure rather than
a silent feature loss. `BUILD_SHARED_LIBS` defaults to **OFF**, so it is turned on
explicitly. `ENABLE_PACKAGE_CONFIG` and `INSTALL_PKGCONFIG_MODULE` produce
`sndfile.pc` and must stay **ON**, because that `.pc` is exactly what
`dependency('sndfile', version: '>= 1.0.20')` in PipeWire consumes.

| package | version | filename | sha256 | url |
|---------|---------|----------|--------|-----|
**`atk` and `libepoxy` are hard dependencies of GTK3, not optional ones.** Both
appear in GTK's `meson.build` with a `fallback:` subproject and **no `required:`
override**, which means `required: true` — and with a fallback, a missing package
does not fail cleanly, it tries to download a wrap:

```
Run-time dependency epoxy found: NO  (tried pkg-config and cmake)
Looking for a fallback subproject for the dependency epoxy
ERROR: Subproject libepoxy is buildable: NO
meson.build:433:17: ERROR: Git program not found, cannot download libepoxy.wrap via git.
```

Reading `required: false` off a neighbouring line is an easy and total misreading
here, and it is what made it look like GTK3 needed only graphene.

**atk must be the 2.x series.** GTK 3.24.51 asks for `atk_req = '>= 2.35.1'`, and
ATK went 1.x → 2.x, so the current release is `atk1.0_2.36.0` in Debian — the
package is still called `atk1.0` while shipping 2.36.0. `libepoxy` wants
`>= 1.4` and 1.5.10 satisfies it. `libepoxy`'s `x11` option defaults to **true**
and is turned off, since CLAY has no X11 at all.

**gettext 0.23.1 is here for `msgfmt`, and it is not optional.** GTK-family
packages that ship a `.desktop` file call
`i18n.merge_file(type: 'desktop', ...)`, and meson resolves that to `msgfmt` at
configure time with no option to skip it:

```
data/meson.build:82:5: ERROR: Program 'msgfmt' not found or not executable
```

The only alternative is patching the translation merge out of every package that
wants one, which silently loses i18n and means maintaining the patch. `msgfmt` is
also the single most commonly missing build tool in a from-scratch distro, so
building it once unblocks the whole class rather than this instance.
0.23.1 is the current release and ships a pre-generated `configure`, so no
autotools are needed to build it.

**`gsettings-desktop-schemas` is required by the gtk portal's Settings
interface**, which `src/meson.build:35` pulls in with a bare
`dependency('gsettings-desktop-schemas')` — no `required:` override, so it is
mandatory. It is a data-only package (XML plus a `glib-compile-schemas` post
install step), so it costs almost nothing and it is a genuine desktop component:
`org.gnome.desktop.interface` is where an app's colour-scheme and accent-colour
come from. `introspection` is the only option and it defaults to true; there is
no gobject-introspection in CLAY, so it is off.

The one portal interface deliberately NOT enabled is **Wallpaper**, which is the
only thing that needs `gnome-desktop-3.0`. Setting a desktop wallpaper through a
portal is not something applications need, and it would mean carrying a whole
GNOME library for it. `-Dwallpaper=disabled` drops that one interface and nothing
else depends on it.

| gsettingsdesktopschemas | 51.0 | gsettings-desktop-schemas-51.0.tar.xz | 1e2419a5f21d26c324b28ae1c00e29e9175e8b596fff385a04c2172b36652226 | https://deb.debian.org/debian/pool/main/g/gsettings-desktop-schemas/gsettings-desktop-schemas_51.0.orig.tar.xz |
| gettext | 0.23.1 | gettext-0.23.1.tar.xz | c1f97a72a7385b7e71dd07b5fea6cdaf12c9b88b564976b23bd8c11857af2970 | https://ftp.gnu.org/gnu/gettext/gettext-0.23.1.tar.xz |
| atk | 2.36.0 | atk-2.36.0.tar.xz | fb76247e369402be23f1f5c65d38a9639c1164d934e40f6a9cf3c9e96b652788 | https://deb.debian.org/debian/pool/main/a/atk1.0/atk1.0_2.36.0.orig.tar.xz |
| libepoxy | 1.5.10 | libepoxy-1.5.10.tar.gz | a7ced37f4102b745ac86d6a70a9da399cc139ff168ba6b8002b4d8d43c900c15 | https://deb.debian.org/debian/pool/main/libe/libepoxy/libepoxy_1.5.10.orig.tar.gz |
**grim 1.5.0 — because `portal.Screenshot` existing is not the same as working.**
With the gtk backend supplying `Access`, the frontend now exports
`portal.Screenshot` for the first time. Calling it then reaches
xdg-desktop-portal-wlr, whose `Screenshot` implementation captures the frame by
running **`grim`** — and grim was not in the image, so the call was routed
correctly and still failed. The exported interface is real progress and it is
also useless on its own.

**grim 1.5.0, not 0.6.x.** Its GitHub mirror `emersion/grim` is *archived* and the
API reports the live tags as `v1.5.0 … v1.0`; 0.6.x is from years ago and every
`0.6.x`/`v0.6.x` archive URL 404s. Upstream lives at
gitlab.freedesktop.org/emersion/grim, which is reachable and serves no Anubis
challenge — the wall that stopped `mako` and `bemenu`/`wmenu` in earlier phases is
not in front of this repository.

**No `wlroots-protocols` package is needed**, which was the reason this looked
awkward. grim vendors `wlr-screencopy-unstable-v1.xml` in its own `protocol/`
directory, and the other four protocols it needs
(`ext-foreign-toplevel-list-v1`, `ext-image-capture-source-v1`,
`ext-image-copy-capture-v1`, `xdg-output-unstable-v1`) all ship in the
already-pinned wayland-protocols 1.49. Its build also needs a native
`wayland-scanner >= 1.14.91`, which wayland 1.26.0 provides.

grim needs no cairo: it composites the captured buffer with **pixman** directly and
encodes with libpng.

**`hicolor-icon-theme 0.18` — the icon stack is two packages, and GTK says so
by name.** Adwaita alone is not an icon stack. `adwaita-icon-theme`'s own
`index.theme` declares `Inherits=AdwaitaLegacy,hicolor`, and when a lookup walks
out of Adwaita into `hicolor` and finds an empty directory, GTK 3.24 reports it
in as many words:

```
(gtkbench:513): Gtk-WARNING **: Could not find the icon 'emblem-ok'. The
'hicolor' theme was not found either, perhaps you need to install it.
You can get a copy from: http://icon-theme.freedesktop.org/releases
```

which is an unusually good error message, and it was the only reason this was
found: without a GTK program to run, a missing fallback theme is completely
invisible — 4 of 6 probe icons still resolve, so nothing looks broken.

`hicolor` was split out of `adwaita-icon-theme` years ago and is a separate
package now. The image already had `/usr/share/icons/hicolor/` with a stray
`48x48/` subdirectory and **no `index.theme`**, which is the specific state that
produces the message above rather than a clean "no such theme". It is also Meson
as of 0.17, with no `meson_options.txt` at all, so like adwaita it takes no flags.

| hicoloricontheme | 0.18 | hicolor-icon-theme-0.18.tar.xz | db0e50a80aa3bf64bb45cbca5cf9f75efd9348cf2ac690b907435238c3cf81d7 | https://deb.debian.org/debian/pool/main/h/hicolor-icon-theme/hicolor-icon-theme_0.18.orig.tar.xz |

**`kernelheaders` is the package this step actually needed, and it has no
tarball.** GCC's own three bignum libraries only get you so far. With gmp, mpc and
mpfr installed, a program that includes `<limits.h>` still fails:

```
/usr/include/bits/local_lim.h:38:10: fatal error: linux/limits.h: No such file or directory
   38 | #include <linux/limits.h>
```

`linux/limits.h` belongs to the **kernel's UAPI surface**, not to glibc, and the
image had no UAPI headers at all. So the compiler worked and could not compile
almost anything: `int main(void){return 0;}` succeeds, and anything reaching
`<limits.h>` — gmp.h, most of stdio-adjacent headers, all of GTK — does not. That is
how it survived fifteen phases.

**The build chroot compiled every one of them, which is what hid it.** 786 kernel
UAPI headers had accumulated in `rootfs/usr/include/linux/` across earlier phases,
where nobody could see them: the whole of `/rootfs/` is git-ignored, and
`verify-repo` guards only two directories under it. The image is assembled purely
from packages, so it never had them. A build environment that is a strict superset
of the shipped image will hide exactly this class of defect, and that is the
transferable lesson — worth more than the package.

There is deliberately **no `linux-headers` tarball pin**. The UAPI headers *are* the
kernel ABI, so a version skew between them and the running kernel is a
silent-wrong-constant bug rather than a build failure. Generating them from
`linux-6.12.110`'s own tree — the same source that produces `vmlinuz-6.12.110` —
makes that impossible by construction, and adds no new pin since
`linux-6.12.110.tar.xz` is already pinned. The `kernelheaders` entry below is
therefore not a source pin but a build product: it has **no row in the pin table**,
because that table is for downloaded sources whose sha256 can be verified, and there
is nothing here to download. Writing a placeholder row would be worse than useless --
`fetch-sources.sh` correctly rejects it (`FAIL kernelheaders bad pinned sha256`), and
an unverifiable row in a table whose whole purpose is verification is exactly the
thing that table exists to prevent.

It also cannot use `make headers_install`, which is the obvious command and fails:

```
INSTALL /tmp/hdrtest/usr/include
/bin/sh: line 1: rsync: command not found
make[1]: *** [Makefile:1317: headers_install] Error 127
```

`headers_install` is two steps, and only the second needs rsync. `make headers`
populates the objtree's `usr/include` from `include/uapi` and
`arch/x86/include/uapi` through `scripts/Makefile.headersinst`, which uses only
`install` and `mkdir`; the rsync is purely the copy-out. So the block runs the
correct half and does the copy with `find -name '*.h' -exec cp --parents`, which is
precisely what the rsync expressed — every header, preserving structure, and no
non-header file dragged along by a directory copy. 1,000 headers result.


**`ar` and `ranlib` had a `NEEDED` on a library no package shipped — the
untracked-build-environment class of defect, found by a new check rather than by a
symptom.** Sweeping every ELF binary in the staged tree for `DT_NEEDED` entries and
resolving each against the image's own `ld.so.cache` found `libfl.so.2`
unresolvable, needed by exactly `ar` and `ranlib`.

The cause is visible in binutils' own generated Makefile:

    529: LEXLIB = -lfl
    815: ar_LDADD = $(BFDLIB) $(LIBIBERTY) $(LEXLIB) $(LIBINTL)

`ar` parses the archive with a flex scanner (`arlex.l`), so `-lfl` is a genuine build
dependency. The build environment satisfied it from an **untracked** `/usr/lib/libfl.so.2`
left in the chroot by a `flex` that was never itself packaged — the same failure
`gcc` had before it was made to live-install in Phase 15 Step 3. So the *build*
succeeded and the *image* was broken, which is the exact shape of the trap: a build
environment that is a strict superset of the image hides defects rather than causing
them.

`ar` imports no fl symbol at all (`objdump -T` shows only `fflush`), because flex's
runtime was inlined, so the dependency is invisible at the symbol level. It is
`ld.so` that will try to load `libfl.so.2` and fail, so `ar` and `ranlib` are dead
binaries in the image. This is asserted in the driver now.

Two other unresolvable `NEEDED` entries turned out **not** to be defects, and the
check accounts for them rather than suppressing them:

- `libperl.so` on `/usr/bin/perl` — resolved by `RPATH=/usr/lib/perl5/5.44/core_perl/CORE`
- `libsystemd-shared-257.so` on `/usr/bin/udevadm` — resolved by `RPATH=/usr/lib64/systemd`,
  a directory `ld.so.conf` does not list, so an `ld.so.cache`-only check reports it
  as missing when the loader itself would not

| flex | 2.6.4 | flex-2.6.4.tar.gz | e87aae032bf07c26f85ac0ed3250998c37621d95f8bd748b31f15b33c45ee995 | https://deb.debian.org/debian/pool/main/f/flex/flex_2.6.4.orig.tar.gz |
| bison | 3.8.2 | bison-3.8.2.tar.xz | 9bba0214ccf7f1079c5d59210045227bcf619519840ebfa80cd3849cff5a5bf2 | https://ftp.gnu.org/gnu/bison/bison-3.8.2.tar.xz |

### Phase 16 Step 3 — diagnostics, media, lifecycle, freeze

**The `libudev` collision is resolved by deleting an owner, not by picking a winner.**
`libudev-zero` (a 98KB stub) and `sdlib` (systemd's real 5.2MB `libudev`) both shipped
`libudev.so.1`; extraction order silently overwrote the stub every time, and both
`pkg-closure.sh` and `verify-repo.sh` compare dependency *names* and cannot see file
ownership, so it was invisible for every phase since 13. `libudev-zero` is removed:
`sdlib` is the sole owner, and `libinput`, `sway` and `usbutils` declare it. That fixes
`lsusb`, which was failing not on the soname but on a hardware database that did not exist:

    unable to initialize usb spec
    Assertion 'hwdb' failed at src/libudev/libudev-hwdb.c:109

`lsusb` enumerates through udev (libusb is built `--disable-udev` on purpose), and systemd's
libudev opens the hwdb while doing it. The 34 `.hwdb` text files come from systemd's own
`hwdb.d/`, out of the tree already unpacked for `sdlib`, and `hwdb.bin` is compiled by
`mkunion.sh` with the image's own `udevadm hwdb --update` -- the fifth whole-image index,
after ld.so.cache, gschemas.compiled, icon-theme.cache and fontconfig's cache.

**`mkunion.sh` now fails on any path claimed by two packages**, which is the check whose
absence let the above hide. It found a second collision one step after being introduced:
`ncurses` and `ncursesw`, built from one tarball, claimed **3830 of the same paths** --
the whole terminfo database, all seven programs, the man pages and the headers. The wide
package is now pruned to the 24 files genuinely its own. Twelve further overlaps are
declared, each with a named winner and a reason, because a check that reports collisions
nobody intends to fix trains you to ignore it.

**`poweroff`/`reboot`/`halt` did nothing.** They were busybox applets calling `reboot(2)`
directly while `clay-init` is PID 1 and owns the orderly shutdown. `poweroff` returned to
the prompt and the machine kept running. They are now scripts that signal PID 1 with the
signals init handles (SIGTERM -> poweroff, SIGINT -> reboot).

**And the shutdown was not clean even when it worked.** `clay-init` did `sync()` and
`reboot(2)`; `sync()` leaves every filesystem *mounted*, so ext4 stayed dirty and the next
boot printed `EXT4-fs (vda2): recovery complete`. It now stops the services that write,
detaches the pseudo-filesystems in reverse mount order, and remounts `/` read-only -- the
step that actually marks ext4 clean -- and reports whether that worked.

**rc.boot's `mount -t devpts` was a silent no-op.** The kernel mounts devpts itself with
`mode=620`; a second mount of the same type over it changes nothing, and `|| true` hid it.
So the `mode=0666` added in Step 2 was being discarded while the chmod fixed the node that
existed. `umount -l /dev/pts` first, and `ensure_pty` now reports the superblock's `mode=`
beside the node's, because "it is 666" and "it will be 666 again" are different claims.

See `docs/decisions/0011`.

### Phase 16 Step 2 — terminal, fonts, and the process monitor

**htop 3.5.3 needs autotools, and so does a large class of packages.** Its tarball
ships `configure.ac` and `autogen.sh` and **no `configure`** — and neither 3.4.1 nor
3.2.2 from the pool differ, because Debian's `*.orig.tar.gz` is the upstream git
tree. Upstream's own GitHub archive has no `configure` either. So htop is
unbuildable in CLAY without an autotools implementation, which is the same
situation that `gettext`'s `msgfmt` was: a standard build tool whose absence blocks
a class of packages rather than one instance, and the right response is to build it
once.

`m4` 1.4.19, `perl` 5.44 and `gawk` 5.3.2 are all already in the image, so the
chain is only `autoconf` → `automake` → `htop`. libtool is not needed: htop uses
`AC_PROG_CC` and `AC_PROG_RANLIB` and no libtool macros.

**ncurses is built TWICE, because `--enable-widec` and the narrow library are
mutually exclusive.** Phase 16 Step 2 first tried to simply widen the existing
`ncurses` package, and that would have produced an image with no shell. With
`--enable-widec`, ncurses 6.5's configure emits **no `libncurses.la` rule at
all** — only `libncursesw` — so the package came out with `libncursesw`,
`libformw`, `libmenuw` and `libpanelw` and **without** `libncurses.so.6`, which the
image's own `bash` records as `NEEDED`. There is no flag that fixes this; ncurses
6.x simply does not build the narrow compatibility library when widec is on, which
is why every distribution builds it twice. So it is built twice here, as two
packages: `ncurses` keeps the narrow `libncurses.so.6` that bash and coreutils
need, and `ncursesw` adds `libncursesw.so.6`, `libtinfo.so.6` and `ncursesw.pc`.

That split is load-bearing for htop, which tries `ncursesw6 ncursesw5 ncursesw
ncursestw6 ncursestw5 ncursestw` *before* the narrow names and then sets
`htop_curses_capability=wide`. Against the narrow build its box-drawing and meter
characters render as escapes or blanks — the classic symptom of an ncurses
configured `--disable-widec`. The narrow `libncurses.so.6.5` in the image was
verified to need only `libc.so.6`, so it is self-contained and the absence of
`libtinfo` is not a pre-existing gap.

**The terminal and the font are already there, which is worth stating plainly.**
`foot` 1.28.0 is built and fully linked — `libfcft`, `libpixman`,
`libwayland-client`, `libxkbcommon`, `libfontconfig`, `libfreetype`, `libharfbuzz`,
`libgraphite2` all resolve — and it ships its own terminfo entry at
`/usr/share/terminfo/f/foot`. `fontconfig` 2.15.0 and `freetype` 2.13.3 are present
as Phase 12 prerequisites for GTK. And `dejavufonts` 2.37 already ships
`DejaVuSansMono.ttf` and `DejaVuSansMono-Bold.ttf`, which is precisely the pair a
terminal needs; the 5 files are a deliberate subset (the Mono family plus Sans),
not a truncated package, and are not "fixed" by adding the other 35.

What is genuinely missing is the **fontconfig cache**, the **fourth** whole-image
index a staging install drops, after `ld.so.cache`, `gschemas.compiled` and
`icon-theme.cache`. `fc-cache` runs as a post-install step and, like the others,
is skipped or misdirected under `DESTDIR`. With no cache, fontconfig re-parses
every font file on every lookup — a per-draw cost inside both GTK and foot.

| autoconf | 2.73 | autoconf-2.73.tar.xz | 9fd672b1c8425fac2fa67fa0477b990987268b90ff36d5f016dae57be0d6b52e | https://deb.debian.org/debian/pool/main/a/autoconf/autoconf_2.73.orig.tar.xz |
| automake | 1.19 | automake-1.19.tar.xz | e3e2c2e3abf37898138db5b6c1d1dc35c9160c5978be7947d2c741705251d445 | https://deb.debian.org/debian/pool/main/a/automake/automake_1.19.orig.tar.xz |
| htop | 3.5.3 | htop-3.5.3.tar.gz | edf25ee020a5263ffbef9eef5a8c14392bf74e78b3d5c8bc64d9343dd9a82605 | https://deb.debian.org/debian/pool/main/h/htop/htop_3.5.3.orig.tar.gz |

### Phase 16 Step 1 — networking, utilities, and time

**CLAY had a CA bundle nowhere, and curl without one cannot verify anything.** There
is no `/etc/ssl/certs`, no `/usr/share/ca-certificates` and no
`ca-certificates.crt`. A curl linked against the Phase 15 OpenSSL would therefore
fail every TLS request with "unable to get local issuer certificate" unless the user
reached for `-k`. That is a curl that looks present and does not work, which is the
same failure shape as the compiler that could only compile `int main`.

`cacert.pem` is taken from **curl.se** rather than from Debian's `ca-certificates`
package, and curl.se **publishes a sha256 for it** which matches the download:

```
a41b5d356aea97a529fe27e0f7316d2f9d946d75927476cf9cf1b90637d00505  cacert.pem
```

That is a better provenance story than the Debian repack: the bundle is maintained by
the curl project, and its integrity is verifiable the same way every other pin in
this file is. 121 root certificates, Mozilla data current as of 2026-09-25. It is
installed to `/etc/ssl/certs/ca-certificates.crt`, the path both OpenSSL's
`openssl.cnf` and curl look for by default, so nothing needs a `--cacert` override.

curl's own tarball does **not** ship a CA bundle — it has not since 2019, and its
INSTALL documentation tells you to fetch one — so this cannot be taken from the
source already in the tree.

**`busybox`'s symlinks were shadowing iproute2.** `/usr/bin/ip` is a symlink to
`busybox`, and `/usr/bin` precedes `/usr/sbin` in the session's `PATH`, so the real
`iproute2 7.2.0` `ip` at `/usr/sbin/ip` was unreachable by default. Same for `route`.
That is not a build error, it is a package that ships and is never used, which is why
it went unnoticed for thirteen phases.

**`pciutils 3.15.0` is a fourth build system.** No meson, no CMake, no autotools:
a hand-written `Makefile` whose README says "Just run \"make\" to compile the
package". It also carries **libpci** in its own `lib/` subdirectory, so one tarball
gives both `lspci`/`setpci`/`ls-vpd` and the `libpci` library, and no separate libpci
package is needed. It installs with `make PREFIX=... LIBDIR=... SHARED=yes
DESTDIR=... install`, and its `LIBDIR` is a plain `$(PREFIX)/lib`, so `/usr/lib64` has
to be named explicitly or the library lands in `/usr/lib`.

**`usbutils 019` needs `libudev >= 196` and `libusb-1.0 >= 1.0.22`, and CLAY's
in-tree `libudev-zero` reports version 257**, so that half was already satisfied.
Note this is `libusb-1.0`, a different source package from the `libusb-0.1` in the
pool; conflating them is an easy way to pick a ten-year-old fork.

**`curl 8.22.0` is configured for exactly what exists here**: OpenSSL and zlib on,
and every optional transport off. `--without-libpsl` matters more than it looks:
libpsl is what gives curl Public Suffix List handling, and without it a bare hostname
can be matched as a public suffix.

**`dhcpcd 10.5.2` replaces busybox `udhcpc`** as the system DHCP client. udhcpc
works, and CLAY has used it since Phase 12, but it is a busybox applet: no lease
persistence, no address and route management worth the name, and it is a symlink
rather than a daemon. dhcpcd is a real client daemon with a pidfile, a control
socket, hook scripts, and `--runstatedir`/`--dbdir` for state outside `/var`.
It also has a built-in `--enable-ntp`, which is a *second* route to clock sync
alongside chrony.

| cacerts | rolling | cacert.pem | a41b5d356aea97a529fe27e0f7316d2f9d946d75927476cf9cf1b90637d00505 | https://curl.se/ca/cacert.pem |
| dhcpcd | 10.5.2 | dhcpcd-10.5.2.tar.xz | 3e476657fdb6eeb38b277da3a48d0ac0113ecce5858ebdcddff2b629faed52b4 | https://deb.debian.org/debian/pool/main/d/dhcpcd/dhcpcd_10.5.2.orig.tar.xz |
| curl | 8.22.0 | curl-8.22.0.tar.xz | f7ef3ae8a22e521f289803fe93543eb64c329b58aa73a9e224dfd915a2a5f4f7 | https://curl.se/download/curl-8.22.0.tar.xz |
| pciutils | 3.15.0 | pciutils-3.15.0.tar.gz | a42e6e3f76fb6b1f6ac2e08cdd151f6bf78bc4f6312c591f4b6ec197582ede3a | https://deb.debian.org/debian/pool/main/p/pciutils/pciutils_3.15.0.orig.tar.gz |
| libusb | 1.0.30 | libusb-1.0.30.tar.bz2 | fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf | https://deb.debian.org/debian/pool/main/libu/libusb-1.0/libusb-1.0_1.0.30.orig.tar.bz2 |
| usbutils | 019 | usbutils-019.tar.xz | 659f40c440e31ba865c52c818a33d3ba6a97349e3353f8b1985179cb2aa71ec5 | https://deb.debian.org/debian/pool/main/u/usbutils/usbutils_019.orig.tar.xz |
| chrony | 4.9 | chrony-4.9.tar.gz | 4924c6f530105bcd5b9e9e33c48a2ae1bfd889222c8480bc41601110efc864d0 | https://deb.debian.org/debian/pool/main/c/chrony/chrony_4.9.orig.tar.gz |

### Phase 15 Step 3 — GCC's bignum libraries, and the icon theme

**Shipping `mpc` alone would not have fixed `cc1`.** The image's `cc1` was
missing **three** libraries, not one. Read from the binary's own `DT_NEEDED`:

```
libgmp.so.10    *** MISSING ***
libmpc.so.3     *** MISSING ***
libmpfr.so.6    *** MISSING ***
```

`mpc` is a C++ library *built on* GMP and MPFR, so the build order is
`gmp` → `mpfr` → `mpc`, and installing only the one named would have left
`gcc -c` failing in exactly the same way. The sonames all have to match what
`cc1` already records, which is why the versions are not free: gmp 6.3.0 gives
`libgmp.so.10`, mpfr 4.2.2 gives `libmpfr.so.6`, mpc 0.35 gives `libmpc.so.3`.

**Three different build systems in one dependency chain**, and the chroot has no
autotools at all — `autoconf`, `automake`, `autoreconf` and `libtoolize` are all
absent — so any of these needing `autoreconf` would be unbuildable:

- **gmp 6.3.0** — autotools, and it **cannot be built out-of-tree**. GMP's build
  system requires the build directory to be the source directory, so the
  driver's `auto()` (which builds in `build/`) cannot be used for it.
- **mpfr 4.2.2** — autotools, VPATH-capable, so `auto()` fits.
- **mpc 1.3.1, not 0.35** — and the reason is a lesson worth its own line.
  mpc 0.35 migrated to Meson, and its `meson.build:78` asks for `libmpdclient`
  **unconditionally**, with a wrap fallback and no option to disable it:

  ```
  Run-time dependency libmpdclient found: NO  (tried pkg-config and cmake)
  ERROR: Subproject libmpdclient is buildable: NO
  meson.build:78:19: ERROR: Git program not found, cannot download libmpdclient.wrap via git.
  ```

  So mpc 0.35 cannot be configured in CLAY without linking a **Music Player
  Daemon client library** into a C compiler's bignum arithmetic layer. There is no
  option to turn it off and no git in the chroot to fetch the wrap.

  The right response is the same one that picked cmake 3.31.8 over 4.x: **take the
  version that builds cleanly** rather than patching a package or adopting an
  absurd dependency. mpc 1.3.1 is the long-standing GNU release, is autotools with
  a pre-generated `configure`, and contains no reference to `libmpdclient` at all.
  Its `-version-info 6:1:3` yields `libmpc.so.3`, which is exactly the soname
  `cc1` already records, so the version choice costs nothing.

  The tarball's top directory is `mpc-1.3.1`, matching the filename, so no srcdir
  override is needed. Debian's pool only carries mpc 0.33–0.35 (the Meson series);
  mpc is a GNU package, so it comes from `ftp.gnu.org/gnu/mpc`.

Upstream gmp and mpfr rather than Debian's copies: Debian's gmp is a `+dfsg`
repack, and the pool carries no mpfr at all.

**adwaita-icon-theme 51.0, and why the icon cache still needs `mkunion.sh`.**
The package declares no meson options whatsoever — there is no
`meson_options.txt` in the tarball — so it takes no flags at all. Its build does
find and invoke GTK's cache tool:

```meson
gtk_update_icon_cache = find_program('gtk4-update-icon-cache', 'gtk-update-icon-cache', required: true)
meson.add_install_script(gtk_update_icon_cache, '-qtf', get_option('prefix') / adwaita_dir, skip_if_destdir: true)
```

Two things follow. First, `find_program` tries **gtk4's** `gtk4-update-icon-cache`
before gtk3's, and requires one to exist — which is the hard reason
`adwaita-icon-theme` must be built **after** gtk3, exactly as the Phase 15
roadmap warned. Second, and more interestingly, `skip_if_destdir: true` means
upstream *knowingly* declines to build the cache when `DESTDIR` is set. So this is
not the `gnome.post_install` bug from Step 2 (which silently wrote to the build
tree); here the skip is deliberate and documented. Either way the consequence for
CLAY is the same, and the fix belongs in the same place: `mkunion.sh` runs
`gtk-update-icon-cache` over every theme in the staged tree, because the icon
cache is a whole-image index, not an artifact any one package owns.

| gmp | 6.3.0 | gmp-6.3.0.tar.xz | a3c2b80201b89e68616f4ad30bc66aee4927c3ce50e33929ca819d5c43538898 | https://gmplib.org/download/gmp/gmp-6.3.0.tar.xz |
| mpfr | 4.2.2 | mpfr-4.2.2.tar.xz | b67ba0383ef7e8a8563734e2e889ef5ec3c3b898a01d00fa0a6869ad81c6ce01 | https://www.mpfr.org/mpfr-4.2.2/mpfr-4.2.2.tar.xz |
| mpc | 1.3.1 | mpc-1.3.1.tar.gz | ab642492f5cf882b74aa0cb730cd410a81edcdbec895183ce930e706c1c759b8 | https://ftp.gnu.org/gnu/mpc/mpc-1.3.1.tar.gz |
| adwaitaicontheme | 51.0 | adwaita-icon-theme-51.0.tar.xz | ba561cf3c96305a47179fa5605856ad695c9238ea07f7093aebd9ba80c4e323b | https://deb.debian.org/debian/pool/main/a/adwaita-icon-theme/adwaita-icon-theme_51.0.orig.tar.xz |

| grim | 1.5.0 | grim-1.5.0.tar.gz | 9e72a98f7621b1f5741b405b8dbd447acf7d300ddb12667ec526db1ce6154eaa | https://gitlab.freedesktop.org/emersion/grim/-/archive/v1.5.0/grim-v1.5.0.tar.gz |
| sndfile | 1.2.2 | libsndfile-1.2.2.tar.gz | ffe12ef8add3eaca876f04087734e6e8e029350082f3251f565fa9da55b52121 | https://deb.debian.org/debian/pool/main/libs/libsndfile/libsndfile_1.2.2.orig.tar.gz |
| graphene | 1.10.8 | graphene-1.10.8.tar.xz | a37bb0e78a419dcbeaa9c7027bcff52f5ec2367c25ec859da31dfde2928f279a | https://download.gnome.org/sources/graphene/1.10/graphene-1.10.8.tar.xz |
| gtk3 | 3.24.51 | gtk-3.24.51.tar.xz | 0013877c6bd23c2dbe42ad7c70a053d0e449be66736574e37867c49c5f905a4f | https://download.gnome.org/sources/gtk/3.24/gtk-3.24.51.tar.xz |
| xdpportalgtk | 1.15.3 | xdg-desktop-portal-gtk-1.15.3.tar.xz | 47a3743d2419a8601e691db37e85bb5fac5ae4b26842177065cd5f22ada23b37 | https://deb.debian.org/debian/pool/main/x/xdg-desktop-portal-gtk/xdg-desktop-portal-gtk_1.15.3.orig.tar.xz |
| firmware | 20260916 | linux-firmware-20260916-subset.tar.xz | 4cf87455258a392fe7aba09f2a4ec1a936d02f1dd269e9e656e53be57c42999a | derived:linux-firmware@ab23307cfe7f9366c819025ca3e4778299bc2db2 (scripts/fetch-firmware.sh) |

The firmware subset's sha256 changed from `bc66f50e…` to `4cf87455…` when the curation rule was
replaced. The upstream tag and commit are unchanged, so this is not a new upstream revision: the
**selection** changed, because the previous selector could not name 173 of 199 files and discarded
them. The pin moved deliberately after reading the diff, which is the procedure the row above
describes. The per-family contract between this pin and the pinned kernel is
[`docs/firmware-inventory.tsv`](firmware-inventory.tsv), which `fetch-firmware.sh` re-derives and
enforces on every run.

| wireless-regdb | 2026.09.03 | wireless-regdb-2026.09.03.tar.xz | b22e0901227b820cd1c280abe681a15b773a5103a5e10dc442e94ebb34cbf58d | https://mirrors.edge.kernel.org/pub/software/network/wireless-regdb/wireless-regdb-2026.09.03.tar.xz |

| iwd | 3.12 | iwd-3.12.tar.xz | 9ec46b15a7c14607f80d5ebb8e1ee1ee17d26350c689958308279afc3bdaced1 | derived:iwd@d003d0e593323b3de427f01284ede81ba61e9dcc |

| libtool | 2.5.4 | libtool-2.5.4.tar.xz | f81f5860666b0bc7d84baddefa60d1cb9fa6fceb2398cc3baca6afaa60266675 | https://ftp.gnu.org/gnu/libtool/libtool-2.5.4.tar.xz |

| readline | 8.3 | readline-8.3.tar.gz | fe5383204467828cd495ee8d1d3c037a7eba1389c22bc6a041f627976f9061cc | https://ftp.gnu.org/gnu/readline/readline-8.3.tar.gz |

`readline` exists for exactly one consumer: `iwctl`, the iwd control utility. Without it iwd
still runs as a supervisor, but there is no way to configure a network from a terminal, and a
wireless stack you cannot join a network with is not a daily driver. The alternative was
building iwd with `--disable-client` and driving it purely over D-Bus, which works and is
meaningfully worse.

It is a RUNTIME package, not a build tool: iwctl links it, so it produces a `.clay`.

`libtool` is a BUILD TOOL, not a runtime package, and it is here for one reason: iwd is an
automake project that uses `LT_PREREQ`, so its build needs libtool m4 macros. The chroot had
autoconf, automake, aclocal and autoreconf but no `libtoolize`, and the failure is not obvious:

    Makefile.am:20: error: Libtool library used but 'LIBTOOL' is undefined
    autoreconf: error: automake failed with exit status: 1

which surfaces as a configure script that dies on `syntax error near unexpected token '2.2'` at
`LT_PREREQ(2.2)` -- an error that points at the generated script rather than at the missing
tool. It is added to the temp-tool set for the same reason `m4` is there: it is needed to
BUILD something, ships no runtime code into CLAY, and no `.clay` package is produced for it.

`iwd` is a second `derived:` source, for the same reason as the firmware subset: iwd publishes
git tags but no release tarballs, and the snapshot endpoint on git.kernel.org refuses
automated fetches. The tarball here is generated from tag `3.12`, commit
`d003d0e593323b3de427f01284ede81ba61e9dcc`, which is a first-party kernel.org tag and the real
trust anchor. `scripts/fetch-iwd.sh` regenerates it with `--sort/--mtime/--owner` so the sha256
in this row reproduces on any machine.

Worth recording because it inverted the usual assumption: iwd 3.12 needs **no external
networking libraries at all**. The tree has no libnl reference anywhere except one doc file --
it uses `libnl3`'s job via its own bundled `ell` (built in-tree as
`ell/libell-internal.la`) and a vendored `linux/nl80211.h`. It also speaks the D-Bus wire
protocol itself rather than linking libdbus, so `clay-busd` satisfies it. The only real
dependencies are OpenSSL and libcap, both already in the package set.

`wireless-regdb` is not optional and its absence was found by CLAY's own boot log rather
than by inspection. `cfg80211` requests `regulatory.db` at startup, and on a CLAY boot it
failed:

    platform regulatory.0: Direct firmware load for regulatory.db failed

It is absent from linux-firmware -- it lives in the kernel's separate wireless-regdb tree --
so a firmware package built only from linux-firmware is structurally incapable of providing
it. Without it cfg80211 falls back to a restrictive built-in domain, which is not a cosmetic
problem: it changes which channels a radio is permitted to use.

The sha256 in this row was cross-checked against upstream's `sha256sums.asc`, which carries a
detached signature; the two agree. `regulatory.db` and `regulatory.bin` ship prebuilt in the
tarball, so nothing is compiled and no Python is needed in the chroot.

#### `firmware` — the one pinned source that is not an upstream tarball

Everything else in this table is a file fetched from the URL and verified. `firmware` is a
**curated subset this project generates**, so the URL column is `derived:` and is never
downloaded — `fetch-sources.sh` refuses the row and names `scripts/fetch-firmware.sh`
instead. Fetching the upstream URL would yield a ~500 MB tarball that fails the pin much
later, or, if the pin were ever loosened, would install firmware nobody chose.

The trust anchor is the upstream **commit** `ab23307c`, a first-party kernel.org tag that git
verifies cryptographically. The regeneration script checks that the tag still points there
and refuses to continue if it does not, because a moved tag is a supply-chain event and not
a routine update. The sha256 in this row is of *our* tarball and is reproducible: the script
builds it with `--sort=name --mtime --owner` so the pin verifies on any machine rather than
only on the one that happened to build it first.

Curated rather than wholesale, and the reasoning is in the script: 190 MB installed against
~2 GB for the full tree, of which the largest single saving is keeping only the newest API
revision of each iwlwifi chip (286 MB → 12 MB). Two path decisions matter more than the
size: Intel's blobs are **flattened** to the top of `/lib/firmware` because the kernel
requests `iwlwifi-100-5.ucode` with no directory prefix while upstream now files it under
`intel/iwlwifi/`, and `mediatek/`, `ath10k/`, `ath11k/`, `rtw88/` and `rtw89/` keep upstream's
layout because those drivers *do* request a directory prefix. Getting that backwards is
silent, and produces exactly the ambiguity this package exists to remove: a driver that
cannot find its blob looks identical to a driver that is not present.


## Phase 12 additions (pinned 2026-09-24)

Graphics foundation per `docs/GUI.md` — new to CLAY:

- **meson 1.12.1 + ninja 1.13.2** — the Meson build system used by every
  freedesktop/Wayland/Mesa package (new to CLAY; built before anything else).
- **libffi 3.8.0** — hard dependency of wayland (also lets rootfs python use
  `ctypes`); autotools.
- **expat 2.8.5** — XML parser required by wayland; autotools.
- **libdrm 2.4.134, wayland 1.26.0, wayland-protocols 1.49, pixman 0.46.4,
  cairo 1.18.6** — the display/rendering base. wayland-protocols is pinned
  under the name `waylandprotocols` (parser allows `[a-z0-9]+` only, same
  convention as `utillinux`).
- **libevdev 1.13.7 + libudev-zero 1.0.5 + libinput 1.32.0** — input stack
  (libudev-zero provides libudev.so shim for libinput; udev/eudev deferred
  to Phase 13 with wlroots).
- **libxkbcommon 1.13.2, seatd 0.9.3, libglvnd 1.7.0, mesa 23.3.6** — keyboard
  mapping, seat management (logind replacement), GL dispatch, and the GL stack.
  Mesa configured for gallium `virgl`+`swrast` with EGL/GBM only (no GLX/X11,
  no Vulkan, no LLVM) — the QEMU-friendly virgl guest driver set. Mesa 23.3.6 is
  the newest line that builds against glibc 2.44: a local patch
  (`sources/mesa-glibc238-threads.patch`) makes its `meson.build` select the
  native C11 `<threads.h>` that glibc ≥ 2.38 provides, instead of the bundled
  `once_flag`/`call_once` shim that now collides with glibc.
- Hash policy: all pinned from official HTTPS (github release/archive, gitlab
  releases/archive, cairographics, dri.freedesktop, sr.ht); sha256 of the
  downloaded tarballs. GitHub/GitLab tag archives are immutable, so re-fetches
  reproduce the same bytes.

## Integrity notes (as verified 2026-09-18; fetch re-runs 2026-09-22, 2026-09-23, 2026-09-24, and M7 2026-10-17)

### What `scripts/fetch-sources.sh` checks, measured 2026-10-17

* **sha256, every pin, mandatory.** A mismatch fails the script. 146 sources, 0 failures.
* **GPG, where the material exists.** The script runs `gpgv --status-fd` with the two keyrings
  in `sources/` (`gnu-keyring.gpg`, `libxcrypt-gpgkey.asc`) against any `<tarball>.sig`/`.asc`
  present, and classifies by gpgv's own status: `VALIDSIG` = verified (16 sources),
  `BADSIG`/`EXPKEYSIG`/`REVKEYSIG` for a key this tree holds = **FAIL**, `NO_PUBKEY` = reported
  as unverifiable and counted (busybox, elfutils, shadow), and a signature gpgv cannot read =
  **FAIL**.
* **What is NOT verified.** 127 sources have no upstream signature in `sources/`, so for those
  the pinned hash is the only check. A pinned hash proves the bytes did not change since the pin
  was written; it does not prove who published them. GPG is the only check in the tree that can
  authenticate a publisher, and it covers 16 of 146 sources today.

### Earlier runs (2026-09-18 .. 2026-09-24)

- All **66** pin locks above were downloaded over HTTPS from their official
  upstreams and their SHA-256s match the pinned hashes above
  (`scripts/fetch-sources.sh`: 66 verified, 0 failed).
- GNU packages (binutils, gcc, gmp, mpfr, mpc, glibc, m4, bash, coreutils,
  diffutils, findutils, gawk, grep, gzip, make, patch, sed, tar): detached `.sig`
  verified with `gpg --verify` — **Good signatures** (release managers; keys from the
  official GNU keyring plus keyserver imports where the keyring lagged).
- Linux: hash matches the kernel's own `sha256sums.asc` for the `v6.x` directory
  (fetched from `cdn.kernel.org`).
- BusyBox: `.sig` verified — Good signature from Denis Vlasenko
  (busybox maintainer; key imported from a keyserver).
- file 5.46: `.asc` verified — Good signature from Christos Zoulas (key imported).
- xz 5.6.4: `.sig` verified — Good signature from Lasse Collin (tukaani.org; key imported).
- ncurses 6.5: **no upstream GPG signature exists** (Thomas Dickey does not sign
  releases); verified by SHA-256 against the pinned hash only.
- nano 9.2 (added 2026-09-22): detached `.sig` verified — **Good signature**
  from Benno Schulenberg (nano maintainer; key imported from
  keyserver.ubuntu.com).
- mandoc 1.14.6 (added 2026-09-22): upstream (mandoc.bsd.lv) publishes **no
  detached signature** — SHA-256 pinned from the official HTTPS snapshot only.
- man-pages 6.19 (added 2026-09-22): kernel.org publishes **no detached
  signature** for the man-pages tarballs — SHA-256 pinned from the official
  HTTPS download only (same policy as flex/python/zlib).

## Additions for self-hosting passes 2+3 (pinned 2026-09-19)
New pins, and why each is needed:

- **python 3.12.12** — glibc ≥ 2.28 requires python3 at build time; the native
  glibc rebuild (chroot pass 2) has no host python available.
- **bison 3.8.2, flex 2.6.4** — required by the kernel build (kconfig parser);
  built natively in the chroot before the kernel.
- **bc 1.08.1** — listed as required by the kernel build docs.
- **zlib 1.3.1, elfutils 0.196 (libelf)** — the kernel's objtool links
  libelf (and libelf links zlib); elfutils is built natively in the chroot
  before the kernel (same reason LFS ships elfutils in chapter 8).

Integrity of the new pins:

- bison 3.8.2: detached `.sig` verified — **Good signature** from Akim Demaille
  (key imported from keyserver.ubuntu.com; the project GNU keyring lagged).
- bc 1.08.1: detached `.sig` verified — **Good signature** from Ken Pizzini
  (key imported from keyserver.ubuntu.com).
- flex 2.6.4: tarballs were removed from ftp.gnu.org; the release asset lives
  on the upstream GitHub (westes/flex) which publishes **no signature** —
  SHA-256 pinned from the official HTTPS asset only.
- python 3.12.12: upstream moved from GPG to **Sigstore bundles** (PEP 761);
  no GPG and no plain hash on the release page — SHA-256 pinned from the
  official HTTPS download only (same policy as ncurses).
- elfutils 0.196: detached `.sig` verified — **Good signature** from Aaron
  Merey (maintainer; key imported from keyserver.ubuntu.com).
- bzip2 1.0.8: detached `.tar.gz.sig` verified — **Good signature** from Mark
  Wielaard (maintainer; key imported from keyserver.ubuntu.com). Needed
  natively in the chroot: nothing there unpacks `.tar.bz2` (elfutils,
  busybox) — the CLAY tar wants `lbzip2`, which was never in scope.
- pkgconf 2.3.0: upstream publishes **no signature** (no `.asc` on the
  distfiles host) — SHA-256 pinned from the official HTTPS asset only (same
  policy as flex/python/zlib). Needed natively: elfutils configure hard-fails
  without a pkg-config binary, even with debuginfod disabled.
- perl 5.44.0: CPAN publishes **no GPG signature** for the tarball — SHA-256
  pinned from the official HTTPS asset, cross-checked against the metacpan
  API record for the release (same version, URL, and hash). Needed natively:
  the kernel build runs perl host scripts (`lib/build_OID_registry` etc.);
  amputating the consumers (KEYS/X.509 stack) would gut NFS/SMB/fscrypt, so
  perl joins the chroot as step 3d instead.
- zlib 1.3.1: release assets on the official madler/zlib GitHub publish
  **no signature** — SHA-256 pinned from the official HTTPS asset only.

## In-tree sources (no tarball, no pin — Phase 6, 2026-09-22)

- **clay-init 1.0** — the real init daemon lives in the repo at
  `src/clay-init/init.c`; there is no upstream tarball to download or sign,
  so it intentionally has no row above (versions.md pins *fetched* sources
  only). The `chroot-pkg-all.sh` clay-init want-block compiles it inside the
  chroot with `gcc -static` against CLAY's native glibc and packs it as
  `clay-init|1.0|` (empty deps). Integrity = git history, same as every
  other in-tree script; 40 fetch pins are unaffected.

## Phase 7 additions (2026-09-23)

- **grub 2.14** — dual-target (BIOS `i386-pc` + UEFI `x86_64-efi`). Built in
  chroot with native toolchain: `--with-platform=pc/efi`, `--disable-grub-mkfont`,
  `--disable-device-mapper`, `--disable-fuse`, `--disable-werror`. No runtime
  deps (static modules). GPG signature: **Good** from Daniel Kiper
  (BE5C23209ACDDACEB20DB0A28C8189F1988C2166, keyserver.ubuntu.com).
- **Package signing framework — status.** Upstream *tarball* signatures were
  and are enforced by `fetch-sources.sh` (detached `.sig`/`.asc`, **Good**
  keys). Package-level *`.clay`* signing was scoped in Phase 7 but is **not
  yet implemented** as of Phase 8: `chroot-pkg-all.sh`/`mkpkg.sh` produce no
  `.sig` files (none exist in `packages/`), `pkg-closure.sh` performs no
  signature verification, and no keypair exists in the tree. It remains a
  documented release-gate TODO — nothing in these docs implies enforcement.
- **BIOS GRUB limitation** — `grub-install --target=i386-pc` requires a block
  device; host container lacks loop module (`CONFIG_BLK_DEV_LOOP=m`, not loaded).
  Manual `grub-mkimage` for i386-pc fails with GRUB 2.14 `ld.gold` bug
  (`kernel.img` start address 0x9074 vs 0x9000). Since Phase 8 the failure is
  **non-fatal** in `mkunion.sh` (WARN), because the ESP image is already
  written and the pipeline still needs to emit the ESP `grub.cfg`.
  Integrity of GRUB UEFI modules verified by `grub-install` internal checks.

## Phase 8 additions (2026-09-23)

- **libxcrypt 4.5.2** — glibc 2.44 no longer ships libcrypt, so a separate
  provider is required for `crypt()`/`crypt_r()` and `libcrypt.so.1` (shadow's
  `login` links it). Sibling-package technique: shadow's want-block extracts
  the libxcrypt `.clay` into a sysroot and builds with `CPPFLAGS`/`LDFLAGS`/
  `LD_LIBRARY_PATH` pointing at it; the booted system resolves `libcrypt.so.1`
  from the union. GPG signature: **Good** from Björn 'besser82' Esser
  (678CE3FEE430311596DB8C16F52E98007594C21D, keyserver.ubuntu.com).
- **shadow 4.20.2** — full user-account stack (login/su/passwd/useradd/
  userdel/usermod/groupadd/vipw…). `--without-libpam` (CLAY authenticates
  directly against `/etc/shadow`, no PAM), `--disable-logind` (no libsystemd),
  `--with-libbsd=no` (uses shadow's bundled OpenBSD `readpassphrase.c`),
  `--disable-nls`. GPG signature: **Good** from Alejandro Colomar
  (4BB26DF6EF466E6956003022EB89995CC290C2A9, keyserver.ubuntu.com).
- **Accounts: no default password.** root and the first non-root user `clay`
  (uid/gid 1000, wheel) are seeded **locked** in `/etc/shadow` — the field is `!`,
  an impossible hash, so `login` refuses it and `passwd -u` refuses to unlock it.
  `/etc/shadow` + `/etc/gshadow` are mode 600 and root-owned in the image (the
  chroot userns build maps every staged file to uid 0), so users cannot read them.

  This replaces the previous state, which seeded both accounts with deterministic
  SHA-512 hashes of the plaintext `clay` (salts `CLAYSALT` and `CLAYUSR1`,
  generated by `openssl passwd -6 -salt <salt> clay`) and published that plaintext
  and that exact invocation in this file. Reproducibility of the seed was the stated
  benefit; the cost was that every CLAY system built from this repository shipped a
  credential that anyone who had read the repository could use. The hashes were also
  *derived* from the plaintext, so this was a published credential rather than a weak
  hash — see [privilege-model.md](privilege-model.md) for the finding and the model.

  The administrator credential is now set by `clay-install` on the **installed**
  root, from `--admin-password-file`, `--admin-password`, an interactive prompt, or
  an explicit `--no-credential`. The installer refuses to run without one of those,
  and the refusal happens before any device is touched. The hash is SHA-512 with a
  **fresh random salt per installation** — deliberately not reproducible, because
  reproducibility here means every installation shares a hash.

## Phase 9 additions (2026-09-24)

- **clay-pkg 1.0** — on-box package manager (in-tree source at
  `src/clay-pkg/clay-pkg.sh`). Installed to `/usr/bin/clay-pkg` with state in
  `/var/lib/clay/installed/`. Commands: `install` (verifies sig + deps),
  `remove`, `upgrade`, `list`, `info`, `verify`, `verify-installed`. No runtime
  deps beyond bash + gpg + tar.
- **Package signing enforcement** — every `.clay` package has a detached
  signature (`.sig`) produced by `mkpkg.sh`. Public key at `keys/clay-release-ed25519.pub`
  (gitignored `keys/`), installed to
  `/usr/lib/clay/trusted-keys/clay-release-ed25519.pub` for verification.
  `pkg-closure.sh` enforces signature verification.

  **Superseded.** This used to be a detached OpenPGP RSA-4096 signature with the public
  key at `/etc/clay/clay-pkg-signing-key.asc`. That scheme was unverifiable in the only
  place it mattered: measured on the installed root, `gpg`, `gpgv` and `sqv` are all
  absent, and the installation medium carried 144 packages and **0** `.sig` files. The
  signing was real and the verification was never performed by anything that would run.

  The current scheme is Ed25519 via `openssl pkeyutl`, signing the byte string
  `clay-package-v1 <sha256 of the .clay file>`. `openssl` is already in the package set
  (`openssl-3.5.7-x86_64.clay` owns `/usr/bin/openssl`), so this adds **no** new runtime
  dependency — which is exactly the constraint that made the GPG scheme unusable.
  `clay-install` verifies every package before extraction and again at extraction, and
  refuses the install on any `REJECTED` or `UNKNOWN` result.
  See [privilege-model.md](privilege-model.md) and
  `docs/security-remediation-design.md` §1 for the trust model.

## Phase 11 additions (2026-09-24)

- **Full hardened rebuild (part 2, complete)** — all 41 runtime packages
  rebuilt via `scripts/chroot-pkg-all.sh` with the hardened flag set
  (`-std=gnu17/gnu++17 -O2 -fstack-protector-strong -fstack-clash-protection
  -fcf-protection=full -D_FORTIFY_SOURCE=3 -fPIC`, full RELRO/bind-now,
  noexecstack; PIE from `--enable-default-pie`). Special build rules that
  must NOT carry the hardened flags (each canary-verified in-chroot):
  - toolchain (binutils+gcc) and glibc build plain, as before (glibc's
    hardening comes from its own configure switches
    `--enable-stack-protector=strong --enable-bind-now` + CET auto-detect);
  - grub 2.14 builds with its own flags (BIOS `i386-pc` target is `-m32`
    freestanding code — `-fcf-protection=full` is rejected by cc1 for that
    target, and grub sets `-fno-stack-protector`/`-fno-PIE` itself).
  Delivered: 41 `.clay` + 41 `.sig` in `packages/`, closure verified.
- **go 1.22.5** — the Go **binary** distribution (`go1.22.5.linux-amd64.tar.gz`,
  a `linux-amd64` toolchain bundle, not a source tarball). Extracted into the
  stage as `/usr/lib/go-1.22` with `/usr/bin/go` + `/usr/bin/gofmt` symlinks.
  SHA-256 pinned from go.dev (`904b924d…`); no GPG signature (Go publishes
  checksums only, via the download page). Packed as `go|1.22.5|glibc`.
- **clay-repo-server 1.0** — package repository HTTP server (in-tree Go source
  at `src/clay-repo-server/`). Static binary built `CGO_ENABLED=0` (no libc
  runtime deps); Gorilla mux/handlers + httpsnoop are `go mod vendor`ed so the
  chroot build needs no network. Installed to `/usr/bin/clay-repo-server`; ships
  a systemd unit (unused — clay-init is PID 1, unit kept as a reference config).
  Manifest deps: `go` (build-time tool; the binary itself is static), `xz`
  (run time).
  **M5 note, closed in M6:** the server needs `xz` **at run time**. Reading a
  package's manifest — the only place its dependency list exists, and the
  reason the index can carry deps — means decompressing the package, because
  `mkpkg.sh` writes `.clay/manifest` as the last member of the archive. Go's
  standard library has no xz decoder and the project takes no new dependency,
  so the server execs `xz -dc`, exactly as `clay-pkg` and `clay-install`
  already do. **`chroot-pkg-all.sh` declared only `go`, so `xz` was undeclared
  until the package was next rebuilt. It was rebuilt in M6** — the
  `chroot-pkg-all.sh` + `mkunion.sh` run that put the M4 `clay-pkg` and this
  M5 server into `clay.img` — and the manifest line now reads `go,xz`.
  Operating notes, including TLS-via-reverse-proxy, are in
  `src/clay-repo-server/README.md`.

## Phase 10 additions (2026-09-24)

- **clay-pkg 1.1** — remote repository operations:
  - `sync`: fetches `index.txt` from repositories in `/etc/clay/repos.conf`
    (format: `name|url|enabled`), builds local index at `/var/lib/clay/index/`.
    Index format: `name|version|arch|deps|sha256|description|url`.
  - `search <term>`: case-insensitive search over local index (name + description).
  - `install-remote <name>`: downloads package from repo URL, verifies GPG signature, checks dependencies, installs.
  - `upgrade-all`: compares installed versions against index, downloads and upgrades outdated packages.
  - `history`: shows transaction log from `/var/lib/clay/history.log` (txn-id, type, timestamp, details).
  - `rollback <txn-id>`: reverts a transaction (remove for install, reinstall for remove/upgrade).
- **Transaction logging** — every install/remove/upgrade appends to `/var/lib/clay/history.log` with txn-id, type, timestamp, details. Enables audit trail and rollback.
- **Repository configuration** — `/etc/clay/repos.conf` (name|url|enabled). The trusted
  keyring for package verification is at `/usr/lib/clay/trusted-keys/*.pub`, staged by
  `mkunion.sh` as site policy from `rootfs/` — **not** delivered with a package or a medium.
  (Superseded: the public key used to sit at `/etc/clay/clay-pkg-signing-key.asc` as a single
  armored file.)
- **Verification** — `verify-phase10.sh` (13 checks): sync, search, list, history, upgrade-all, rollback, info, install-remote all execute on-box. Network operations fail gracefully without repo server.

## Downgrade: gawk 5.4.1 → 5.3.2 (2026-09-19, see toolchain-notes.md)

gawk 5.4.1 mis-compiles gcc 15.3.0's option tables: `opt-gather.awk` output
differs from gawk 5.3.2 (drops the `###Driver` marker, injects a stray `0`
line), which corrupts `optionlist` and makes `options.cc` emit a cascade of
`#error … does not have a Var() flag` — the chroot-native gcc build died in
`make all-gcc`. Host gawk 5.3.2 (Fedora) generates correct output, proven by
both host gcc builds. gawk 5.3.2: detached `.sig` verified — **Good
signature** from Arnold Robbins (maintainer; key imported from
keyserver.ubuntu.com).

## Base packages (pinned 2026-09-20, Phase 2 closeout)

- **util-linux 2.42.3, iproute2 7.2.0, e2fsprogs 1.47.4** — SHA-256 verified
  against kernel.org `sha256sums.asc` lists, each **Good signature** from the
  kernel.org checksum autosigner (key imported from keyserver.ubuntu.com).
- **procps-ng 4.0.7** (row name `procps`) — sourceforge publishes **no
  signature** — SHA-256 pinned from the official HTTPS asset only.
- **vim 9.2.1122** — GitHub tag tarball, **no signature** — SHA-256 pinned
  from the official HTTPS asset only. Caveat: vim tags are rolling patch
  markers (`v9.2.NNNN`), not static releases; the pin freezes this exact tag,
  and re-fetching later must still hash-match or fail loudly. Row name `vim`
  (the fetch parser only accepts `[a-z0-9]+`; same reason for `utillinux`).

## Host build prerequisites (Phase 1)

All build steps run as the unprivileged `clay` user inside project-owned paths
(`toolchain/` for the cross toolchain, `build/` for build dirs), per README §0 rule 11.

| Item | Requirement | Host status (audit 2026-09-17) |
|------|-------------|--------------------------------|
| OS | x86_64 Linux | Fedora Linux 44 (Server) |
| compiler | host gcc + g++ (bootstrap for pass 1) | present |
| binutils | host as/ld (assembler for pass 1 build) | present |
| make | GNU make | present |
| misc | bash, gpg, curl, tar, xz, bzip2, sha256sum, texinfo | present |
| disk | sources (~400 MB) + toolchain (~3 GB) | see `docs/host-audit.md` |
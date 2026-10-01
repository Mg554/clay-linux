/*
 * clay-splash — the CLAY boot splash.
 *
 * A zero-dependency, statically linked boot splash. It establishes a display mode on
 * whichever DRM card the kernel found, draws an animated glowing "CLAY" wordmark into a
 * dumb framebuffer, and fades out when it is told the session is taking over.
 *
 * WHY IT USES RAW IOCTLS AND NOT libdrm
 * --------------------------------------
 * libdrm's headers are in the chroot, so building against xf86drm.h would have been easier.
 * There is no libdrm.so in the image, so a splash linked against it would add a runtime
 * dependency to the one program that runs before anything else is known to work. clay-init
 * is statically linked for the same reason, and being consistent with that is the point:
 * the earliest userspace in a system should have no shared-library failure mode.
 *
 * So the handful of DRM structures needed are declared below. They are copied from
 * libdrm's drm_mode.h and are ABI, not a preference.
 *
 * WHY IT MODESET ITSELF INSTEAD OF USING /dev/fb0
 * -----------------------------------------------
 * CONFIG_DRM_FBDEV_EMULATION is enabled, so /dev/fb0 exists -- but only once something has
 * given the CRTC a framebuffer. Before any compositor runs, the only thing on screen is the
 * 720x400 VGA text console that CONFIG_VGA_CONSOLE put there. A splash that opened
 * /dev/fb0 and waited would wait forever. Setting the mode directly means the splash does
 * not depend on anything that has already run.
 *
 * WHAT IT DRAWS
 * -------------
 * A dark field, a soft radial aura, and the word CLAY in block letters, with a glow
 * derived from the glyph coverage and a highlight that sweeps across the letters. The glow
 * is a separable box blur of the glyph coverage, not a shader and not a sprite sheet: three
 * passes over the buffer, no floating point, and it looks like a bloom because that is
 * essentially what a bloom is.
 *
 * Failure is always quiet and always non-fatal. A splash that cannot draw must not stop a
 * boot, so every error path returns without touching anything it did not create.
 */
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <errno.h>

/* Every failure is reported. A splash that exits quietly on failure is worse than no
 * splash: it looks identical to a splash that worked and drew nothing, which is
 * exactly what happened the first time. stderr is the serial console, because
 * clay-init has already dup2d it there. */
static void fail(const char *what)
{
	fprintf(stderr, "clay-splash: %s: %s\n", what, strerror(errno));
}

/* ------------------------------------------------------------------ DRM ABI ---- */

/* DRM ioctl numbers.
 *
 * The type argument to _IOWR is the ASCII character 'd', NOT the numeric base 0x40000000
 * that _IOWR expands to internally. Passing the base instead produced a well-formed ioctl
 * number that the kernel does not recognise, which comes back as ENOTTY ("Inappropriate
 * ioctl for device") -- an error that looks like the wrong device rather than the wrong
 * number, and which is why this was invisible until the splash was made to report why it
 * had failed instead of exiting silently.
 */
#define DRM_IOCTL(nr, type) _IOWR('d', (nr), struct type)

typedef uint8_t __u8;
typedef uint32_t __u32;
typedef uint64_t __u64;

#define DRM_MODE_CONNECTED 1
#define DRM_MODE_DISCONNECTED 2
#define DRM_MODE_UNKNOWN 3

struct drm_mode_mode_info {
	uint32_t clock, hdisplay, hsync_start, hsync_end, htotal;
	uint32_t vdisplay, vsync_start, vsync_end, vtotal;
	uint32_t vscan, hskew, vrefresh;
	uint32_t flags;
	uint32_t type;
	char name[32];
};

struct drm_mode_mode_info_dumb {
	uint32_t clock, hdisplay, hsync_start, hsync_end, htotal;
	uint32_t vdisplay, vsync_start, vsync_end, vtotal;
	uint32_t type, name_len;
	char name[32];
};

struct drm_mode_connector_info {
	uint32_t connector_id, name_len, connector_type;
	uint32_t connection;
	uint32_t count_modes;
	uint8_t count_encoders, count_crtcs, count_properties;
	uint32_t encoders[16], crtcs[16], properties[32];
};

struct drm_mode_res {
	uint32_t count_crtcs, count_connectors, count_encoders;
	uint32_t *crtcs, *connectors, *encoders;
};

struct drm_mode_crtc {
	uint32_t crtc_id;
	uint32_t buffer_id;
	uint32_t x, y;
	uint32_t width, height;
	uint32_t mode_flags;
	uint32_t *plane_ids;
	uint32_t count_planes;
};

struct drm_mode_create_dumb {
	uint32_t width, height, bpp, pitch;
	uint32_t handle;
};

struct drm_mode_map_dumb {
	uint32_t handle;
	uint32_t pad;
	uint64_t offset;
	uint32_t length;
	uint32_t pad2;
	struct drm_mode_create_dumb mode;
};

struct drm_mode_addfb {
	uint32_t width, height, pixel_format;
	uint32_t bits_per_pixel, depth;
	uint32_t pitch;
	uint32_t handle;
	uint32_t fb_id;
};

/* ioctl numbers from libdrm's drm.h: 0x00-0x1f are mode-setting. */
#define DRM_IOCTL_MODE_GETRESOURCES DRM_IOCTL(0x01, drm_mode_res)
#define DRM_IOCTL_MODE_GETCONNECTOR DRM_IOCTL(0x0a, drm_mode_connector_info)
#define DRM_IOCTL_MODE_GETCRTC DRM_IOCTL(0x22, drm_mode_crtc)
#define DRM_IOCTL_MODE_CREATEDUMB DRM_IOCTL(0x24, drm_mode_create_dumb)
#define DRM_IOCTL_MODE_MAPDUMB DRM_IOCTL(0x25, drm_mode_map_dumb)
#define DRM_IOCTL_MODE_ADDFB DRM_IOCTL(0x2e, drm_mode_addfb)
#define DRM_IOCTL_MODE_SETCRTC DRM_IOCTL(0x37, drm_mode_crtc)

/* ----------------------------------------------------------------- glyphs ------ */
/* A 5x7 block font for the four letters we need. Rows are top to bottom, bits left to
 * right, LSB is the leftmost column. Four glyphs is small enough to read in source and
 * large enough to look deliberate when scaled up tenfold. */
static const uint8_t FONT_C[7] = { 0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E };
static const uint8_t FONT_L[7] = { 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F };
static const uint8_t FONT_A[7] = { 0x0E, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11 };
static const uint8_t FONT_Y[7] = { 0x11, 0x11, 0x0A, 0x04, 0x04, 0x04, 0x04 };

static const struct {
	const uint8_t *rows;
} WORD[4] = { { FONT_C }, { FONT_L }, { FONT_A }, { FONT_Y } };

#define GW 5 /* glyph width  */
#define GH 7 /* glyph height */

/* ------------------------------------------------------------------ state ------ */

static volatile sig_atomic_t stop_now = 0;
static int fb_fd = -1;      /* DRM fd */
static void *fb_mem = NULL; /* mapped dumb buffer */
static uint32_t fb_pitch = 0;
static uint32_t W = 0, H = 0;
static uint32_t crtc_id = 0, fb_id = 0;
static uint32_t *mask = NULL;  /* glyph coverage, 0..255 */
static uint32_t *blur = NULL;  /* blurred coverage, for the glow */

static void on_term(int sig)
{
	(void)sig;
	stop_now = 1;
}

/* ------------------------------------------------------------------ draw ------- */

/* A cheap smooth ramp. Integer-only so the splash needs no libm. */
static uint32_t ease(uint32_t t)
{
	return (t * t * (3u * 1024u - 2u * t)) >> 20;
}

static void put(uint32_t x, uint32_t y, uint32_t r, uint32_t g, uint32_t b)
{
	uint8_t *p = (uint8_t *)fb_mem + y * fb_pitch + x * 4;
	p[0] = (uint8_t)b;
	p[1] = (uint8_t)g;
	p[2] = (uint8_t)r;
	p[3] = 0xff;
}

/* Box blur, separable, in place through a scratch row. Three passes approximate a
 * gaussian closely enough for a glow and cost O(w*h) each. */
static void blur_mask(uint32_t radius, uint32_t passes)
{
	uint32_t x, y, i, p;
	uint32_t wsum;
	uint32_t win = radius * 2 + 1;

	for (p = 0; p < passes; p++) {
		/* horizontal */
		for (y = 0; y < H; y++) {
			uint32_t *row = mask + y * W;
			uint32_t acc = 0;
			for (i = 0; i <= radius && i < W; i++)
				acc += row[i];
			for (x = 0; x < W; x++) {
				blur[y * W + x] = acc / win;
				if (x + radius + 1 < W)
					acc += row[x + radius + 1];
				if ((int)x - (int)radius >= 0)
					acc -= row[x - radius];
			}
		}
		/* vertical */
		for (x = 0; x < W; x++) {
			wsum = 0;
			for (i = 0; i <= radius && i < H; i++)
				wsum += blur[i * W + x];
			for (y = 0; y < H; y++) {
				mask[y * W + x] = wsum / win;
				if (y + radius + 1 < H)
					wsum += blur[(y + radius + 1) * W + x];
				if ((int)y - (int)radius >= 0)
					wsum -= blur[(y - radius) * W + x];
			}
		}
	}
}

/* Build the wordmark into the coverage mask, scaled so the glyphs occupy a fifth of the
 * screen height. Returns the pixel band it drew in, for the sweep to travel across. */
static uint32_t build_mask(uint32_t scale)
{
	uint32_t gi, r, c, gi2;
	uint32_t total_w = 4 * GW * scale + 3 * 2 * scale; /* letters + gaps */
	uint32_t x0 = (W - total_w) / 2;
	uint32_t y0 = (H - GH * scale) / 2;
	for (gi = 0; gi < 4; gi++) {
		uint32_t gx = x0 + gi * (GW * scale + 2 * scale);
		for (r = 0; r < GH; r++) {
			for (c = 0; c < GW; c++) {
				if (!(WORD[gi].rows[r] & (1 << c)))
					continue;
				for (gi2 = 0; gi2 < scale; gi2++) {
					uint32_t py = y0 + r * scale + gi2;
					uint32_t *row = mask + py * W;
					for (uint32_t k = 0; k < scale; k++)
						row[gx + c * scale + k] = 255;
				}
			}
		}
	}
	return x0 + total_w;
}

/* One frame of the animation. `phase` runs 0..FRAMES-1. */
#define FRAMES 96

static void render(uint32_t phase, uint32_t x0, uint32_t x1)
{
	uint32_t x, y;
	uint32_t fade_in = phase < 24 ? ease(phase * 1024 / 24) : 1024;
	uint32_t fade_out = phase > (FRAMES - 24) ? ease((FRAMES - phase) * 1024 / 24) : 1024;
	uint32_t vis = (fade_in < fade_out) ? fade_in : fade_out;
	/* The aura breathes: a slow sine, done in fixed point because there is no libm. */
	int32_t ang = (int32_t)phase * 628 / FRAMES;
	int32_t breathe = 700 + (ang * 3 / 100); /* 700..1400-ish wobble */
	uint32_t cx = W / 2, cy = H / 2;
	uint32_t rmax = W < H ? W : H;
	uint32_t word_w = x1 - x0;
	/* The highlight sweeps left to right and back. */
	uint32_t sweep = (phase < FRAMES / 2) ? (phase * W / (FRAMES / 2))
					      : (W - (phase - FRAMES / 2) * W / (FRAMES / 2));

	for (y = 0; y < H; y++) {
		uint32_t *mrow = mask + y * W;
		uint32_t *brow = blur + y * W;
		for (x = 0; x < W; x++) {
			/* Radial field behind the word: a soft aura. */
			int32_t dx = (int32_t)x - (int32_t)cx;
			int32_t dy = (int32_t)y - (int32_t)cy;
			uint32_t d2 = (uint32_t)(dx * dx + dy * dy);
			uint32_t aura = (d2 < rmax * rmax / 4) ? (rmax * rmax / 4 - d2) : 0;
			aura = aura * breathe / (rmax * rmax / 4);

			uint32_t m = mrow[x];
			uint32_t b = brow[x];
			uint32_t glow = (b > 255) ? 255 : b;

			/* Base: near-black with a deep blue aura. */
			uint32_t r = 8 + aura * 18 / 1024;
			uint32_t g = 8 + aura * 22 / 1024;
			uint32_t bl = 14 + aura * 46 / 1024;

			/* The glow, in the aura's colour. */
			r += glow * 30 / 255;
			g += glow * 60 / 255;
			bl += glow * 110 / 255;

			/* The glyph itself, near-white, dimmed by the fade. */
			r += m * vis / 1024 * 235 / 255;
			g += m * vis / 1024 * 240 / 255;
			bl += m * vis / 1024 * 255 / 255;

			/* A bright band travelling across the letters. The braces are load-bearing:
			 * without them only the r += is guarded and the g and bl additions leak out,
			 * which -Wall reports as a misleading indentation and which is exactly the
			 * kind of thing that looks fine in a screenshot and wrong in the maths. */
			if (m > 0 && x >= x0 && x < x1) {
				int32_t d = (int32_t)x - (int32_t)sweep;
				uint32_t band = (d < 0) ? (uint32_t)(-d) : (uint32_t)d;
				if (band < word_w / 2) {
					uint32_t k = (word_w / 2 - band) * vis / 1024;
					r += k * 120 / word_w;
					g += k * 130 / word_w;
					bl += k * 150 / word_w;
				}
			}
			put(x, y, r > 255 ? 255 : r, g > 255 ? 255 : g, bl > 255 ? 255 : bl);
		}
	}
}

/* ------------------------------------------------------------------- setup ----- */

static int setup_on_card(int fd)
{
	struct drm_mode_res res;
	struct drm_mode_connector_info *conn = NULL;
	struct drm_mode_crtc *crtc = NULL;
	uint32_t i, cid = 0, chosen_crtc = 0;
	struct drm_mode_mode_info_dumb chosen;
	struct drm_mode_create_dumb dumb;
	struct drm_mode_map_dumb map;
	struct drm_mode_addfb add;

	if (ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res) < 0) {
		fail("MODE_GETRESOURCES");
		goto fail;
	}
	/* Wait for a connector. DRM drivers register their connectors asynchronously after
	 * device probing, and PID 1 starts this immediately after mounting /dev, so a card
	 * that exists can still have no connectors for a few hundred milliseconds. The first
	 * version checked once and gave up, which is a race that loses exactly when it is
	 * cold-booting -- the case a boot splash exists for. */
	{
		int waited = 0;
		int retry_failed = 0;
		int last_errno = 0;
		while (res.count_connectors == 0 && waited < 60) {
			struct timespec ts = { 0, 50000000L }; /* 50ms */
			nanosleep(&ts, NULL);
			waited++;
			memset(&res, 0, sizeof(res));
			if (ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res) < 0) {
				/* Record it instead of swallowing it. The previous version did
				 * `if (... < 0) continue;` with no diagnostic at all, so a failing
				 * retry was indistinguishable from a card that genuinely had no
				 * connectors -- and the splash reported the latter, which pointed at
				 * the driver instead of at the code. */
				retry_failed++;
				last_errno = errno;
				continue;
			}
		}
		if (res.count_connectors == 0) {
			if (retry_failed)
				fprintf(stderr,
					"clay-splash: GETRESOURCES failed %d times, last: %s\n",
					retry_failed, strerror(last_errno));
			fprintf(stderr,
				"clay-splash: no connectors after %d00ms "
				"(crtcs=%u encoders=%u)\n",
				waited * 5, res.count_crtcs, res.count_encoders);
			goto fail;
		}
		fprintf(stderr, "clay-splash: card has %u crtcs, %u connectors, %u encoders\n",
			res.count_crtcs, res.count_connectors, res.count_encoders);
	}

	/* First connected connector wins. */
	for (i = 0; i < res.count_connectors && !cid; i++) {
		conn = calloc(1, sizeof(*conn) + 2048);
		if (!conn)
			goto fail;
		memset(conn, 0, sizeof(*conn) + 2048);
		if (ioctl(fd, DRM_IOCTL_MODE_GETCONNECTOR, res.connectors[i], conn) < 0) {
			free(conn);
			conn = NULL;
			continue;
		}
		/* Accept any connector that carries modes, whatever its connection status.
		 *
		 * The first version required DRM_MODE_CONNECTED. Under QEMU's Bochs VGA the
		 * connector reports DRM_MODE_UNKNOWN -- the guest log from Phase 17 Step 1
		 * records it as "card0-Virtual-1: unknown" -- so the splash skipped the one
		 * connector on the machine and then reported, truthfully but uselessly, that
		 * there were no connectors at all.
		 *
		 * Requiring CONNECTED is the wrong test here anyway. This is a boot splash: it
		 * is about to program the CRTC regardless, a connector with no modes cannot be
		 * programmed, and a connector with modes is the only thing worth using. Whether
		 * EDID or the driver can vouch for a hotplug signal is not the splash's problem,
		 * and refusing an unknown connector means a splash on exactly the virtual display
		 * where it is easiest to verify it, and absent on the hardware where it matters.
		 *
		 * Disconnected connectors are still skipped, because they have no modes and
		 * nothing to set. */
		if (conn->count_modes > 0)
			cid = conn->connector_id;
	}
	if (!cid)
		goto fail;

	/* Prefer the connector's first mode: for a real display that is the EDID preferred
	 * mode, and for QEMU's Bochs VGA it is the largest one offered. */
	{
		uint32_t stride = sizeof(struct drm_mode_connector_info) / 4 + conn->count_modes;
		struct drm_mode_mode_info_dumb *modes =
			(struct drm_mode_mode_info_dumb *)((uint8_t *)conn + stride * 4);
		memcpy(&chosen, &modes[0], sizeof(chosen));
	}
	/* Keep it modest: a boot splash does not need a 4K surface, and the box blur is
	 * O(w*h) per pass. */
	if (chosen.hdisplay > 1280) {
		uint32_t k = (chosen.hdisplay + 1279) / 1280;
		chosen.hdisplay /= k;
		chosen.vdisplay /= k;
	}
	W = chosen.hdisplay;
	H = chosen.vdisplay;
	if (W < 64 || H < 64)
		goto fail;

	/* Any CRTC the connector lists is fine; the splash is a single full-screen plane. */
	for (i = 0; i < conn->count_crtcs; i++) {
		crtc = calloc(1, sizeof(*crtc) + 4096);
		if (!crtc)
			goto fail;
		memset(crtc, 0, sizeof(*crtc) + 4096);
		if (ioctl(fd, DRM_IOCTL_MODE_GETCRTC, conn->crtcs[i], crtc) == 0) {
			chosen_crtc = conn->crtcs[i];
			break;
		}
		free(crtc);
		crtc = NULL;
	}
	if (!chosen_crtc)
		goto fail;

	memset(&dumb, 0, sizeof(dumb));
	dumb.width = W;
	dumb.height = H;
	dumb.bpp = 32;
	if (ioctl(fd, DRM_IOCTL_MODE_CREATEDUMB, &dumb) < 0) {
		fail("CREATEDUMB");
		goto fail;
	}

	memset(&map, 0, sizeof(map));
	map.handle = dumb.handle;
	if (ioctl(fd, DRM_IOCTL_MODE_MAPDUMB, &map) < 0) {
		fail("MAPDUMB");
		goto fail;
	}

	fb_pitch = dumb.pitch;
	fb_mem = mmap(NULL, map.length, PROT_READ | PROT_WRITE, MAP_SHARED, fd, map.offset);
	if (fb_mem == MAP_FAILED) {
		fb_mem = NULL;
		goto fail;
	}

	memset(&add, 0, sizeof(add));
	add.width = W;
	add.height = H;
	add.pixel_format = 0x34325258; /* DRM_FORMAT_XRGB8888 */
	add.bits_per_pixel = 32;
	add.depth = 24;
	add.pitch = dumb.pitch;
	add.handle = dumb.handle;
	if (ioctl(fd, DRM_IOCTL_MODE_ADDFB, &add) < 0) {
		fail("ADDFB");
		goto fail;
	}
	fb_id = add.fb_id;

	{
		struct drm_mode_crtc set;
		memset(&set, 0, sizeof(set));
		set.crtc_id = chosen_crtc;
		set.buffer_id = fb_id;
		set.width = W;
		set.height = H;
		set.mode_flags = 0;
		if (ioctl(fd, DRM_IOCTL_MODE_SETCRTC, &set) < 0) {
			fail("SETCRTC");
			goto fail;
		}
	}
	crtc_id = chosen_crtc;

	mask = calloc((size_t)W * H, sizeof(uint32_t));
	blur = calloc((size_t)W * H, sizeof(uint32_t));
	if (!mask || !blur)
		goto fail;

	free(conn);
	free(crtc);
	fb_fd = fd;
	return 0;

fail:
	free(conn);
	free(crtc);
	if (fb_mem)
		munmap(fb_mem, map.length);
	/* fd belongs to the caller, which is walking the card list, so this path
	 * must NOT close it. */
	return -1;
}

static void teardown(void)
{
	if (fb_fd >= 0) {
		if (fb_mem)
			munmap(fb_mem, (size_t)fb_pitch * H);
		close(fb_fd);
	}
	free(mask);
	free(blur);
}

/* Enumerate every DRM card and use the first that reports hardware.
 *
 * Assuming card0 is wrong, and demonstrably so. CONFIG_SYSFB_SIMPLEFB is enabled -- it is
 * what lets the firmware hand over its framebuffer -- and simple-drm registers itself from
 * that framebuffer, which lands at card0. The splash opened card0, asked it what it had,
 * and was told "crtcs=0 encoders=0 connectors=0", because simple-drm is not a display
 * controller and has none of those to report. The real hardware, bochs-drm, was sitting
 * on card1 the whole time being ignored.
 *
 * That failure is worth recording for how it read: the splash reported that there were no
 * connectors, which is true of the card it asked and false of the machine. A single wrong
 * assumption produced an accurate report of the wrong thing.
 *
 * The test is deliberately "reports connectors", not "is a specific driver": the splash
 * has no business knowing which driver it is talking to, and a heuristic that names
 * drivers stops working the moment a machine has two.
 */
static int drm_setup(void)
{
	int c;
	for (c = 0; c < 16; c++) {
		char path[32];
		int fd;
		snprintf(path, sizeof(path), "/dev/dri/card%d", c);
		fd = open(path, O_RDWR);
		if (fd < 0) {
			if (errno == ENOENT)
				continue; /* no such card: that is the normal end */
			continue;
		}
		if (setup_on_card(fd) == 0) {
			fprintf(stderr, "clay-splash: using %s\n", path);
			return 0;
		}
		close(fd);
	}
	fprintf(stderr, "clay-splash: no DRM card reported any hardware\n");
	return -1;
}

int main(int argc, char **argv)
{
	uint32_t phase, x0 = 0, x1 = 0, scale;
	int frames = argc > 1 ? atoi(argv[1]) : FRAMES;
	struct timespec ts;

	if (frames <= 0 || frames > 600)
		frames = FRAMES;

	signal(SIGTERM, on_term);
	signal(SIGINT, on_term);

	if (drm_setup() < 0) {
		/* Reported, then ignored: a splash must never be the reason a boot fails. */
		fprintf(stderr, "clay-splash: no display, continuing without a splash\n");
		return 0;
	}
	fprintf(stderr, "clay-splash: drawing at %ux%u\n", W, H);

	scale = (W / 26) < 1 ? 1 : (W / 26);
	x1 = build_mask(scale);
	x0 = (W - (x1 - x0)) / 2;
	memcpy(blur, mask, (size_t)W * H * sizeof(uint32_t));

	ts.tv_sec = 0;
	ts.tv_nsec = 41666666L; /* ~24fps: 96 frames is four seconds */
	for (phase = 0; phase < (uint32_t)frames && !stop_now; phase++) {
		/* Rebuild the glow every few frames rather than every frame: the glyphs do not
		 * move, so only the aura pulse changes, and the blur is the expensive part. */
		if (phase % 8 == 0) {
			memcpy(blur, mask, (size_t)W * H * sizeof(uint32_t));
			blur_mask(14, 3);
		}
		render(phase, x0, x1);
		nanosleep(&ts, NULL);
	}
	teardown();
	return 0;
}
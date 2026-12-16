Image_State :: enum u8 {
	Loading;
	Ready;
	Failed;
}

// A load that failed for a reason that may pass (offline, sleep, 408, 429, 5xx) is tried again when it is
// next viewed, 2 s after the first failure, doubling to 5 min. Another 4xx, or bytes that don't decode, is final.
// Asking while it waits wakes a frame at the due time, so one still on screen retries with no input.
Retry :: struct {
	fails: u8;
	at_ms: s64; // 0: final
}

retry_fail :: (r: *Retry, status: int) {
	if status != 0 && status != 408 && status != 429 && status < 500 { r.at_ms = 0; return; }
	r.fails = min(r.fails + 1, 8);
	r.at_ms = to_milliseconds(current_time_monotonic()) + min(1000 << r.fails, 300_000);
}

retry_due :: (r: Retry) -> bool {
	if r.at_ms == 0 return false;
	left := r.at_ms - to_milliseconds(current_time_monotonic());
	if left > 0 request_wake(platform.time_now() + cast(float64) left / 1000);
	return left <= 0;
}

// Not drawable yet, but will be: loading, or failed with a retry to come.
retry_pending :: (state: Image_State, r: Retry) -> bool { return state == .Loading || (state == .Failed && r.at_ms != 0); }

Remote_Image :: struct {
	state: Image_State;
	retry: Retry;
	tex: gfx.Texture;
	size: Int2;
	frames: []gfx.Texture; // animated images: one texture per frame
	durations: []int;
	total_ms: int;
	last_use: u64;
	dominant: ui.Color; // most common opaque color of the first frame (profile banner fallback)
	blur: []u8; // the first frame shrunk to 12px, premultiplied: drawn stretched it is a blur (spoilers)
	blur_size: Int2;
	blur_tex: gfx.Texture; // made from blur on first use
}

// url -> image. Requests go through the discord library so they look like the
// official client's <img> loads and hit its HTTP cache.
images: Table(string, Remote_Image);

// url without its query -> the size of it drawn last. Resizing a pane asks the media proxy for new
// dimensions every frame; until a size loads the last one is drawn stretched, as a browser keeps an
// <img>'s old src on screen until the new one decodes. The key is a slice of the value's allocation.
images_shown: Table(string, string);

url_sans_query :: (url: string) -> string {
	q := find_index_from_left(url, #char "?");
	return ifx q < 0 then url else slice(url, 0, q);
}

image_shown_set :: (url: string) {
	found, last := table_find(*images_shown, url_sans_query(url));
	if found && last == url return;
	if found { table_remove(*images_shown, url_sans_query(url)); free(last); }
	v := copy_string(url);
	table_set(*images_shown, url_sans_query(v), v);
}

// The ready image drawn in place of url while url loads, or null.
image_stand_in :: (url: string) -> *Remote_Image {
	found, last := table_find(*images_shown, url_sans_query(url));
	if !found || last == url return null;
	im := table_find_pointer(*images, last);
	if !im || im.state != .Ready return null;
	im.last_use = app.frame;
	return im;
}

image_get :: (url: string, visible := true) -> *Remote_Image {
	if url == "" return null;
	im := table_find_pointer(*images, url);
	if im {
		im.last_use = app.frame;
		if im.state != .Failed || !retry_due(im.retry) || begins_with(url, E2E_URL) return im;
		im.state = .Loading;
	} else if begins_with(url, E2E_URL) {
		// An opened encrypted file (encrypted.jai): decoded from its bytes, never fetched.
		b := table_find_pointer(*blobs, url);
		if !b || b.state != .Ready return null;
		im = table_set(*images, copy_string(url), .{state = .Loading, last_use = app.frame});
		decode_submit(.{kind = .Image, url = copy_string(url), data = array_copy(b.data)});
		return im;
	} else {
		im = table_set(*images, copy_string(url), .{state = .Loading, last_use = app.frame});
	}
	key := url;
	// offline: a worker reads FASTCORD_MEDIA_DIR (no data); a script's `net fail` fails it as a dropped connection
	c := media_client(key);
	if c != null dc.fetch_media(c, .{url = key, kind = .Image, visible = visible});
	else if req_offline == .Fail { im.state = .Failed; retry_fail(*im.retry, 0); }
	else decode_submit(.{kind = .Image, url = copy_string(key)});
	return im;
}

// Called each frame: finished loads go to the decode workers, decoded images become textures.
images_receive :: () {
	if app.gpu_generation != gfx.device_generation() {
		app.gpu_generation = gfx.device_generation();
		textures_lost();
	}
	for c: connections() for * r: dc.client_take_media(c) {
		defer dc.media_result_free(c, r);
		if media_action_receive(r) || file_download_receive(r) || stt_download_receive(r) continue;
		if blob_receive(r) {
			app.ui.animating = true;
			continue;
		}
		if sounds_receive(r) continue;
		if twemoji_receive(r.url, r.status, r.data) continue;
		im := table_find_pointer(*images, r.url);
		if !im continue;
		if r.status != 200 || r.data.count == 0 {
			im.state = .Failed;
			retry_fail(*im.retry, r.status);
			continue;
		}
		if ends_with(r.url, ".woff2") || contains(r.content_type, "font") continue;
		// the worker owns the bytes now (same heap allocator as the client's)
		decode_submit(.{kind = .Image, url = copy_string(r.url), data = r.data});
		r.data = .[];
	}
	decode_upload();
	images_sweep();
	lottie_sweep();
	gifv_frame();
}

// Images asked for and not yet drawable (loading, decoding or waiting for upload): the startup bench.
images_pending :: () -> int {
	n := 0;
	for images n += cast(int) (it.state == .Loading);
	return n;
}

// The GPU device was lost and made again, so every texture is empty: drop the images (they load again,
// from the HTTP cache) and the icons and emoji (redrawn on use).
textures_lost :: () {
	for * im, url: images {
		image_free(im);
		free(url);
	}
	table_reset(*images);
	for images_shown free(it);
	table_reset(*images_shown);
	icon_textures_lost();
	twemoji_textures_lost();
	app.ui.animating = true;
}

image_free :: (im: *Remote_Image) {
	for im.frames gfx.texture_destroy(it);
	if !im.frames gfx.texture_destroy(im.tex);
	gfx.texture_destroy(im.blur_tex);
	array_free(im.frames);
	array_free(im.durations);
	array_free(im.blur);
}

// Images not drawn for IMAGE_IDLE_FRAMES frames are dropped, textures and all, and load again from the
// HTTP cache when they're back on screen, so a long session holds what is on screen, not all it has
// shown. Frames, not seconds: an idle window draws none, so nothing is dropped while you look away.
IMAGE_IDLE_FRAMES :: 1800;
images_sweep :: () {
	if app.frame % 64 != 0 return;
	old: [..]string;
	old.allocator = temp;
	for im, url: images if im.state != .Loading && app.frame - im.last_use > IMAGE_IDLE_FRAMES array_add(*old, url);
	for url: old {
		image_free(table_find_pointer(*images, url));
		table_remove(*images, url);
		found, last := table_find(*images_shown, url_sans_query(url));
		if found && last == url { table_remove(*images_shown, url_sans_query(url)); free(last); }
		free(url);
	}
}

// Current frame texture (animated images advance with time).
image_texture :: (im: *Remote_Image) -> gfx.Texture {
	if im == null || im.state != .Ready return 0;
	if im.frames.count <= 1 || im.total_ms <= 0 return im.tex;
	t := cast(int)(app.ui.time * 1000) % im.total_ms;
	for im.durations {
		if t < it return im.frames[it_index];
		t -= it;
	}
	return im.frames[0];
}

// Draw a remote image filling the box (rounded like the box). Background shows while loading.
// cover crops the image to the box's shape instead of stretching it.
// blur draws a 12px copy stretched (spoilers).
set_remote_image :: (b: *ui.Box, url: string, cover := false, blur := false, contain := false) {
	if url == "" return;
	image_get(url);
	d := New(Image_Draw,, temp);
	d.url = url;
	d.cover = cover;
	d.blur = blur;
	d.contain = contain;
	b.custom_draw = image_draw;
	b.custom_user = d;
}

attachment_image_url :: (a: *dc.Attachment, w: int, h: int) -> string {
	if a.proxy_url == "" return a.url;
	sc := max(gfx.scale(), 1);
	pw, ph := cast(int)(cast(float32)(w) * sc), cast(int)(cast(float32)(h) * sc);
	// The client's getSrcWithWidthAndHeight asks no format for an animated source: the proxy then sends
	// the GIF itself (format=webp would be its first frame).
	if a.content_type == "image/gif" return tprint("%1%2width=%3&height=%4", a.proxy_url, dc.proxy_sep(a.proxy_url), pw, ph);
	return dc.media_proxy_url(a.proxy_url, pw, ph);
}

avatar_url_for :: (uid: dc.Snowflake, size: float32, animate := false) -> string {
	u := dc.user_get(store(), uid);
	px := cast(int)(size * max(gfx.scale(), 1));
	// the client requests sizes in its fixed set
	sz := 16;
	for s: (int.[16, 20, 22, 24, 28, 32, 40, 44, 48, 56, 60, 64, 80, 96, 100, 128, 160, 240, 256, 300, 320, 480, 512, 600, 640, 1024, 1280, 1536, 2048, 3072, 4096]) {
		sz = s;
		if s >= px break;
	}
	if u == null return dc.default_avatar_url(uid, "0");
	hosted_server := false;
	for hosted if it.client && it.client == app.client hosted_server = true;
	// in a server, a member's per-server avatar replaces theirs (the open server is the avatar's context)
	mem := ifx app.view.guild && !hosted_server then dc.member_get(store(), app.view.guild, uid) else null;
	if mem && mem.avatar && dc.is_hash(mem.avatar) return dc.guild_member_avatar_url(app.view.guild, uid, mem.avatar, sz, animate);
	if u.avatar == "" return dc.default_avatar_url(uid, u.discriminator);
	for hosted if it.client && it.client == app.client return tprint("https://%/avatars/%/%.png?size=%", it.inv.id_hex, uid, u.avatar, sz);
	return dc.avatar_url(uid, u.avatar, sz, animate);
}

// Background colors of Discord's default avatars, picked by (id >> 22) % 6 for pomelo users or
// discriminator % 5 for legacy ones. The image itself comes from the CDN; the color stands in until then.
DEFAULT_AVATAR_COLORS := u32.[0x5865f2, 0x757e8a, 0x3ba55c, 0xfaa61a, 0xed4245, 0xeb459f];

default_avatar_index :: (uid: dc.Snowflake) -> int {
	u := dc.user_get(store(), uid);
	if u != null && u.discriminator != "" && u.discriminator != "0" {
		d := 0;
		for c: cast([]u8) u.discriminator if c >= #char "0" && c <= #char "9" d = d * 10 + c - #char "0";
		return d % 5;
	}
	return cast(int)(((cast(u64)(uid)) >> 22) % 6);
}

// animate: an animated avatar plays (the client's popouts, and a chat row while hovered)
avatar_box :: (id: string, uid: dc.Snowflake, size: float32, animate := false) -> *ui.Box {
	b := ui.box(id, .Draw_Background);
	b.semantic_size = .[ui.px(size), ui.px(size)];
	b.style.radius = all4(size / 2);
	b.style.bg = T("--background-mod-normal");
	u := dc.user_get(store(), uid);
	d := New(Avatar_Draw,, temp);
	d.url = avatar_url_for(uid, size, animate);
	d.default = -1;
	if u == null || u.avatar == "" {
		d.default = default_avatar_index(uid);
		b.style.bg = .{};
		// A hosted client sends every URL to its own server, which has no copy of Discord's default
		// avatars: draw the color with fastcord's logo instead of asking for them.
		if app.client && app.client.cfg.hosted.host {
			d.url = "";
			ui.parent(b); defer ui.pop_parent();
			ic := ui.box("default", .Floating_X | .Floating_Y);
			ic.semantic_size = .[ui.px(size * 0.6), ui.px(size * 0.6)];
			ic.fixed_pos = .{size * 0.2, size * 0.2};
			set_icon(ic, "logo", .{1, 1, 1, 1});
		}
	}
	image_get(d.url);
	b.custom_draw = avatar_draw;
	b.custom_user = d;
	return b;
}

// An avatar from a URL, for a user who isn't in the store (saved accounts); default: its color index.
url_avatar_box :: (id: string, url: string, default: int, size: float32) -> *ui.Box {
	b := ui.box(id, .Draw_Background);
	b.semantic_size = .[ui.px(size), ui.px(size)];
	b.style.radius = all4(size / 2);
	d := New(Avatar_Draw,, temp);
	d.url, d.default = url, default;
	image_get(url);
	b.custom_draw = avatar_draw;
	b.custom_user = d;
	return b;
}

// Avatar with the status dot cut out of the bottom-right, ringed in the surface color.
avatar_with_status :: (id: string, uid: dc.Snowflake, size: float32, surface: ui.Color, animate := false) -> *ui.Box {
	b := avatar_box(id, uid, size, animate);
	dot := ifx size >= 80 then cast(float32)(16) else (ifx size >= 40 then cast(float32)(12) else cast(float32)(10)); // 80px profile avatars: 16px dot
	ring := ifx size >= 40 then cast(float32)(4) else cast(float32)(3);
	st := user_status(uid);
	// online on a phone only: the client's phone shape, half again as tall, in place of the dot
	p := table_find_pointer(*store().presences, uid);
	mobile := st == .Online && p && p.mobile == .Online && p.desktop == .Offline && p.web == .Offline;
	dh := ifx mobile then dot * 1.5 else dot;
	{ ui.parent(b); defer ui.pop_parent();
		r := ui.box("ring", .Draw_Background | .Floating_X | .Floating_Y);
		r.semantic_size = .[ui.px(dot + ring * 2), ui.px(dh + ring * 2)];
		r.fixed_pos = .{size - dot - ring, size - dh - ring};
		r.style.bg = surface;
		r.style.radius = all4(ifx mobile then ring + dot * 0.125 else (dot + ring * 2) / 2);
		{ ui.parent(r); defer ui.pop_parent();
			d := ui.box("dot", .Floating_X | .Floating_Y);
			d.semantic_size = .[ui.px(dot), ui.px(dh)];
			d.fixed_pos = .{ring, ring};
			set_icon(d, ifx mobile then "status-mobile" else status_icon(st), status_color(st));
		}
	}
	return b;
}

status_icon :: (st: dc.Status) -> string {
	if st == {
	case .Online;
		return "status-online";
	case .Idle;
		return "status-idle";
	case .Dnd;
		return "status-dnd";
	case .Offline; #through; case .Invisible;
		return "status-offline";
	}
	return "status-offline";
}

// Reaction / picker emoji: custom emoji are images, unicode ones are text.
emoji_inline :: (id: string, e: dc.Emoji, size: float32) -> *ui.Box {
	if e.id != 0 {
		b := ui.box(id);
		b.semantic_size = .[ui.px(size), ui.px(size)];
		set_remote_image(b, emoji_url(e.id, e.animated, 48), contain = true);
		return b;
	}
	return label(e.name, .Normal, size * 0.9, .{1, 1, 1, 1}, size);
}

// A custom emoji span's user: the id, with the top bit set when animated (a snowflake
// reaches bit 63 only in 2084; a forged id just loses it).
EMOJI_ANIMATED_BIT :: (cast(u64) 1) << 63;
emoji_span_user :: (id: dc.Snowflake, animated: bool) -> *void {
	return cast(*void)((cast(u64) id & ~EMOJI_ANIMATED_BIT) | ifx animated then EMOJI_ANIMATED_BIT else 0);
}

// Rich-text inline object hook: custom emoji spans carry their id in user (emoji_span_user).
draw_custom_emoji :: (sp: ui.Span, r: ui.Rect, opacity: float32) {
	if sp.id == QUOTE_BAR_SPAN_FLAG {
		c := T("--border-strong");
		c.w *= opacity;
		gfx.rect(.{r.x0, r.y0, r.x0 + 4, r.y1}, cast(gfx.Color) c);
		return;
	}
	if draw_unicode_emoji_span(sp, r, opacity) return;
	u := cast(u64) sp.user;
	id := cast(dc.Snowflake)(u & ~EMOJI_ANIMATED_BIT);
	if id == 0 return;
	im := image_get(emoji_url(id, (u & EMOJI_ANIMATED_BIT) != 0, 48));
	tex := image_texture(im);
	if tex == 0 return;
	if im.frames.count > 1 app.ui.animating = true;
	c := gfx.Color.{1, 1, 1, opacity};
	gfx.push_rect(.{dst = cast,force(gfx.Rect)(fit_contain(emoji_square(r), tex)), tex = tex, colors = .[c, c, c, c]});
}

// The client tints banner-less profiles with the avatar's dominant color: the
// most populated 4-bit-per-channel bucket among opaque pixels, averaged.
dominant_color :: (rgba: []u8) -> ui.Color {
	counts := NewArray(4096, u32,, temp);
	sums := NewArray(4096, [3]u32,, temp);
	step := max(1, rgba.count / 4 / 16384); // sample at most ~16k pixels
	i := 0;
	while i + 3 < rgba.count {
		defer i += 4 * step;
		if rgba[i + 3] < 128 continue;
		r, g, b := rgba[i], rgba[i + 1], rgba[i + 2];
		k := (((cast(int) r) >> 4) << 8) | (((cast(int) g) >> 4) << 4) | ((cast(int) b) >> 4);
		counts[k] += 1;
		sums[k][0] += r; sums[k][1] += g; sums[k][2] += b;
	}
	best := -1;
	for counts if it > 0 && (best < 0 || it > counts[best]) best = it_index;
	if best < 0 return .{};
	n := cast(float32) counts[best];
	return .{cast(float32)(sums[best][0]) / n / 255, cast(float32)(sums[best][1]) / n / 255, cast(float32)(sums[best][2]) / n / 255, 1};
}

// ---- decoding off the UI thread ----
// Image bytes and Lottie stickers are decoded by DECODE_THREADS workers into premultiplied pixels, newest
// request first (what just scrolled into view). The UI thread only creates the textures, at most
// UPLOAD_BUDGET bytes of them per frame, so scrolling through a grid of GIFs never stalls a frame.

DECODE_THREADS :: 3;
UPLOAD_BUDGET :: 4 << 20;

Decode_Kind :: enum u8 {
	Image;
	Lottie_Load;
	Lottie_Still; // first frame of a loaded animation at px x px
	Lottie_Frame; // one frame of an animating sticker, into its player
	Lottie_Scene; // one frame of an animating sticker recorded for the GPU, into scene
	Fetch; // offline: a blob's bytes from FASTCORD_MEDIA_DIR
	Copy_Image; // the media menu's actions, with the downloaded bytes
	Save_Image;
}

Decode_Job :: struct {
	kind: Decode_Kind;
	url: string; // heap, owned: the images key / the media URL (offline reads)
	path: string; // heap, owned: Save_Image's destination, picked in the Save dialog
	data: []u8; // heap, owned; empty: read the URL from FASTCORD_MEDIA_DIR
	id: dc.Snowflake; // Lottie
	px: int;
	anim: *lottie.Animation; // Lottie_Still, Lottie_Frame; read-only while shared
	player: *lottie.Player; // Lottie_Frame; the worker's until the result is uploaded
	scene: *vector.Scene; // Lottie_Scene; likewise
	frame: float32;
}

Decoded :: struct {
	using job: Decode_Job;
	ok: bool;
	saved: bool; // Save_Image: the file was written
	size: Int2;
	frames: [][]u8; // premultiplied RGBA, heap
	durations: []int;
	dominant: ui.Color;
	blur: []u8;
	blur_size: Int2;
	tex: []gfx.Texture; // uploaded so far (UI thread)
	next: int;
}

decode_submit :: (j: Decode_Job) {
	if !dec.threads[0] for * dec.threads it.* = dc.spawn(it_index, decode_worker);
	locks.lock(*dec.mu);
	array_add(*dec.jobs, j);
	locks.unlock(*dec.mu);
	locks.cond_signal(*dec.cv);
}

// Scripted runs: wait for the workers before each frame, so what a frame shows doesn't depend on timing.
decode_settle :: () {
	while true {
		locks.lock(*dec.mu);
		idle := dec.jobs.count == 0 && dec.busy == 0;
		locks.unlock(*dec.mu);
		if idle return;
		sleep_milliseconds(1);
	}
}

#scope_file

Decoder :: struct {
	mu: locks.Mutex;
	cv: locks.Cond;
	jobs: [..]Decode_Job;
	done: [..]Decoded;
	busy: int;
	threads: [DECODE_THREADS]*Thread;
	uploading: [..]Decoded; // UI thread
}

dec: Decoder;

decode_worker :: (_: int) {
	players: [..]*lottie.Player; // Lottie_Scene's, by size: recording uses no pixels, only the size
	while true {
		locks.lock(*dec.mu);
		while !dec.jobs locks.cond_wait_with_timeout(*dec.cv, *dec.mu, 1000);
		// newest first, but animation frames (redone every frame anyway) only when nothing else waits
		k := dec.jobs.count - 1;
		for < dec.jobs  if it.kind != .Lottie_Frame && it.kind != .Lottie_Scene { k = it_index; break; }
		j := dec.jobs[k];
		array_ordered_remove_by_index(*dec.jobs, k);
		dec.busy += 1;
		locks.unlock(*dec.mu);
		d := decode_run(j, *players);
		locks.lock(*dec.mu);
		array_add(*dec.done, d);
		dec.busy -= 1;
		locks.unlock(*dec.mu);
		reset_temporary_storage();
		platform.request_frame();
	}
}

decode_run :: (j: Decode_Job, players: *[..]*lottie.Player) -> Decoded {
	d := Decoded.{job = j};
	data := j.data;
	if !data data = offline_media(j.url);
	if j.kind == {
	case .Image;
		img, err := imagefmt.decode(data, max_pixels = 16 << 20);
		if err == .Too_Large img, err = imagefmt.decode_first_frame(data, max_pixels = 16 << 20); // a still beats nothing
		if err == .None && img.frames {
			d.size = .{img.width, img.height};
			d.dominant = dominant_color(img.frames[0].pixels);
			d.frames = NewArray(img.frames.count, []u8);
			d.durations = NewArray(img.frames.count, int);
			for img.frames {
				gfx.premultiply_in_place(it.pixels);
				d.frames[it_index] = it.pixels;
				d.durations[it_index] = it.duration_ms;
			}
			array_free(img.frames);
			d.blur, d.blur_size.x, d.blur_size.y = imagefmt.downscale(d.frames[0], d.size.x, d.size.y, 12);
		}
	case .Lottie_Load;
		d.anim = lottie.load(data);
	case .Lottie_Still;
		p: lottie.Player;
		lottie.player_init(*p, j.px, j.px);
		d.frames = NewArray(1, []u8);
		d.frames[0] = array_copy(lottie.render(*p, j.anim, j.anim.ip));
		gfx.premultiply_in_place(d.frames[0]);
		d.size = .{j.px, j.px};
		lottie.player_destroy(*p);
	case .Lottie_Frame;
		d.frames = NewArray(1, []u8);
		d.frames[0] = array_copy(lottie.render(j.player, j.anim, j.frame));
		d.size = .{j.px, j.px};
	case .Lottie_Scene;
		p: *lottie.Player;
		for players.*  if it.w == j.px { p = it; break; }
		if !p {
			if players.count >= 4 {
				lottie.player_destroy(players.*[0]);
				free(players.*[0]);
				array_ordered_remove_by_index(players, 0);
			}
			p = New(lottie.Player);
			lottie.player_init(p, j.px, j.px);
			array_add(players, p);
		}
		lottie.record(p, j.anim, j.frame, j.scene);
	case .Fetch;
		if !j.data d.data = array_copy(data);
	case .Copy_Image;
		#if OS == .LINUX {
			// X11 programs take image/png: other formats are re-encoded (uncompressed).
			img, err := imagefmt.decode_first_frame(data, temp, max_pixels = 16 << 20);
			if err == .None && img.format != .PNG data = gfx.encode_png(img.frames[0].pixels, img.width, img.height, temp);
		}
		if data platform.clipboard_set_image(data);
	case .Save_Image;
		// Offline (fixture) runs read the bytes from FASTCORD_MEDIA_DIR and never write to the real Downloads.
		d.saved = data && (!j.data || write_entire_file(j.path, data.data, data.count));
	}
	if j.kind != .Fetch {
		array_free(d.data);
		d.data = .[];
	}
	d.ok = d.frames.count > 0 || d.anim != null || d.data.count > 0 || j.kind == .Lottie_Scene;
	return d;
}

decode_free :: (d: *Decoded) {
	array_free(d.data);
	for d.frames array_free(it);
	array_free(d.frames);
	array_free(d.durations);
	array_free(d.tex);
	array_free(d.blur);
	free(d.url);
	free(d.path);
}

// Textures for finished decodes, within the frame's upload budget; the rest waits for the next frame.
decode_upload :: () {
	locks.lock(*dec.mu);
	array_add(*dec.uploading, ..dec.done);
	dec.done.count = 0;
	locks.unlock(*dec.mu);
	budget := UPLOAD_BUDGET;
	i := 0;
	while i < dec.uploading.count {
		d := *dec.uploading[i];
		if budget <= 0 && d.ok && (d.kind == .Image || d.kind == .Lottie_Still) {
			app.ui.animating = true; // next frame
			break;
		}
		app.ui.animating = true; // repaint with the new texture
		im: *Remote_Image;
		if d.kind == .Image im = table_find_pointer(*images, d.url);
		if d.kind == .Fetch {
			blob_decoded(d.url, d.data);
			d.data = .[];
		} else if d.kind == .Save_Image {
			if d.saved toast_show_file(L("Image saved."), d.path);
			else toast_show(L("Couldn't save the image."), false);
		} else if d.kind == .Lottie_Load || d.kind == .Lottie_Still || d.kind == .Lottie_Frame || d.kind == .Lottie_Scene {
			budget -= d.size.x * d.size.y * 4;
			lottie_decoded(d);
		} else if im && !d.ok {
			im.state = .Failed;
			im.retry.at_ms = 0; // the bytes came, so trying again gets the same ones
		} else if im {
			if !d.tex d.tex = NewArray(d.frames.count, gfx.Texture);
			while d.next < d.frames.count && budget > 0 {
				d.tex[d.next] = gfx.texture_create(d.size.x, d.size.y, .RGBA8, d.frames[d.next], premultiplied_alpha = true);
				array_free(d.frames[d.next]);
				d.frames[d.next] = .[];
				budget -= d.size.x * d.size.y * 4;
				d.next += 1;
			}
			// the first frame shows as soon as it is in; the animation starts once every frame is
			im.state, im.tex, im.size, im.dominant = Image_State.Ready, d.tex[0], d.size, d.dominant;
			if d.blur {
				im.blur, im.blur_size = d.blur, d.blur_size;
				d.blur = .[];
			}
			if d.next < d.frames.count break;
			if d.tex.count > 1 {
				im.frames, im.durations = d.tex, d.durations;
				for d.durations im.total_ms += it;
				d.tex, d.durations = .[], .[];
			}
		}
		decode_free(d);
		array_unordered_remove_by_index(*dec.uploading, i);
	}
}

Image_Draw :: struct {
	url: string;
	cover: bool;
	blur: bool;
	contain: bool;
}

// r shrunk to tex's aspect and centred in it, as CSS object-fit: contain (custom emoji: the client's
// .emoji is contained, so a wide one sits letterboxed in its square).
fit_contain :: (r: ui.Rect, tex: gfx.Texture) -> ui.Rect {
	ts := gfx.texture_size(tex);
	tw, th := cast(float32) ts[0], cast(float32) ts[1];
	bw, bh := r.x1 - r.x0, r.y1 - r.y0;
	if tw <= 0 || th <= 0 || bw <= 0 || bh <= 0 return r;
	if tw * bh > th * bw { h := bw * th / tw; y := r.y0 + (bh - h) / 2; return .{r.x0, y, r.x1, y + h}; }
	w := bh * tw / th; x := r.x0 + (bw - w) / 2;
	return .{x, r.y0, x + w, r.y1};
}

image_draw :: (b: *ui.Box, user: *void) {
	d := cast(*Image_Draw)(user);
	im := image_get(d.url);
	tex := image_texture(im);
	if tex image_shown_set(d.url);
	else {
		stand_in := image_stand_in(d.url);
		if stand_in { im = stand_in; tex = image_texture(im); }
	}
	if d.blur && tex {
		if !im.blur_tex && im.blur im.blur_tex = gfx.texture_create(im.blur_size.x, im.blur_size.y, .RGBA8, im.blur, premultiplied_alpha = true);
		tex = im.blur_tex;
	}
	if tex == 0 return;
	if im.frames.count > 1 app.ui.animating = true;
	white := gfx.Color.{1, 1, 1, b.opacity};
	src: gfx.Rect;
	bw, bh := b.rect.x1 - b.rect.x0, b.rect.y1 - b.rect.y0;
	if d.cover && bw > 0 && bh > 0 {
		ts := gfx.texture_size(tex);
		tw, th := cast(float32) ts[0], cast(float32) ts[1];
		// the centre of the texture with the box's aspect
		if tw / th > bw / bh { cw := th * bw / bh; src = .{(tw - cw) / 2, 0, (tw + cw) / 2, th}; }
		else { ch := tw * bh / bw; src = .{0, (th - ch) / 2, tw, (th + ch) / 2}; }
	}
	dst := ifx d.contain then fit_contain(b.rect, tex) else b.rect;
	gfx.push_rect(.{dst = cast,force(gfx.Rect)(dst), src = src, tex = tex, colors = .[white, white, white, white], radii = b.style.radius});
}

Avatar_Draw :: struct {
	url: string;
	default: int; // >= 0: draw the default avatar until (or instead of) the image
}

avatar_draw :: (b: *ui.Box, user: *void) {
	d := cast(*Avatar_Draw)(user);
	im := image_get(d.url);
	tex := image_texture(im);
	if tex != 0 {
		if im.frames.count > 1 app.ui.animating = true;
		white := gfx.Color.{1, 1, 1, b.opacity};
		gfx.push_rect(.{dst = cast,force(gfx.Rect)(b.rect), tex = tex, colors = .[white, white, white, white], radii = b.style.radius});
		return;
	}
	if d.default < 0 return;
	// Until the CDN image arrives, its background color.
	c := cast(gfx.Color)(rgb_u32(DEFAULT_AVATAR_COLORS[d.default]));
	c.w = b.opacity;
	gfx.push_rect(.{dst = cast,force(gfx.Rect)(b.rect), colors = .[c, c, c, c], radii = b.style.radius});
}

// Draft attachments, as the official client handles them (traffic/upload_options.jsonl):
//   - staging a file starts its upload at once: science attachment_upload_started,
//     POST /channels/{c}/attachments {"files":[{filename,file_size,id,is_clip,original_content_type}]},
//     CORS preflight + PUT of the bytes to the returned upload_url, science attachment_upload_finished;
//   - spoiler / rename / description change nothing on the wire until the message is sent
//     (science media_draft_edited only);
//   - removing an uploaded draft fires DELETE /attachments/<upload_filename, '/' as %2F> once,
//     never retried (the capture got a 429 and the client left it), plus a second
//     attachment_upload_finished with final_state REMOVED_FROM_MSG_DRAFT;
//   - Send posts the message with attachments [{id:"<index>",description?,filename,
//     uploaded_filename,is_spoiler?,original_content_type}], after the uploads finish.

Draft_State :: enum u8 {
	Uploading;
	Done;
	Failed;
}

Draft_Upload :: struct {
	handle: u64;
	channel_id: Snowflake;
	filename: string; // the name the file was staged with (upload_filename keeps it)
	mime: string;
	origin: string; // science origin: "file_picker", "clipboard", ...; "" leaves it out (a voice message)
	size: s64; // bytes uploaded (the WebP when converted)
	pre_size: s64; // the staged file's size
	conv: Webp_Conversion; // data dropped once uploaded
	state: Draft_State;
	sent: s64; // bytes acknowledged (0 until the PUT completes: the PUT is one body)
	upload_filename: string;
	removed: bool; // removed from the draft while uploading: clean up when it lands
	data: []u8; // the staged bytes, kept until the upload is done so a failed one can go again
	attempts: int; // uploads started again after failing (run_draft_send)
	start_ms: float64;
	get_url_ms: float64;
	upload_ms: float64;
}

// One staged attachment of a message being sent (Send_Options.attachments).
Draft_Attachment :: struct {
	handle: u64;
	filename: string; // display name (may be renamed)
	description: string; // alt text ("" = none)
	spoiler: bool;
	waveform: string; // a voice message's (base64), which makes the message one
	duration_secs: float64;
}

// The drafts are shared by the UI thread and the upload workers (under mu): everything is on the heap.
Drafts :: struct {
	mu: locks.Mutex;
	list: [..]*Draft_Upload;
	seq: u64;
}

drafts_of :: (c: *Client) -> *Drafts {
	if !c.drafts {
		c.drafts = New(Drafts,, context.default_allocator);
		c.drafts.list.allocator = context.default_allocator;
	}
	return c.drafts;
}

drafts_destroy :: (c: *Client) {
	d := c.drafts;
	if !d return;
	for d.list draft_free(it);
	array_free(d.list);
	free(d,, context.default_allocator);
	c.drafts = null;
}

draft_free :: (u: *Draft_Upload) {
	push_allocator(context.default_allocator);
	free(u.filename);
	free(u.mime);
	free(u.origin);
	free(u.upload_filename);
	free(u.data.data);
	free(u);
}

draft_find :: (d: *Drafts, handle: u64) -> *Draft_Upload, int {
	for d.list if it.handle == handle return it, it_index;
	return null, -1;
}

// upload_draft starts uploading a staged file (UI thread). data is copied.
// Returns a handle for upload_draft_status / upload_draft_remove / Send_Options.attachments.
upload_draft :: (c: *Client, channel_id: Snowflake, filename: string, mime: string, data: []u8, origin := "file_picker") -> u64 {
	d := drafts_of(c);
	u := New(Draft_Upload,, context.default_allocator);
	{
		push_allocator(context.default_allocator);
		u.filename = copy_string(filename);
		u.mime = copy_string(mime);
		u.origin = copy_string(origin);
		u.data = array_copy(data);
	}
	u.channel_id = channel_id;
	u.size = data.count;
	u.pre_size = u.size;
	u.start_ms = now_ms_f();
	locks.lock(*d.mu);
	d.seq += 1;
	u.handle = d.seq;
	array_add(*d.list, u);
	locks.unlock(*d.mu);
	draft_submit(c, u);
	return u.handle;
}

// draft_submit queues the upload of u, which reads u.data: only its worker frees that while it is Uploading.
draft_submit :: (c: *Client, u: *Draft_Upload) {
	j := job_new(.Upload, .Upload);
	{
		push_allocator(job_alloc(j));
		j.files = NewArray(1, Upload_File);
		j.files[0] = .{copy_string(u.filename), copy_string(u.mime), u.data};
	}
	j.result = Rest_Result.{op = .Upload, channel_id = u.channel_id, tag = u.handle};
	j.draft = u.handle;
	job_submit(c, j);
}

// upload_draft_status: where a draft's upload is (any thread).
upload_draft_status :: (c: *Client, handle: u64) -> Draft_State, s64, s64, bool {
	if !c || !c.drafts return .Uploading, 0, 0, false;
	d := c.drafts;
	locks.lock(*d.mu);
	defer locks.unlock(*d.mu);
	u := draft_find(d, handle);
	if !u return .Uploading, 0, 0, false;
	return u.state, min(atomic_load(*u.sent), u.size), u.size, true;
}

// upload_draft_remove: the trash button. An uploaded file is deleted from the bucket
// (fire and forget); one still uploading is deleted when its upload lands.
upload_draft_remove :: (c: *Client, handle: u64) {
	d := drafts_of(c);
	locks.lock(*d.mu);
	u, i := draft_find(d, handle);
	if !u {
		locks.unlock(*d.mu);
		return;
	}
	if u.state == .Uploading {
		u.removed = true;
		locks.unlock(*d.mu);
		return;
	}
	array_ordered_remove_by_index(*d.list, i);
	locks.unlock(*d.mu);
	if u.state == .Failed {
		draft_free(u);
		return;
	}
	draft_delete_remote(c, u);
	draft_free(u);
}

// upload_draft_release forgets a draft that was sent with a message (its file now belongs to the message).
// One still uploading never made it into a message: its worker cleans it up as a removed one when it lands.
upload_draft_release :: (c: *Client, handle: u64) {
	d := drafts_of(c);
	locks.lock(*d.mu);
	u, i := draft_find(d, handle);
	if u && u.state == .Uploading {
		u.removed = true;
		u = null;
	}
	if u array_ordered_remove_by_index(*d.list, i);
	locks.unlock(*d.mu);
	if u draft_free(u);
}

draft_delete_remote :: (c: *Client, u: *Draft_Upload) {
	if !u.upload_filename return;
	j := job_new(.Api, .None);
	j.method = "DELETE";
	j.path = job_str(j, tprint("/attachments/%", replace(u.upload_filename, "/", "%2F",, temp)));
	j.retries = 0; // the client does not retry this cleanup, not even after a 429
	j.retry_429 = 0;
	job_submit(c, j);
	analytics_upload_finished(c, u, "REMOVED_FROM_MSG_DRAFT", now_ms_f() - u.start_ms);
}

// attachments array for the message POST (key order of the capture).
attachments_json :: (atts: []Draft_Attachment, uploaded: []string, mimes: []string, allocator := temp) -> string {
	w: Json;
	json_init(*w, allocator);
	json_arr(*w);
	for a, i: atts {
		json_obj(*w);
		json_kstr(*w, "id", itoa(i));
		if a.description json_kstr(*w, "description", a.description);
		json_kstr(*w, "filename", a.filename);
		json_kstr(*w, "uploaded_filename", uploaded[i]);
		if a.spoiler json_kbool(*w, "is_spoiler", true);
		if a.waveform {
			json_key(*w, "duration_secs");
			json_raw(*w, js_number(cast(float64) cast(s64) (a.duration_secs * 1000 + 0.5) / 1000));
			json_kstr(*w, "waveform", a.waveform);
		}
		if mimes[i] json_kstr(*w, "original_content_type", mimes[i]);
		json_obj_end(*w);
	}
	json_arr_end(*w);
	return json_string(*w);
}

// Worker: the upload of one draft (job.draft != 0).
run_draft_upload :: (c: *Client, j: *Job) {
	d := drafts_of(c);
	f := j.files[0];
	// While it is Uploading only this worker writes u, and the UI thread only flags it removed.
	locks.lock(*d.mu);
	u := draft_find(d, j.draft);
	if u && !u.attempts analytics_upload_started(c, u); // a retry is the same upload to the client
	locks.unlock(*d.mu);
	if !u return;
	// the client's WebP "mezzanine" conversion, before asking for the upload URL
	conv := webp_try_convert(atomic_load(*c.webp_variation), f.mime, f.data);
	if conv.converted f.data = conv.data;
	locks.lock(*d.mu);
	u.conv = conv;
	u.conv.data = .[]; // temp: gone after this job
	u.size = f.data.count;
	locks.unlock(*d.mu);
	// u.sent climbs as the PUT goes (written here only; read under d.mu, clamped to the size)
	name, ok, url_ms, put_ms := upload_one(c, u.channel_id, f, *u.sent);
	locks.lock(*d.mu);
	u.get_url_ms = url_ms;
	u.upload_ms = put_ms;
	if ok {
		u.upload_filename = copy_string(name,, context.default_allocator);
		u.state = .Done;
		u.sent = u.size;
		array_free(u.data,, context.default_allocator);
		u.data = .[];
	} else {
		u.state = .Failed;
	}
	// once Done the UI thread may free u: report it under the lock
	if ok analytics_upload_finished(c, u, "COMPLETED", now_ms_f() - u.start_ms);
	removed := u.removed;
	if removed {
		_, i := draft_find(d, u.handle);
		if i >= 0 array_ordered_remove_by_index(*d.list, i);
	}
	locks.unlock(*d.mu);
	if removed {
		if ok draft_delete_remote(c, u);
		draft_free(u);
	}
	client_push_event(c, Event.{kind = .Rest, result = Rest_Result.{op = .None, tag = j.draft, ok = ok}});
}

// Worker: the message POST of a send with drafts; waits (requeues) while any is uploading. A draft whose
// upload failed (a refused slot, a dropped connection) goes again, up to DRAFT_RETRIES times, before the
// send fails: sent straight after staging, it would otherwise fail at once.
DRAFT_RETRIES :: 2;

run_draft_send :: (c: *Client, j: *Job) -> bool {
	atts := j.drafts;
	json, waiting, failed := drafts_attachments_json(c, atts);
	if waiting return true;
	if failed {
		for atts upload_draft_release(c, it.handle);
		client_push_event(c, Event.{kind = .Rest, result = Rest_Result.{op = .Send_Message, channel_id = j.result.channel_id, nonce = j.result.nonce, ok = false}});
		return false;
	}
	body := j.message_json(j, json);
	r := api_call(c, "POST", j.path, body, "application/json", j.context_b64, .[], 3, 1);
	// a failed send keeps its uploaded files for Retry (the app releases them once the message is gone)
	if r.ok for atts upload_draft_release(c, it.handle);
	j.result.op = .Send_Message;
	push_result(c, j, r, body);
	return false;
}

// drafts_attachments_json: where a send's drafts stand. Still uploading (a failed one with its bytes goes
// again), failed, or done: the attachments array for the body (temp).
drafts_attachments_json :: (c: *Client, atts: []Draft_Attachment) -> json: string, waiting: bool, failed: bool {
	d := drafts_of(c);
	uploaded := NewArray(atts.count, string,, temp);
	mimes := NewArray(atts.count, string,, temp);
	failed, waiting := false, false;
	again: [..]*Draft_Upload;
	again.allocator = temp;
	locks.lock(*d.mu);
	for a: atts {
		u := draft_find(d, a.handle);
		if u && u.state == .Failed && u.data && u.attempts < DRAFT_RETRIES {
			u.state, u.sent = Draft_State.Uploading, 0;
			u.attempts += 1;
			array_add(*again, u);
		}
		if !u || u.state == .Failed {
			failed = true;
			continue;
		}
		if u.state == .Uploading waiting = true;
		if waiting continue;
		uploaded[it_index] = copy_string(u.upload_filename,, temp);
		mimes[it_index] = copy_string(u.mime,, temp);
	}
	locks.unlock(*d.mu);
	// outside d.mu, as job_submit takes the job lock; each is Uploading again, so only its worker frees it
	for again draft_submit(c, it);
	if waiting || failed return "", waiting, failed;
	return attachments_json(atts, uploaded, mimes), false, false;
}

// One file: POST /attachments for an upload URL, then preflight + PUT. Returns upload_filename.
upload_one :: (c: *Client, channel_id: Snowflake, f: Upload_File, sent: *s64 = null) -> string, bool, float64, float64 {
	t0 := now_ms_f();
	w: Json;
	json_init(*w);
	json_obj(*w);
	json_key(*w, "files");
	json_arr(*w);
	json_obj(*w);
	json_kstr(*w, "filename", f.filename);
	json_kint(*w, "file_size", f.data.count);
	locks.lock(*c.job_mu);
	c.upload_seq += 1;
	uid := c.upload_seq;
	locks.unlock(*c.job_mu);
	json_kstr(*w, "id", itoa(uid));
	json_kbool(*w, "is_clip", false);
	if f.mime json_kstr(*w, "original_content_type", f.mime);
	json_obj_end(*w);
	json_arr_end(*w);
	json_obj_end(*w);
	// retried like a message send (a network error, a 5xx, a 429): one refusal no longer fails the file
	r := api_call(c, "POST", tprint("/channels/%/attachments", channel_id), w.buf, "application/json", "", .[], 3, 3);
	url_ms := now_ms_f() - t0;
	defer if r.arena {
		fini(r.arena);
		free(r.arena);
	}
	att := flist(vmap(r.body), "attachments");
	if !r.ok || !att return "", false, url_ms, 0;
	up_url := copy_string(fstr(vmap(att[0]), "upload_url"),, temp);
	name := copy_string(fstr(vmap(att[0]), "upload_filename"),, temp);
	t1 := now_ms_f();
	ok := upload_put(c, up_url, f.data, sent);
	return name, ok, url_ms, now_ms_f() - t1;
}

// ---- science (shapes from traffic/upload_options.jsonl) ----

analytics_upload_started :: (c: *Client, u: *Draft_Upload) {
	w: Json;
	json_init(*w);
	json_obj(*w);
	json_kint(*w, "file_size", u.size);
	json_kstr(*w, "mime_type", u.mime);
	json_kstr(*w, "video_upload_quality", "standard");
	json_kbool(*w, "data_saving_mode", false);
	json_kbool(*w, "low_quality_image_mode", false);
	json_ksnow(*w, "channel_id", u.channel_id);
	json_kstr(*w, "connection_type", "unknown");
	json_kstr(*w, "effective_connection_speed", "4g");
	json_obj_end(*w);
	analytics_track(c, "attachment_upload_started", json_body(json_string(*w)));
}

// attachment_upload_finished, keys in the client's order; undefined values are left out
// as JSON.stringify does (compress_time_ms / conversion_failure_reason without a conversion
// attempt, hash_time_ms unless converted).
analytics_upload_finished :: (c: *Client, u: *Draft_Upload, final_state: string, duration_ms: float64) {
	w: Json;
	json_init(*w);
	json_obj(*w);
	json_key(*w, "duration_ms");
	json_raw(*w, js_ms(max(duration_ms, 0)));
	json_kint(*w, "file_size", u.size);
	json_kint(*w, "pre_compression_file_size", u.pre_size);
	json_kstr(*w, "final_state", final_state);
	json_kstr(*w, "mime_type", u.mime);
	json_kint(*w, "num_upload_attempts", 1);
	json_kstr(*w, "video_upload_quality", "standard");
	json_kbool(*w, "data_saving_mode", false);
	json_kbool(*w, "low_quality_image_mode", false);
	if u.conv.attempted { json_kint(*w, "compress_time_ms", u.conv.compress_ms); }
	json_key(*w, "get_upload_url_time_ms");
	json_raw(*w, js_ms(u.get_url_ms));
	json_key(*w, "upload_time_ms");
	json_raw(*w, js_ms(u.upload_ms));
	json_kstr(*w, "converted_mime_type", ifx u.conv.converted then "image/webp" else "unknown");
	json_kint(*w, "image_compression_quality", 0);
	json_kstr(*w, "video_compression_quality", "unknown");
	json_kstr(*w, "image_encoder_type", "unknown");
	json_kbool(*w, "was_converted", u.conv.converted);
	json_kbool(*w, "was_compressed", u.size < u.pre_size);
	json_ksnow(*w, "channel_id", u.channel_id);
	if u.conv.converted {
		json_key(*w, "hash_time_ms");
		json_raw(*w, js_ms(u.conv.hash_ms));
	}
	if u.origin json_kstr(*w, "origin", u.origin);
	json_kint(*w, "upload_resumption_count", 0);
	json_kint(*w, "upload_resumption_position", 0);
	if u.conv.failure json_kstr(*w, "conversion_failure_reason", u.conv.failure);
	json_kstr(*w, "upload_http_client", "httputils");
	json_kstr(*w, "connection_type", "unknown");
	json_kstr(*w, "effective_connection_speed", "4g");
	json_obj_end(*w);
	analytics_track(c, "attachment_upload_finished", json_body(json_string(*w)));
}

// media_draft_edited: the spoiler toggle sends {"spoilered":bool}; Modify > Save sends {"has_alt_text":bool}.
analytics_media_draft_edited :: (c: *Client, key: string, value: bool) {
	if c analytics_track(c, "media_draft_edited", tprint("\"%\":%", key, value));
}

// A performance.now() difference as JSON.stringify prints it: 0.1 ms resolution
// (Chromium's coarsened clock), no ".0" on whole numbers.
js_ms :: (ms: float64) -> string {
	tenths := cast(s64) (max(ms, 0) * 10 + 0.5);
	if tenths % 10 == 0 return tprint("%", tenths / 10);
	return tprint("%.%", tenths / 10, tenths % 10);
}


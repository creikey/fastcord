// Mixer sources: muted players (a chat's GIFs) take none, so a call's speakers always find one; a player
// takes its source when it is unmuted. No device.
//   jai build.jai - run src/tests/media_sources.jai && build/media_sources
#import "Basic";
#import "File";
media :: #import "media";
audio :: #import "audio";

free_sources :: () -> int {
    held: [audio.MAX_SOURCES]audio.Source;
    n := 0;
    while n < held.count {
        s := audio.source_create();
        if !s break;
        held[n] = s;
        n += 1;
    }
    for 0..n-1 audio.source_destroy(held[it]);
    return n;
}

main :: () {
    audio.init_null();
    text, ok := read_entire_file("tests/data/aac_video.mp4");
    if !ok { print("FAIL: tests/data/aac_video.mp4 missing\n"); exit(1); }
    data := cast([]u8) text;
    players: [audio.MAX_SOURCES + 8]*media.Player;
    for * players it.* = media.player_open(media.source_from_memory(data), autoplay = true, looping = true, muted = true);
    muted_free := free_sources();
    media.player_set_muted(players[0], false);
    one_free := free_sources();
    media.player_set_muted(players[0], true);
    media.player_set_muted(players[0], false);
    again_free := free_sources();
    for players media.player_destroy(it);
    end_free := free_sources();
    print("free sources: % with % muted players, % with one unmuted, % after a second unmute, % at the end\n", muted_free, players.count, one_free, again_free, end_free);
    if muted_free != audio.MAX_SOURCES exit(2);
    if one_free != audio.MAX_SOURCES - 1 || again_free != one_free exit(3);
    if end_free != audio.MAX_SOURCES exit(4);
    print("PASS: muted players hold no mixer source\n");
}

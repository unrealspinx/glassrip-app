import Foundation

var failed = 0
func check(_ passed: Bool, _ name: String) {
    if !passed { failed += 1; print("FAIL: \(name)") }
}

check(!Listen.counts(listened: 99, of: 200) && Listen.counts(listened: 100, of: 200), "half of it")
check(!Listen.counts(listened: 239, of: 900) && Listen.counts(listened: 240, of: 900), "or four minutes")
check(!Listen.counts(listened: 300, of: 0), "not without a length")

// The expected bodies follow ListenBrainz's JSON documentation.
func json(_ body: [String: Any]) -> String {
    String(decoding: (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data(), as: UTF8.self)
}
let client = "\"media_player\":\"GlassRip\",\"submission_client\":\"GlassRip\",\"submission_client_version\":\"1.7.5\""
let ink = Listen(artist: "Café & Co, Mira Vale", title: "Ink", album: "Paper Town", duration: 200, time: 1_700_000_000,
                 artists: ["Café & Co", "Mira Vale"], isrc: "ZZZZZ2600001")
check(json(Listen.body([ink], version: "1.7.5")) ==
      "{\"listen_type\":\"single\",\"payload\":[{\"listened_at\":1700000000,\"track_metadata\":{\"additional_info\":{\"artist_names\":[\"Café & Co\",\"Mira Vale\"],"
      + "\"duration_ms\":200000,\"isrc\":\"ZZZZZ2600001\",\(client)},\"artist_name\":\"Café & Co, Mira Vale\",\"release_name\":\"Paper Town\",\"track_name\":\"Ink\"}}]}",
      "one song")
let bare = Listen(artist: "Paper Cranes", title: "Kettle", album: "", duration: nil, time: 1_700_000_300)
check(json(Listen.body([bare], playing: true, version: "1.7.5")) ==
      "{\"listen_type\":\"playing_now\",\"payload\":[{\"track_metadata\":{\"additional_info\":{\(client)},\"artist_name\":\"Paper Cranes\",\"track_name\":\"Kettle\"}}]}",
      "playing now has no time, and nothing empty is sent")
check(Listen.body([ink, bare], version: "1.7.5")["listen_type"] as? String == "import", "several songs")

check([429, 500, 503].allSatisfy(Listen.isTemporary) && ![400, 401, 404].contains(where: Listen.isTemporary), "what to send again later")
let kept = #"[{"artist":"A","title":"B","album":"C","duration":200,"time":1700000000}]"#  // as 1.7.4 kept them
check((try? JSONDecoder().decode([Listen].self, from: Data(kept.utf8)))?.first?.time == 1_700_000_000, "songs kept by 1.7.4")
print(failed == 0 ? "Listen checks passed" : "\(failed) listen check(s) failed")
exit(failed == 0 ? 0 : 1)
